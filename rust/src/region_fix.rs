use std::fs::{self, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use once_cell::sync::Lazy;
use regex::bytes::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};

/// Fallback AOB mask across `.text` when `gopclntab` is unavailable:
/// `cmp byte ptr [rax+8], 0; je rel8; mov r64, [rsp+disp]; mov [rax+disp], r64`
pub const ALPHA_ORIG_PATTERN: &str =
    r"\x80\x78\x08\x00\x74.\x48\x8b.\x24.{1,6}\x48\x89[\x40-\x8f]";

/// Fallback already-patched sequence pattern.
pub const ALPHA_PATCHED_PATTERN: &str =
    r"\xc6\x40\x08\x01\x90\x90\x48\x8b.\x24.{1,6}\x48\x89[\x40-\x8f]";

/// Legacy 6-byte replacement for `rax`: `mov byte ptr [rax+8], 1; nop; nop`.
pub const ALPHA_PATCH_BYTES: [u8; 6] = [0xC6, 0x40, 0x08, 0x01, 0x90, 0x90];

const TARGET_GO_SYMBOL: &[u8] = b"(*PersonalAuthValidator).Validate";
const GOPCLNTAB_MAGIC: [u8; 6] = [0xF1, 0xFF, 0xFF, 0xFF, 0x00, 0x00];

static ALPHA_ORIG_RE: Lazy<Regex> = Lazy::new(|| {
    RegexBuilder::new(ALPHA_ORIG_PATTERN)
        .dot_matches_new_line(true)
        .unicode(false)
        .build()
        .expect("valid ALPHA_ORIG regex")
});

static ALPHA_PATCHED_RE: Lazy<Regex> = Lazy::new(|| {
    RegexBuilder::new(ALPHA_PATCHED_PATTERN)
        .dot_matches_new_line(true)
        .unicode(false)
        .build()
        .expect("valid ALPHA_PATCHED regex")
});

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct AlphaBackup {
    binary_path: String,
    file_offset: u64,
    file_len: u64,
    orig_bytes: Vec<u8>,
    #[serde(default = "default_legacy_patch_bytes")]
    patch_bytes: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
enum AlphaBackupFile {
    Multi { entries: Vec<AlphaBackup> },
    Single(AlphaBackup),
}

fn load_backups(bp: &Path) -> Result<Vec<AlphaBackup>, String> {
    if !bp.is_file() {
        return Ok(Vec::new());
    }
    let raw = fs::read_to_string(bp)
        .map_err(|e| format!("failed to read backup {}: {e}", bp.display()))?;
    let parsed: AlphaBackupFile = serde_json::from_str(&raw)
        .map_err(|e| format!("invalid backup {}: {e}", bp.display()))?;
    Ok(match parsed {
        AlphaBackupFile::Multi { entries } => entries,
        AlphaBackupFile::Single(entry) => vec![entry],
    })
}

fn save_backups(bp: &Path, entries: &[AlphaBackup]) -> Result<(), String> {
    if entries.is_empty() {
        if bp.is_file() {
            let _ = fs::remove_file(bp);
        }
        return Ok(());
    }
    if let Some(parent) = bp.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create backup dir {}: {e}", parent.display()))?;
    }
    let payload = if entries.len() == 1 {
        serde_json::to_string_pretty(&entries[0])
    } else {
        serde_json::to_string_pretty(&AlphaBackupFile::Multi {
            entries: entries.to_vec(),
        })
    }
    .map_err(|e| format!("failed to serialize backup: {e}"))?;
    fs::write(bp, payload).map_err(|e| format!("failed to write backup {}: {e}", bp.display()))
}

fn default_legacy_patch_bytes() -> Vec<u8> {
    ALPHA_PATCH_BYTES.to_vec()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlphaDiskOutcome {
    /// Already in the requested state (`0` or `1`), no write needed.
    AlreadyMatches(bool),
    /// Switched on disk from `0` to `1` (or `1` to `0`) at `file_offset`.
    Updated { enabled: bool, file_offset: u64 },
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AlphaGateStatus {
    /// "patched" (1), "unpatched" (0), or "unknown"
    pub state: String,
    pub can_restore: bool,
    pub binary_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct AlphaSite {
    file_offset: u64,
    orig_bytes: Vec<u8>,
    patch_bytes: Vec<u8>,
}

fn read_u16_le(buf: &[u8], off: usize) -> Option<u16> {
    let bytes: [u8; 2] = buf.get(off..off + 2)?.try_into().ok()?;
    Some(u16::from_le_bytes(bytes))
}

fn read_u32_le(buf: &[u8], off: usize) -> Option<u32> {
    let bytes: [u8; 4] = buf.get(off..off + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(bytes))
}

fn read_i32_le(buf: &[u8], off: usize) -> Option<i32> {
    let bytes: [u8; 4] = buf.get(off..off + 4)?.try_into().ok()?;
    Some(i32::from_le_bytes(bytes))
}

fn read_u64_le(buf: &[u8], off: usize) -> Option<u64> {
    let bytes: [u8; 8] = buf.get(off..off + 8)?.try_into().ok()?;
    Some(u64::from_le_bytes(bytes))
}

struct BinarySections<'a> {
    text_va_abs: u64,
    text_raw_ptr: usize,
    text: &'a [u8],
    /// Sections that may hold Go's `gopclntab` (`.rdata` on PE64; `.gopclntab` / `.rodata` on ELF64).
    pcln_sections: [Option<&'a [u8]>; 2],
}

/// Locates `.text` and `.rdata` sections in a PE64 image.
fn parse_pe_sections(pe: &[u8]) -> Option<BinarySections<'_>> {
    if pe.get(0..2) != Some(b"MZ") {
        return None;
    }
    let pe_off = read_u32_le(pe, 0x3C)? as usize;
    if pe.get(pe_off..pe_off + 4) != Some(b"PE\0\0") {
        return None;
    }
    let num_sections = read_u16_le(pe, pe_off + 6)? as usize;
    let opt_size = read_u16_le(pe, pe_off + 20)? as usize;
    if opt_size < 0x38 {
        return None;
    }
    let image_base = read_u64_le(pe, pe_off + 24 + 24)?;
    let sec_table = pe_off + 24 + opt_size;

    let mut text_info: Option<(u32, usize, &[u8])> = None;
    let mut rdata_slice: Option<&[u8]> = None;

    for i in 0..num_sections {
        let off = sec_table + i * 40;
        let header = pe.get(off..off + 40)?;
        let name = &header[0..8];
        let va = read_u32_le(header, 12)?;
        let raw_size = read_u32_le(header, 16)? as usize;
        let raw_ptr = read_u32_le(header, 20)? as usize;
        let slice = pe.get(raw_ptr..raw_ptr.checked_add(raw_size)?)?;
        if name.starts_with(b".text\0") || name == b".text\0\0\0" {
            text_info = Some((va, raw_ptr, slice));
        } else if name.starts_with(b".rdata\0") || name == b".rdata\0\0" {
            rdata_slice = Some(slice);
        }
    }

    let (text_va, text_raw_ptr, text) = text_info?;
    let text_va_abs = image_base.checked_add(text_va as u64)?;
    Some(BinarySections {
        text_va_abs,
        text_raw_ptr,
        text,
        pcln_sections: [rdata_slice, None],
    })
}

/// Locates `.text`, `.gopclntab`, and `.rodata` sections in an ELF64 x86-64 image.
fn parse_elf64_sections(elf: &[u8]) -> Option<BinarySections<'_>> {
    if elf.len() < 64 || elf.get(0..4) != Some(b"\x7FELF") {
        return None;
    }
    // ELFCLASS64 (2), ELFDATA2LSB (1), EM_X86_64 (62).
    if elf[4] != 2 || elf[5] != 1 || read_u16_le(elf, 18)? != 62 {
        return None;
    }
    let shoff = usize::try_from(read_u64_le(elf, 40)?).ok()?;
    let shentsize = read_u16_le(elf, 58)? as usize;
    if shoff == 0 || shentsize < 64 {
        return None;
    }
    let sh0 = elf.get(shoff..shoff.checked_add(shentsize)?)?;
    let mut shnum = read_u16_le(elf, 60)? as usize;
    if shnum == 0 {
        shnum = usize::try_from(read_u64_le(sh0, 32)?).ok()?;
    }
    let mut shstrndx = read_u16_le(elf, 62)? as usize;
    if shstrndx == 0xFFFF {
        shstrndx = read_u32_le(sh0, 40)? as usize;
    }
    if shnum == 0 || shstrndx >= shnum {
        return None;
    }
    let table_end = shoff.checked_add(shnum.checked_mul(shentsize)?)?;
    if table_end > elf.len() {
        return None;
    }

    let shstr_hdr_off = shoff.checked_add(shstrndx.checked_mul(shentsize)?)?;
    let shstr_hdr = elf.get(shstr_hdr_off..shstr_hdr_off.checked_add(64)?)?;
    let shstr_off = usize::try_from(read_u64_le(shstr_hdr, 24)?).ok()?;
    let shstr_size = usize::try_from(read_u64_le(shstr_hdr, 32)?).ok()?;
    let shstrtab = elf.get(shstr_off..shstr_off.checked_add(shstr_size)?)?;

    let mut text_info: Option<(u64, usize, &[u8])> = None;
    let mut gopclntab_slice: Option<&[u8]> = None;
    let mut rodata_slice: Option<&[u8]> = None;

    for i in 0..shnum {
        let hdr_off = shoff + i * shentsize;
        let hdr = elf.get(hdr_off..hdr_off + 64)?;
        let sh_name = read_u32_le(hdr, 0)? as usize;
        let sh_type = read_u32_le(hdr, 4)?;
        if sh_type == 8 {
            // SHT_NOBITS has no file-backed bytes.
            continue;
        }
        let Some(name_tail) = shstrtab.get(sh_name..) else {
            continue;
        };
        let name_end = name_tail.iter().position(|&b| b == 0).unwrap_or(name_tail.len());
        let name = &name_tail[..name_end];
        if name != b".text" && name != b".gopclntab" && name != b".rodata" {
            continue;
        }
        let sh_addr = read_u64_le(hdr, 16)?;
        let sh_offset = usize::try_from(read_u64_le(hdr, 24)?).ok()?;
        let sh_size = usize::try_from(read_u64_le(hdr, 32)?).ok()?;
        let slice = elf.get(sh_offset..sh_offset.checked_add(sh_size)?)?;
        match name {
            b".text" => text_info = Some((sh_addr, sh_offset, slice)),
            b".gopclntab" => gopclntab_slice = Some(slice),
            b".rodata" => rodata_slice = Some(slice),
            _ => {}
        }
    }

    let (text_va_abs, text_raw_ptr, text) = text_info?;
    Some(BinarySections {
        text_va_abs,
        text_raw_ptr,
        text,
        pcln_sections: [gopclntab_slice, rodata_slice],
    })
}

fn parse_binary_sections(bin: &[u8]) -> Option<BinarySections<'_>> {
    if bin.get(0..2) == Some(b"MZ") {
        parse_pe_sections(bin)
    } else if bin.get(0..4) == Some(b"\x7FELF") {
        parse_elf64_sections(bin)
    } else {
        None
    }
}

/// Resolves the byte range `(start_in_text, end_in_text)` of `TARGET_GO_SYMBOL` via Go 1.20+ `gopclntab`.
fn find_go_func_bounds_in_text(sections: &BinarySections<'_>) -> Option<(usize, usize)> {
    for pcln_slice in sections.pcln_sections.into_iter().flatten() {
        if let Some(bounds) =
            find_go_func_bounds_in_slice(sections.text_va_abs, sections.text.len(), pcln_slice)
        {
            return Some(bounds);
        }
    }
    None
}

fn find_go_func_bounds_in_slice(
    text_va_abs: u64,
    text_len: usize,
    pcln_slice: &[u8],
) -> Option<(usize, usize)> {
    let mut search_from = 0usize;

    while let Some(rel_idx) = pcln_slice[search_from..]
        .windows(GOPCLNTAB_MAGIC.len())
        .position(|w| w == GOPCLNTAB_MAGIC)
    {
        let pcln = search_from + rel_idx;
        search_from = pcln + 4;

        let Some(hdr) = pcln_slice.get(pcln..pcln + 72) else {
            continue;
        };
        let min_lc = hdr[6];
        let ptr_size = hdr[7];
        if min_lc != 1 || ptr_size != 8 {
            continue;
        }

        let nfunc = read_u64_le(hdr, 8)? as usize;
        let text_start = read_u64_le(hdr, 24)?;
        let funcname_off = read_u64_le(hdr, 32)? as usize;
        let cu_off = read_u64_le(hdr, 40)? as usize;
        let pcln_off = read_u64_le(hdr, 64)? as usize;

        if nfunc == 0 || nfunc > 2_000_000 || cu_off <= funcname_off {
            continue;
        }
        let Some(funcnames) = pcln_slice.get(pcln + funcname_off..pcln + cu_off) else {
            continue;
        };
        let ftab_bytes = (nfunc + 1).checked_mul(8)?;
        let Some(ftab) = pcln_slice.get(pcln + pcln_off..pcln + pcln_off + ftab_bytes) else {
            continue;
        };

        let base_delta: i128 = if text_start == 0 {
            0
        } else {
            i128::from(text_start) - i128::from(text_va_abs)
        };

        for i in 0..nfunc {
            let entry_off = read_u32_le(ftab, i * 8)?;
            let func_off = read_u32_le(ftab, i * 8 + 4)? as usize;
            let name_off = read_i32_le(pcln_slice, pcln + pcln_off + func_off + 4)?;
            if name_off < 0 {
                continue;
            }
            let name_start = name_off as usize;
            let Some(tail) = funcnames.get(name_start..) else {
                continue;
            };
            let end = tail.iter().position(|&b| b == 0).unwrap_or(tail.len());
            let fname = &tail[..end];
            if !fname
                .windows(TARGET_GO_SYMBOL.len())
                .any(|w| w == TARGET_GO_SYMBOL)
            {
                continue;
            }

            let next_entry_off = read_u32_le(ftab, (i + 1) * 8)?;
            let Ok(start) = usize::try_from(base_delta + i128::from(entry_off)) else {
                continue;
            };
            let Ok(end_pos) = usize::try_from(base_delta + i128::from(next_entry_off)) else {
                continue;
            };
            if start < end_pos && end_pos <= text_len {
                return Some((start, end_pos));
            }
        }
    }

    None
}

fn is_valid_reg_modrm_78_7f(b: u8) -> bool {
    (0x78..=0x7F).contains(&b) && b != 0x7C // 0x7C encodes SIB [rsp+disp8]
}

fn is_valid_reg_modrm_40_47(b: u8) -> bool {
    (0x40..=0x47).contains(&b) && b != 0x44 // 0x44 encodes SIB [rsp+disp8]
}

/// Scans the scoped `PersonalAuthValidator.Validate` body for either an unpatched (`0`)
/// `cmp byte ptr [reg+8], 0; je rel8/rel32` or an already-patched (`1`) `mov byte ptr [reg+8], 1; nop+`.
fn find_gate_inside_func(
    text_raw_ptr: usize,
    func_start_in_text: usize,
    body: &[u8],
) -> Option<(bool, AlphaSite)> {
    // 1. Check unpatched: 80 [78..7F != 7C] 08 00 (74 rel8 | 0F 84 rel32)
    let mut unpatched_hits: Vec<AlphaSite> = Vec::new();
    for i in 0..body.len() {
        if i + 6 <= body.len()
            && body[i] == 0x80
            && is_valid_reg_modrm_78_7f(body[i + 1])
            && body[i + 2] == 0x08
            && body[i + 3] == 0x00
        {
            let reg = body[i + 1] - 0x78;
            let mov_modrm = 0x40 + reg;
            if body[i + 4] == 0x74 {
                let orig_bytes = body[i..i + 6].to_vec();
                let patch_bytes = vec![0xC6, mov_modrm, 0x08, 0x01, 0x90, 0x90];
                unpatched_hits.push(AlphaSite {
                    file_offset: (text_raw_ptr + func_start_in_text + i) as u64,
                    orig_bytes,
                    patch_bytes,
                });
            } else if i + 10 <= body.len() && body[i + 4] == 0x0F && body[i + 5] == 0x84 {
                let orig_bytes = body[i..i + 10].to_vec();
                let patch_bytes = vec![
                    0xC6, mov_modrm, 0x08, 0x01, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90,
                ];
                unpatched_hits.push(AlphaSite {
                    file_offset: (text_raw_ptr + func_start_in_text + i) as u64,
                    orig_bytes,
                    patch_bytes,
                });
            }
        }
    }
    if unpatched_hits.len() == 1 {
        return Some((false, unpatched_hits.remove(0)));
    }
    if unpatched_hits.len() > 1 {
        return None;
    }

    // 2. Check already patched: C6 [40..47 != 44] 08 01 90 90
    let mut patched_hits: Vec<AlphaSite> = Vec::new();
    for i in 0..body.len() {
        if i + 6 <= body.len()
            && body[i] == 0xC6
            && is_valid_reg_modrm_40_47(body[i + 1])
            && body[i + 2] == 0x08
            && body[i + 3] == 0x01
            && body[i + 4] == 0x90
            && body[i + 5] == 0x90
        {
            patched_hits.push(AlphaSite {
                file_offset: (text_raw_ptr + func_start_in_text + i) as u64,
                orig_bytes: Vec::new(),
                patch_bytes: body[i..i + 6].to_vec(),
            });
        }
    }
    if patched_hits.len() == 1 {
        return Some((true, patched_hits.remove(0)));
    }

    None
}

fn find_unique_match(re: &Regex, text: &[u8]) -> Option<usize> {
    let mut it = re.find_iter(text);
    let first = it.next()?;
    if it.next().is_some() {
        return None;
    }
    Some(first.start())
}

/// Finds the file offset of the original (`0`) alpha gate in a PE64 or ELF64 x86-64 binary (gopclntab first, AOB fallback).
pub fn find_alpha_gate_file_offset(bin: &[u8]) -> Option<u64> {
    let sections = parse_binary_sections(bin)?;
    if let Some((start, end)) = find_go_func_bounds_in_text(&sections) {
        if let Some((false, site)) =
            find_gate_inside_func(sections.text_raw_ptr, start, &sections.text[start..end])
        {
            return Some(site.file_offset);
        }
        return None;
    }
    let rel = find_unique_match(&ALPHA_ORIG_RE, sections.text)?;
    Some((sections.text_raw_ptr + rel) as u64)
}

/// Finds the file offset of the already-patched (`1`) alpha gate in a PE64 or ELF64 x86-64 binary (gopclntab first, AOB fallback).
pub fn find_patched_gate_file_offset(bin: &[u8]) -> Option<u64> {
    let sections = parse_binary_sections(bin)?;
    if let Some((start, end)) = find_go_func_bounds_in_text(&sections) {
        if let Some((true, site)) =
            find_gate_inside_func(sections.text_raw_ptr, start, &sections.text[start..end])
        {
            return Some(site.file_offset);
        }
        return None;
    }
    let rel = find_unique_match(&ALPHA_PATCHED_RE, sections.text)?;
    Some((sections.text_raw_ptr + rel) as u64)
}

fn find_unpatched_site(bin: &[u8]) -> Option<AlphaSite> {
    let sections = parse_binary_sections(bin)?;
    if let Some((start, end)) = find_go_func_bounds_in_text(&sections) {
        if let Some((false, site)) =
            find_gate_inside_func(sections.text_raw_ptr, start, &sections.text[start..end])
        {
            return Some(site);
        }
        return None;
    }
    let rel = find_unique_match(&ALPHA_ORIG_RE, sections.text)?;
    let off = sections.text_raw_ptr + rel;
    Some(AlphaSite {
        file_offset: off as u64,
        orig_bytes: bin.get(off..off + 6)?.to_vec(),
        patch_bytes: ALPHA_PATCH_BYTES.to_vec(),
    })
}

fn backup_file_path(data_dir: Option<&Path>) -> Option<PathBuf> {
    data_dir.map(|d| d.join("alpha_gate_backup.json"))
}

fn write_bytes_at(binary_path: &Path, file_offset: u64, bytes: &[u8]) -> Result<(), String> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(true)
        .open(binary_path)
        .map_err(|e| format!("failed to open {} for write: {e}", binary_path.display()))?;
    file.seek(SeekFrom::Start(file_offset))
        .map_err(|e| format!("seek failed: {e}"))?;
    file.write_all(bytes)
        .map_err(|e| format!("write failed: {e}"))?;
    file.sync_all().map_err(|e| format!("sync failed: {e}"))?;
    Ok(())
}

fn read_bytes_at(binary_path: &Path, file_offset: u64, len: usize) -> Result<Vec<u8>, String> {
    let mut file = OpenOptions::new()
        .read(true)
        .open(binary_path)
        .map_err(|e| format!("failed to open {} for read: {e}", binary_path.display()))?;
    file.seek(SeekFrom::Start(file_offset))
        .map_err(|e| format!("seek failed: {e}"))?;
    let mut buf = vec![0u8; len];
    file.read_exact(&mut buf)
        .map_err(|e| format!("read failed: {e}"))?;
    Ok(buf)
}

/// Ensures `binary_path` on disk matches `enabled` (`true` -> `1`, `false` -> `0`).
///
/// Supports Windows PE64 and Linux ELF64 (x86-64) binaries. Requires a `data_dir`
/// for saving per-path backup records in `<data_dir>/alpha_gate_backup.json` so
/// switching between binary paths never clobbers an earlier binary's backup.
pub fn sync_alpha_override_on_disk(
    binary_path: &Path,
    data_dir: Option<&Path>,
    enabled: bool,
) -> Result<AlphaDiskOutcome, String> {
    let backup_path = backup_file_path(data_dir);

    if enabled {
        let bin = fs::read(binary_path)
            .map_err(|e| format!("failed to read {}: {e}", binary_path.display()))?;
        if let Some(site) = find_unpatched_site(&bin) {
            let Some(bp) = backup_path else {
                return Err(
                    "refusing to patch binary without a backup data directory".to_string(),
                );
            };
            let binary_path_str = binary_path.to_string_lossy().to_string();
            let mut entries = load_backups(&bp)?;
            let new_backup = AlphaBackup {
                binary_path: binary_path_str.clone(),
                file_offset: site.file_offset,
                file_len: bin.len() as u64,
                orig_bytes: site.orig_bytes.clone(),
                patch_bytes: site.patch_bytes.clone(),
            };
            if let Some(existing) = entries.iter_mut().find(|e| e.binary_path == binary_path_str) {
                *existing = new_backup;
            } else {
                entries.push(new_backup);
            }
            save_backups(&bp, &entries)?;

            write_bytes_at(binary_path, site.file_offset, &site.patch_bytes)?;
            return Ok(AlphaDiskOutcome::Updated {
                enabled: true,
                file_offset: site.file_offset,
            });
        }

        if find_patched_gate_file_offset(&bin).is_some() {
            return Ok(AlphaDiskOutcome::AlreadyMatches(true));
        }

        return Err("alpha gate pattern not found or not unique in .text".to_string());
    }

    // enabled == false: restore original bytes if we previously patched this exact file.
    let Some(bp) = backup_path else {
        return Ok(AlphaDiskOutcome::AlreadyMatches(false));
    };
    if !bp.is_file() {
        return Ok(AlphaDiskOutcome::AlreadyMatches(false));
    }

    let mut entries = load_backups(&bp)?;
    let path_str = binary_path.to_string_lossy().to_string();
    let Some(pos) = entries.iter().position(|b| b.binary_path == path_str) else {
        return Ok(AlphaDiskOutcome::AlreadyMatches(false));
    };
    let backup = entries[pos].clone();

    let meta = fs::metadata(binary_path)
        .map_err(|e| format!("stat failed for {}: {e}", binary_path.display()))?;
    if backup.file_len != meta.len() {
        return Ok(AlphaDiskOutcome::AlreadyMatches(false));
    }

    if backup.orig_bytes.is_empty() || backup.orig_bytes.len() != backup.patch_bytes.len() {
        return Err("corrupt alpha gate backup length".to_string());
    }

    let current = read_bytes_at(binary_path, backup.file_offset, backup.orig_bytes.len())?;
    if current == backup.orig_bytes {
        entries.remove(pos);
        save_backups(&bp, &entries)?;
        return Ok(AlphaDiskOutcome::AlreadyMatches(false));
    }
    if current != backup.patch_bytes {
        return Err(format!(
            "unexpected bytes at 0x{:X}; refusing to overwrite",
            backup.file_offset
        ));
    }

    write_bytes_at(binary_path, backup.file_offset, &backup.orig_bytes)?;
    entries.remove(pos);
    save_backups(&bp, &entries)?;
    Ok(AlphaDiskOutcome::Updated {
        enabled: false,
        file_offset: backup.file_offset,
    })
}

/// Inspects the current on-disk state (`patched` / `unpatched` / `unknown`) of `binary_path`
/// and whether a valid backup exists to revert it back to `0`.
pub fn inspect_alpha_gate_status(
    binary_path: Option<&Path>,
    data_dir: Option<&Path>,
) -> AlphaGateStatus {
    let Some(path) = binary_path else {
        return AlphaGateStatus {
            state: "unknown".to_string(),
            can_restore: false,
            binary_path: None,
        };
    };
    let path_str = path.to_string_lossy().to_string();
    let Ok(bin) = fs::read(path) else {
        return AlphaGateStatus {
            state: "unknown".to_string(),
            can_restore: false,
            binary_path: Some(path_str),
        };
    };

    if find_patched_gate_file_offset(&bin).is_some() {
        let can_restore = backup_file_path(data_dir)
            .and_then(|bp| load_backups(&bp).ok())
            .is_some_and(|entries| {
                entries
                    .iter()
                    .any(|b| b.binary_path == path_str && b.file_len == bin.len() as u64)
            });
        return AlphaGateStatus {
            state: "patched".to_string(),
            can_restore,
            binary_path: Some(path_str),
        };
    }

    if find_alpha_gate_file_offset(&bin).is_some() {
        return AlphaGateStatus {
            state: "unpatched".to_string(),
            can_restore: false,
            binary_path: Some(path_str),
        };
    }

    AlphaGateStatus {
        state: "unknown".to_string(),
        can_restore: false,
        binary_path: Some(path_str),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn build_synthetic_pe(text_payload: &[u8], rdata_payload: Option<&[u8]>) -> Vec<u8> {
        let rdata_len = rdata_payload.map(|r| r.len()).unwrap_or(0);
        let num_sec: u16 = if rdata_payload.is_some() { 2 } else { 1 };
        let text_off = 0x400usize;
        let rdata_off = text_off + text_payload.len();
        let mut pe = vec![0u8; rdata_off + rdata_len];

        pe[0..2].copy_from_slice(b"MZ");
        pe[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
        pe[0x80..0x84].copy_from_slice(b"PE\0\0");
        pe[0x86..0x88].copy_from_slice(&num_sec.to_le_bytes());
        pe[0x94..0x96].copy_from_slice(&0xF0u16.to_le_bytes());
        pe[0x98 + 24..0x98 + 32].copy_from_slice(&0x140000000u64.to_le_bytes()); // ImageBase

        let sec0 = 0x80 + 24 + 0xF0;
        pe[sec0..sec0 + 8].copy_from_slice(b".text\0\0\0");
        pe[sec0 + 12..sec0 + 16].copy_from_slice(&0x1000u32.to_le_bytes());
        pe[sec0 + 16..sec0 + 20].copy_from_slice(&(text_payload.len() as u32).to_le_bytes());
        pe[sec0 + 20..sec0 + 24].copy_from_slice(&(text_off as u32).to_le_bytes());
        pe[text_off..text_off + text_payload.len()].copy_from_slice(text_payload);

        if let Some(rd) = rdata_payload {
            let sec1 = sec0 + 40;
            pe[sec1..sec1 + 8].copy_from_slice(b".rdata\0\0");
            pe[sec1 + 12..sec1 + 16].copy_from_slice(&0x20000u32.to_le_bytes());
            pe[sec1 + 16..sec1 + 20].copy_from_slice(&(rd.len() as u32).to_le_bytes());
            pe[sec1 + 20..sec1 + 24].copy_from_slice(&(rdata_off as u32).to_le_bytes());
            pe[rdata_off..rdata_off + rd.len()].copy_from_slice(rd);
        }
        pe
    }

    fn build_synthetic_gopclntab(func_start: u32, func_end: u32, symbol_name: &[u8]) -> Vec<u8> {
        let mut rdata = vec![0u8; 0x200];
        rdata[0..6].copy_from_slice(&GOPCLNTAB_MAGIC);
        rdata[6] = 1; // minLC
        rdata[7] = 8; // ptrSize

        let funcname_off = 0x48usize;
        let cu_off = funcname_off + symbol_name.len() + 1;
        let pcln_off = 0x100usize;

        rdata[8..16].copy_from_slice(&1u64.to_le_bytes()); // nfunc = 1
        rdata[24..32].copy_from_slice(&0u64.to_le_bytes()); // textStart = 0 (relative to .text)
        rdata[32..40].copy_from_slice(&(funcname_off as u64).to_le_bytes());
        rdata[40..48].copy_from_slice(&(cu_off as u64).to_le_bytes());
        rdata[64..72].copy_from_slice(&(pcln_off as u64).to_le_bytes());

        rdata[funcname_off..funcname_off + symbol_name.len()].copy_from_slice(symbol_name);
        rdata[funcname_off + symbol_name.len()] = 0;

        // ftab: (entry0=func_start, func_off=16), (entry1=func_end, func_off=0)
        rdata[pcln_off..pcln_off + 4].copy_from_slice(&func_start.to_le_bytes());
        rdata[pcln_off + 4..pcln_off + 8].copy_from_slice(&16u32.to_le_bytes());
        rdata[pcln_off + 8..pcln_off + 12].copy_from_slice(&func_end.to_le_bytes());
        rdata[pcln_off + 12..pcln_off + 16].copy_from_slice(&0u32.to_le_bytes());
        // _func struct at pcln_off + 16: nameOff = 0 at +4
        rdata[pcln_off + 16 + 4..pcln_off + 16 + 8].copy_from_slice(&0i32.to_le_bytes());

        rdata
    }

    #[test]
    fn gopclntab_finds_rcx_and_long_je_and_restores() {
        let dir = tempdir().expect("tempdir");
        let exe_path = dir.path().join("language_server.exe");
        let data_dir = dir.path().join("data");

        let mut text = vec![0x90u8; 64];
        // Duplicate noise outside the target function (should be ignored because gopclntab scopes to 32..64).
        text[0..6].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x10]);
        // Inside Validate (offset 32..64): cmp byte ptr [rcx+8], 0; je rel32 (+0x80)
        let long_orig = [0x80, 0x79, 0x08, 0x00, 0x0F, 0x84, 0x80, 0x00, 0x00, 0x00];
        text[40..40 + long_orig.len()].copy_from_slice(&long_orig);

        let rdata = build_synthetic_gopclntab(
            32,
            64,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );
        let original_pe = build_synthetic_pe(&text, Some(&rdata));
        fs::write(&exe_path, &original_pe).expect("write exe");

        let res1 = sync_alpha_override_on_disk(&exe_path, Some(&data_dir), true).expect("enable");
        assert_eq!(
            res1,
            AlphaDiskOutcome::Updated {
                enabled: true,
                file_offset: 0x428
            }
        );
        let patched_pe = fs::read(&exe_path).expect("read patched");
        assert_eq!(
            &patched_pe[0x428..0x432],
            &[0xC6, 0x41, 0x08, 0x01, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90]
        );
        assert_eq!(
            inspect_alpha_gate_status(Some(&exe_path), Some(&data_dir)).state,
            "patched"
        );

        let res2 =
            sync_alpha_override_on_disk(&exe_path, Some(&data_dir), false).expect("disable");
        assert_eq!(
            res2,
            AlphaDiskOutcome::Updated {
                enabled: false,
                file_offset: 0x428
            }
        );
        assert_eq!(fs::read(&exe_path).expect("restored"), original_pe);
    }

    #[test]
    fn fallback_aob_round_trips_when_gopclntab_absent() {
        let dir = tempdir().expect("tempdir");
        let exe_path = dir.path().join("language_server.exe");
        let data_dir = dir.path().join("data");

        let mut payload = vec![0x90u8; 32];
        let orig_seq = [
            0x80, 0x78, 0x08, 0x00, 0x74, 0x30, 0x48, 0x8B, 0x54, 0x24, 0x78, 0x48, 0x89, 0x50,
            0x60,
        ];
        payload[8..8 + orig_seq.len()].copy_from_slice(&orig_seq);
        let original_pe = build_synthetic_pe(&payload, None);
        fs::write(&exe_path, &original_pe).expect("write exe");

        let res1 = sync_alpha_override_on_disk(&exe_path, Some(&data_dir), true).expect("enable");
        assert_eq!(
            res1,
            AlphaDiskOutcome::Updated {
                enabled: true,
                file_offset: 0x408
            }
        );
        let patched_pe = fs::read(&exe_path).expect("read patched");
        assert_eq!(&patched_pe[0x408..0x40E], &ALPHA_PATCH_BYTES);

        let res2 =
            sync_alpha_override_on_disk(&exe_path, Some(&data_dir), false).expect("disable");
        assert_eq!(
            res2,
            AlphaDiskOutcome::Updated {
                enabled: false,
                file_offset: 0x408
            }
        );
        assert_eq!(fs::read(&exe_path).expect("restored"), original_pe);
    }

    #[test]
    fn matrix_all_valid_registers_and_rejects_rsp_sib() {
        let dir = tempdir().expect("tempdir");
        let data_dir = dir.path().join("data");
        let rdata = build_synthetic_gopclntab(
            16,
            48,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );

        for (idx, modrm) in [0x78u8, 0x79, 0x7A, 0x7B, 0x7D, 0x7E, 0x7F]
            .into_iter()
            .enumerate()
        {
            let exe_path = dir.path().join(format!("ls_{idx}.exe"));
            let mut text = vec![0x90u8; 48];
            text[20..26].copy_from_slice(&[0x80, modrm, 0x08, 0x00, 0x74, 0x20]);
            let orig_pe = build_synthetic_pe(&text, Some(&rdata));
            fs::write(&exe_path, &orig_pe).expect("write");

            let st0 = inspect_alpha_gate_status(Some(&exe_path), Some(&data_dir));
            assert_eq!(st0.state, "unpatched");
            assert!(!st0.can_restore);

            sync_alpha_override_on_disk(&exe_path, Some(&data_dir), true).expect("enable");
            let st1 = inspect_alpha_gate_status(Some(&exe_path), Some(&data_dir));
            assert_eq!(st1.state, "patched");
            assert!(st1.can_restore);

            let patched = fs::read(&exe_path).expect("read");
            let expected_mov = 0x40 + (modrm - 0x78);
            assert_eq!(&patched[0x414..0x41A], &[0xC6, expected_mov, 0x08, 0x01, 0x90, 0x90]);

            sync_alpha_override_on_disk(&exe_path, Some(&data_dir), false).expect("disable");
            assert_eq!(fs::read(&exe_path).expect("restored"), orig_pe);
        }

        // 0x7C ([rsp+8] SIB) must be rejected as non-register gate.
        let bad_exe = dir.path().join("ls_sib.exe");
        let mut bad_text = vec![0x90u8; 48];
        bad_text[20..26].copy_from_slice(&[0x80, 0x7C, 0x08, 0x00, 0x74, 0x20]);
        fs::write(&bad_exe, build_synthetic_pe(&bad_text, Some(&rdata))).expect("write sib");
        assert_eq!(
            inspect_alpha_gate_status(Some(&bad_exe), Some(&data_dir)).state,
            "unknown"
        );
    }

    #[test]
    fn refuses_revert_if_binary_replaced_after_backup() {
        let dir = tempdir().expect("tempdir");
        let exe_path = dir.path().join("language_server.exe");
        let data_dir = dir.path().join("data");
        let rdata = build_synthetic_gopclntab(
            0,
            32,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );

        let mut text = vec![0x90u8; 32];
        text[8..14].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x10]);
        fs::write(&exe_path, build_synthetic_pe(&text, Some(&rdata))).expect("write");
        sync_alpha_override_on_disk(&exe_path, Some(&data_dir), true).expect("patch");

        // Simulate external update changing file size.
        let mut updated = vec![0x90u8; 64];
        updated[8..14].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x10]);
        let updated_pe = build_synthetic_pe(&updated, Some(&rdata));
        fs::write(&exe_path, &updated_pe).expect("write updated");

        let res = sync_alpha_override_on_disk(&exe_path, Some(&data_dir), false).expect("skip");
        assert_eq!(res, AlphaDiskOutcome::AlreadyMatches(false));
        assert_eq!(fs::read(&exe_path).expect("unchanged"), updated_pe);
    }

    fn build_synthetic_elf64(
        machine: u16,
        text_va: u64,
        text_payload: &[u8],
        extra_section: Option<(&[u8], &[u8])>,
    ) -> Vec<u8> {
        let mut shstrtab = vec![0u8]; // index 0 = ""
        let shstr_name = shstrtab.len() as u32;
        shstrtab.extend_from_slice(b".shstrtab\0");
        let text_name = shstrtab.len() as u32;
        shstrtab.extend_from_slice(b".text\0");
        let extra_name = extra_section.map(|(name, _)| {
            let off = shstrtab.len() as u32;
            shstrtab.extend_from_slice(name);
            shstrtab.push(0);
            off
        });

        let shstr_off = 0x100usize;
        let text_off = 0x200usize;
        let extra_off = text_off + text_payload.len();
        let extra_len = extra_section.map(|(_, data)| data.len()).unwrap_or(0);
        let shoff = extra_off + extra_len;
        let shnum: u16 = if extra_section.is_some() { 4 } else { 3 };
        let shstrndx: u16 = 1;

        let mut elf = vec![0u8; shoff + shnum as usize * 64];
        elf[0..4].copy_from_slice(b"\x7FELF");
        elf[4] = 2; // ELFCLASS64
        elf[5] = 1; // ELFDATA2LSB
        elf[6] = 1; // EV_CURRENT
        elf[16..18].copy_from_slice(&2u16.to_le_bytes()); // ET_EXEC
        elf[18..20].copy_from_slice(&machine.to_le_bytes());
        elf[20..24].copy_from_slice(&1u32.to_le_bytes());
        elf[40..48].copy_from_slice(&(shoff as u64).to_le_bytes());
        elf[52..54].copy_from_slice(&64u16.to_le_bytes()); // e_ehsize
        elf[58..60].copy_from_slice(&64u16.to_le_bytes()); // e_shentsize
        elf[60..62].copy_from_slice(&shnum.to_le_bytes());
        elf[62..64].copy_from_slice(&shstrndx.to_le_bytes());

        elf[shstr_off..shstr_off + shstrtab.len()].copy_from_slice(&shstrtab);
        elf[text_off..text_off + text_payload.len()].copy_from_slice(text_payload);
        if let Some((_, data)) = extra_section {
            elf[extra_off..extra_off + data.len()].copy_from_slice(data);
        }

        let write_shdr = |buf: &mut [u8], idx: usize, name: u32, sh_type: u32, addr: u64, off: usize, size: usize| {
            let s = shoff + idx * 64;
            buf[s..s + 4].copy_from_slice(&name.to_le_bytes());
            buf[s + 4..s + 8].copy_from_slice(&sh_type.to_le_bytes());
            buf[s + 16..s + 24].copy_from_slice(&addr.to_le_bytes());
            buf[s + 24..s + 32].copy_from_slice(&(off as u64).to_le_bytes());
            buf[s + 32..s + 40].copy_from_slice(&(size as u64).to_le_bytes());
        };

        // Section 0: SHT_NULL
        write_shdr(&mut elf, 1, shstr_name, 3, 0, shstr_off, shstrtab.len()); // SHT_STRTAB
        write_shdr(&mut elf, 2, text_name, 1, text_va, text_off, text_payload.len()); // SHT_PROGBITS
        if let (Some(name_off), Some((_, data))) = (extra_name, extra_section) {
            write_shdr(&mut elf, 3, name_off, 1, 0x800000, extra_off, data.len());
        }
        elf
    }

    #[test]
    fn elf64_gopclntab_finds_patches_and_restores_preserving_permissions() {
        let dir = tempdir().expect("tempdir");
        let bin_path = dir.path().join("language_server");
        let data_dir = dir.path().join("data");

        let mut text = vec![0x90u8; 0x160];
        // Duplicate noise outside the target function.
        text[0..6].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x10]);
        // Inside Validate (offset 0x120..0x140 in .text): cmp byte ptr [rsi+8], 0; je rel32
        let long_orig = [0x80, 0x7E, 0x08, 0x00, 0x0F, 0x84, 0x40, 0x00, 0x00, 0x00];
        text[0x124..0x124 + long_orig.len()].copy_from_slice(&long_orig);

        let text_va = 0x401000u64;
        let mut pcln = build_synthetic_gopclntab(
            32,
            64,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );
        pcln[24..32].copy_from_slice(&(text_va + 0x100).to_le_bytes());

        let original_elf = build_synthetic_elf64(62, text_va, &text, Some((b".gopclntab", &pcln)));
        fs::write(&bin_path, &original_elf).expect("write elf");
        let orig_perms = fs::metadata(&bin_path).expect("meta").permissions();

        let res1 = sync_alpha_override_on_disk(&bin_path, Some(&data_dir), true).expect("enable");
        assert_eq!(
            res1,
            AlphaDiskOutcome::Updated {
                enabled: true,
                file_offset: 0x324,
            }
        );
        let patched = fs::read(&bin_path).expect("read patched");
        assert_eq!(
            &patched[0x324..0x32E],
            &[0xC6, 0x46, 0x08, 0x01, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90]
        );
        assert_eq!(
            fs::metadata(&bin_path).expect("meta patched").permissions(),
            orig_perms
        );
        let st = inspect_alpha_gate_status(Some(&bin_path), Some(&data_dir));
        assert_eq!(st.state, "patched");
        assert!(st.can_restore);

        let res2 = sync_alpha_override_on_disk(&bin_path, Some(&data_dir), false).expect("disable");
        assert_eq!(
            res2,
            AlphaDiskOutcome::Updated {
                enabled: false,
                file_offset: 0x324,
            }
        );
        assert_eq!(fs::read(&bin_path).expect("restored"), original_elf);
        assert_eq!(
            fs::metadata(&bin_path).expect("meta restored").permissions(),
            orig_perms
        );
        assert!(!data_dir.join("alpha_gate_backup.json").exists());
    }

    #[test]
    fn elf64_rodata_and_aob_fallback_and_arm64_rejected() {
        let dir = tempdir().expect("tempdir");
        let data_dir = dir.path().join("data");

        // 1. gopclntab inside .rodata
        let mut text = vec![0x90u8; 48];
        text[20..26].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x18]);
        let rodata = build_synthetic_gopclntab(
            16,
            48,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );
        let rodata_path = dir.path().join("ls_rodata");
        let rodata_elf = build_synthetic_elf64(62, 0x401000, &text, Some((b".rodata", &rodata)));
        fs::write(&rodata_path, &rodata_elf).expect("write rodata elf");
        assert_eq!(
            inspect_alpha_gate_status(Some(&rodata_path), Some(&data_dir)).state,
            "unpatched"
        );
        assert_eq!(find_alpha_gate_file_offset(&rodata_elf), Some(0x214));

        // 2. AOB fallback when neither .gopclntab nor .rodata is present
        let mut aob_text = vec![0x90u8; 32];
        let orig_seq = [
            0x80, 0x78, 0x08, 0x00, 0x74, 0x30, 0x48, 0x8B, 0x54, 0x24, 0x78, 0x48, 0x89, 0x50,
            0x60,
        ];
        aob_text[8..8 + orig_seq.len()].copy_from_slice(&orig_seq);
        let aob_path = dir.path().join("ls_aob");
        let aob_elf = build_synthetic_elf64(62, 0x401000, &aob_text, None);
        fs::write(&aob_path, &aob_elf).expect("write aob elf");
        sync_alpha_override_on_disk(&aob_path, Some(&data_dir), true).expect("patch aob");
        assert_eq!(
            &fs::read(&aob_path).expect("read aob")[0x208..0x20E],
            &ALPHA_PATCH_BYTES
        );
        sync_alpha_override_on_disk(&aob_path, Some(&data_dir), false).expect("restore aob");
        assert_eq!(fs::read(&aob_path).expect("restored aob"), aob_elf);

        // 3. ARM64 ELF64 (EM_AARCH64 = 183) must be rejected cleanly without modifying bytes.
        let arm_path = dir.path().join("ls_arm64");
        let arm_elf = build_synthetic_elf64(183, 0x401000, &aob_text, None);
        fs::write(&arm_path, &arm_elf).expect("write arm64 elf");
        let arm_perms = fs::metadata(&arm_path).expect("meta arm").permissions();
        assert_eq!(
            inspect_alpha_gate_status(Some(&arm_path), Some(&data_dir)).state,
            "unknown"
        );
        assert!(sync_alpha_override_on_disk(&arm_path, Some(&data_dir), true).is_err());
        assert_eq!(fs::read(&arm_path).expect("unchanged arm64"), arm_elf);
        assert_eq!(
            fs::metadata(&arm_path).expect("meta arm after").permissions(),
            arm_perms
        );
    }

    #[test]
    fn refuses_patch_without_data_dir_and_preserves_backups_across_multiple_paths() {
        let dir = tempdir().expect("tempdir");
        let data_dir = dir.path().join("data");
        let rdata = build_synthetic_gopclntab(
            0,
            32,
            b"google3/third_party/jetski/language_server/auth_client/authclient.(*PersonalAuthValidator).Validate",
        );
        let mut text = vec![0x90u8; 32];
        text[8..14].copy_from_slice(&[0x80, 0x78, 0x08, 0x00, 0x74, 0x10]);
        let orig_pe = build_synthetic_pe(&text, Some(&rdata));
        let orig_elf = build_synthetic_elf64(62, 0x401000, &text, Some((b".gopclntab", &rdata)));

        let bin_a = dir.path().join("language_server_a.exe");
        let bin_b = dir.path().join("language_server_b");
        fs::write(&bin_a, &orig_pe).expect("write a");
        fs::write(&bin_b, &orig_elf).expect("write b");
        let perms_a = fs::metadata(&bin_a).expect("meta a").permissions();
        let perms_b = fs::metadata(&bin_b).expect("meta b").permissions();

        // 1. Missing data_dir refuses to patch both PE and ELF and leaves bytes + permissions intact.
        assert!(sync_alpha_override_on_disk(&bin_a, None, true).is_err());
        assert_eq!(fs::read(&bin_a).expect("a unchanged"), orig_pe);
        assert_eq!(fs::metadata(&bin_a).expect("meta a").permissions(), perms_a);

        assert!(sync_alpha_override_on_disk(&bin_b, None, true).is_err());
        assert_eq!(fs::read(&bin_b).expect("b unchanged"), orig_elf);
        assert_eq!(fs::metadata(&bin_b).expect("meta b").permissions(), perms_b);

        // 2. Patch A, then switch to B and patch B: BOTH backups must remain valid and restorable!
        sync_alpha_override_on_disk(&bin_a, Some(&data_dir), true).expect("patch a");
        sync_alpha_override_on_disk(&bin_b, Some(&data_dir), true).expect("patch b");

        assert!(inspect_alpha_gate_status(Some(&bin_a), Some(&data_dir)).can_restore);
        assert!(inspect_alpha_gate_status(Some(&bin_b), Some(&data_dir)).can_restore);

        // 3. Restoring A preserves B's backup; restoring B then cleans up the backup file.
        sync_alpha_override_on_disk(&bin_a, Some(&data_dir), false).expect("restore a");
        assert_eq!(fs::read(&bin_a).expect("a restored"), orig_pe);
        assert!(inspect_alpha_gate_status(Some(&bin_b), Some(&data_dir)).can_restore);

        sync_alpha_override_on_disk(&bin_b, Some(&data_dir), false).expect("restore b");
        assert_eq!(fs::read(&bin_b).expect("b restored"), orig_elf);
        assert!(!data_dir.join("alpha_gate_backup.json").exists());
    }
}
