use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardMedia {
    /// "none" | "image" | "files"
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base64_data: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<String>,
}

impl ClipboardMedia {
    pub fn none() -> Self {
        Self {
            kind: "none".to_string(),
            mime_type: None,
            base64_data: None,
            paths: Vec::new(),
        }
    }
}

// Keep aligned with kMaxAttachmentBytes (15 MiB) in lib/ui/pages/chat/attachments.dart.
pub const MAX_CLIPBOARD_IMAGE_BYTES: usize = 15 * 1024 * 1024;
#[cfg(any(target_os = "windows", test))]
const MAX_SCANLINE_BYTES: usize = 64 * 1024 * 1024;
#[cfg(any(target_os = "windows", test))]
const OPEN_CLIPBOARD_MAX_ATTEMPTS: usize = 5;
#[cfg(any(target_os = "windows", test))]
const OPEN_CLIPBOARD_RETRY_DELAY: std::time::Duration = std::time::Duration::from_millis(10);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipFormat {
    Files,
    Png,
    Image,
    Dib,
    Text,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipKind {
    None,
    Files,
    Image,
    Dib,
}

/// Selects the clipboard payload kind to consume.
/// Explicit file lists and image formats (e.g. PNG) always win; when plain text
/// is present alongside only a synthesized CF_DIB, return `None` so text pastes.
pub fn choose_clipboard_kind(formats: &[ClipFormat]) -> ClipKind {
    if formats.contains(&ClipFormat::Files) {
        return ClipKind::Files;
    }
    if formats.contains(&ClipFormat::Png) || formats.contains(&ClipFormat::Image) {
        return ClipKind::Image;
    }
    if formats.contains(&ClipFormat::Text) {
        return ClipKind::None;
    }
    if formats.contains(&ClipFormat::Dib) {
        return ClipKind::Dib;
    }
    ClipKind::None
}

#[cfg(any(target_os = "windows", test))]
fn open_clipboard_retries<F, S>(max_attempts: usize, mut try_open: F, mut sleep: S) -> bool
where
    F: FnMut() -> bool,
    S: FnMut(std::time::Duration),
{
    let attempts = max_attempts.max(1);
    for attempt in 0..attempts {
        if try_open() {
            return true;
        }
        if attempt + 1 < attempts {
            sleep(OPEN_CLIPBOARD_RETRY_DELAY);
        }
    }
    false
}

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DibError {
    InvalidHeader,
    UnsupportedFormat,
    Truncated,
    TooLarge,
}

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Clone, Copy)]
struct ChannelMask {
    mask: u32,
    shift: u32,
    max: u32,
}

#[cfg(any(target_os = "windows", test))]
impl ChannelMask {
    fn from_mask(mask: u32) -> Option<Self> {
        if mask == 0 {
            return None;
        }
        let shift = mask.trailing_zeros();
        let max = mask >> shift;
        if max == 0 || !max.checked_add(1).is_some_and(u32::is_power_of_two) {
            return None;
        }
        Some(Self { mask, shift, max })
    }

    fn extract(self, pixel: u32) -> u8 {
        let raw = (pixel & self.mask) >> self.shift;
        if self.max == 255 {
            raw as u8
        } else {
            ((u64::from(raw) * 255 + u64::from(self.max) / 2) / u64::from(self.max)) as u8
        }
    }
}

/// Converts a Windows CF_DIB (24-bit BI_RGB or 32-bit BI_RGB / BI_BITFIELDS) to a
/// zlib-compressed PNG capped at `MAX_CLIPBOARD_IMAGE_BYTES`.
#[cfg(any(target_os = "windows", test))]
pub fn dib_to_png(dib: &[u8]) -> Result<Vec<u8>, DibError> {
    let header = dib.get(..40).ok_or(DibError::Truncated)?;
    let header_size = usize::try_from(u32::from_le_bytes(
        header[0..4].try_into().map_err(|_| DibError::InvalidHeader)?,
    ))
    .map_err(|_| DibError::InvalidHeader)?;
    let width = u32::try_from(i32::from_le_bytes(
        header[4..8].try_into().map_err(|_| DibError::InvalidHeader)?,
    ))
    .map_err(|_| DibError::InvalidHeader)?;
    let signed_height = i32::from_le_bytes(
        header[8..12].try_into().map_err(|_| DibError::InvalidHeader)?,
    );
    let height = signed_height.unsigned_abs();
    let planes = u16::from_le_bytes(
        header[12..14].try_into().map_err(|_| DibError::InvalidHeader)?,
    );
    let bpp = u16::from_le_bytes(
        header[14..16].try_into().map_err(|_| DibError::InvalidHeader)?,
    );
    let compression = u32::from_le_bytes(
        header[16..20].try_into().map_err(|_| DibError::InvalidHeader)?,
    );
    let clr_used = usize::try_from(u32::from_le_bytes(
        header[32..36].try_into().map_err(|_| DibError::InvalidHeader)?,
    ))
    .map_err(|_| DibError::InvalidHeader)?;

    if !(1..=8192).contains(&width) || !(1..=8192).contains(&height) || planes != 1 {
        return Err(DibError::InvalidHeader);
    }
    if bpp != 24 && bpp != 32 {
        return Err(DibError::UnsupportedFormat);
    }
    // 0 = BI_RGB, 3 = BI_BITFIELDS
    if header_size < 40 || (compression != 0 && compression != 3) {
        return Err(DibError::UnsupportedFormat);
    }
    if compression == 3 && bpp != 32 {
        return Err(DibError::UnsupportedFormat);
    }

    let extra_masks = match (compression, header_size) {
        (3, 40) => 12,
        (3, 41..=51) => return Err(DibError::InvalidHeader),
        _ => 0,
    };
    let pixel_offset = header_size
        .checked_add(extra_masks)
        .and_then(|v| v.checked_add(clr_used.checked_mul(4)?))
        .ok_or(DibError::InvalidHeader)?;
    let bytes_per_pixel = usize::from(bpp) / 8;
    let width_usize = usize::try_from(width).map_err(|_| DibError::InvalidHeader)?;
    let height_usize = usize::try_from(height).map_err(|_| DibError::InvalidHeader)?;
    let row_bytes = width_usize
        .checked_mul(bytes_per_pixel)
        .ok_or(DibError::TooLarge)?;
    let row_stride = row_bytes
        .checked_add(3)
        .map(|v| v & !3)
        .ok_or(DibError::TooLarge)?;
    let scanline = width_usize
        .checked_mul(4)
        .and_then(|v| v.checked_add(1))
        .ok_or(DibError::TooLarge)?;
    let total_raw = scanline
        .checked_mul(height_usize)
        .ok_or(DibError::TooLarge)?;
    if total_raw > MAX_SCANLINE_BYTES {
        return Err(DibError::TooLarge);
    }

    let masks = if compression == 3 {
        let m = dib.get(40..52).ok_or(DibError::Truncated)?;
        let r_mask = ChannelMask::from_mask(u32::from_le_bytes(
            m[0..4].try_into().map_err(|_| DibError::InvalidHeader)?,
        ))
        .ok_or(DibError::InvalidHeader)?;
        let g_mask = ChannelMask::from_mask(u32::from_le_bytes(
            m[4..8].try_into().map_err(|_| DibError::InvalidHeader)?,
        ))
        .ok_or(DibError::InvalidHeader)?;
        let b_mask = ChannelMask::from_mask(u32::from_le_bytes(
            m[8..12].try_into().map_err(|_| DibError::InvalidHeader)?,
        ))
        .ok_or(DibError::InvalidHeader)?;
        let a_mask = if header_size >= 56 {
            let am_bytes = dib.get(52..56).ok_or(DibError::Truncated)?;
            let raw_a = u32::from_le_bytes(
                am_bytes.try_into().map_err(|_| DibError::InvalidHeader)?,
            );
            if raw_a == 0 {
                None
            } else {
                Some(ChannelMask::from_mask(raw_a).ok_or(DibError::InvalidHeader)?)
            }
        } else {
            None
        };
        let rgb_overlap = (r_mask.mask & g_mask.mask) != 0
            || (r_mask.mask & b_mask.mask) != 0
            || (g_mask.mask & b_mask.mask) != 0;
        let alpha_overlap =
            a_mask.is_some_and(|a| (a.mask & (r_mask.mask | g_mask.mask | b_mask.mask)) != 0);
        if rgb_overlap || alpha_overlap {
            return Err(DibError::InvalidHeader);
        }
        Some((r_mask, g_mask, b_mask, a_mask))
    } else if bpp == 32 {
        Some((
            ChannelMask::from_mask(0x00FF_0000).ok_or(DibError::InvalidHeader)?,
            ChannelMask::from_mask(0x0000_FF00).ok_or(DibError::InvalidHeader)?,
            ChannelMask::from_mask(0x0000_00FF).ok_or(DibError::InvalidHeader)?,
            Some(ChannelMask::from_mask(0xFF00_0000).ok_or(DibError::InvalidHeader)?),
        ))
    } else {
        None
    };

    let pixel_end = row_stride
        .checked_mul(height_usize)
        .and_then(|v| pixel_offset.checked_add(v))
        .ok_or(DibError::TooLarge)?;
    let mut rows = dib
        .get(pixel_offset..pixel_end)
        .ok_or(DibError::Truncated)?
        .chunks_exact(row_stride);

    let mut raw = Vec::new();
    raw.try_reserve_exact(total_raw)
        .map_err(|_| DibError::TooLarge)?;
    let mut has_nonzero_alpha = false;
    let has_alpha_channel = masks.is_some_and(|(_, _, _, a)| a.is_some());

    for _ in 0..height {
        let row = if signed_height < 0 {
            rows.next()
        } else {
            rows.next_back()
        }
        .ok_or(DibError::Truncated)?;
        raw.extend_from_slice(&[0]); // PNG filter type: None
        let pixels = row.get(..row_bytes).ok_or(DibError::Truncated)?;
        if let Some((r_mask, g_mask, b_mask, a_mask)) = masks {
            for pixel in pixels.as_chunks::<4>().0 {
                let word = u32::from_le_bytes(*pixel);
                let red = r_mask.extract(word);
                let green = g_mask.extract(word);
                let blue = b_mask.extract(word);
                let alpha = match a_mask {
                    Some(mask) => {
                        let a = mask.extract(word);
                        if a != 0 {
                            has_nonzero_alpha = true;
                        }
                        a
                    }
                    None => 255,
                };
                raw.extend_from_slice(&[red, green, blue, alpha]);
            }
        } else {
            for pixel in pixels.as_chunks::<3>().0 {
                raw.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 255]);
            }
        }
    }

    // If a 32-bit DIB has an alpha channel mask but every single pixel is 0,
    // treat alpha as unused (opaque) instead of making the whole image invisible.
    if has_alpha_channel && !has_nonzero_alpha {
        for row_idx in 0..height_usize {
            let row_start = row_idx * scanline + 1;
            for x in 0..width_usize {
                raw[row_start + x * 4 + 3] = 255;
            }
        }
    }

    let zlib = miniz_oxide::deflate::compress_to_vec_zlib(&raw, 6);
    drop(raw);

    let total_png = 8usize
        .checked_add(25)
        .and_then(|v| v.checked_add(12))
        .and_then(|v| v.checked_add(zlib.len()))
        .and_then(|v| v.checked_add(12))
        .ok_or(DibError::TooLarge)?;
    if total_png > MAX_CLIPBOARD_IMAGE_BYTES {
        return Err(DibError::TooLarge);
    }

    let mut out = Vec::new();
    out.try_reserve_exact(total_png)
        .map_err(|_| DibError::TooLarge)?;
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");

    let ihdr = start_chunk(&mut out, 13, b"IHDR");
    out.extend_from_slice(&width.to_be_bytes());
    out.extend_from_slice(&height.to_be_bytes());
    out.extend_from_slice(&[8, 6, 0, 0, 0]);
    finish_chunk(&mut out, ihdr);

    let idat_len = u32::try_from(zlib.len()).map_err(|_| DibError::TooLarge)?;
    let idat = start_chunk(&mut out, idat_len, b"IDAT");
    out.extend_from_slice(&zlib);
    finish_chunk(&mut out, idat);

    let iend = start_chunk(&mut out, 0, b"IEND");
    finish_chunk(&mut out, iend);
    Ok(out)
}

#[cfg(any(target_os = "windows", test))]
fn start_chunk(out: &mut Vec<u8>, len: u32, tag: &[u8; 4]) -> usize {
    out.extend_from_slice(&len.to_be_bytes());
    let start = out.len();
    out.extend_from_slice(tag);
    start
}

#[cfg(any(target_os = "windows", test))]
fn finish_chunk(out: &mut Vec<u8>, start: usize) {
    let crc = crc32(&out[start..]);
    out.extend_from_slice(&crc.to_be_bytes());
}

#[cfg(any(target_os = "windows", test))]
fn crc32(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &byte in data {
        crc ^= byte as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

pub fn read_clipboard_media() -> ClipboardMedia {
    #[cfg(target_os = "windows")]
    {
        win32::read_clipboard_media_win()
    }
    #[cfg(target_os = "linux")]
    {
        linux::read_clipboard_media_linux()
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        ClipboardMedia::none()
    }
}

#[cfg(target_os = "windows")]
mod win32 {
    use std::ffi::c_void;
    use std::ptr;

    use base64::Engine;

    use super::{
        choose_clipboard_kind, dib_to_png, open_clipboard_retries, ClipFormat, ClipKind,
        ClipboardMedia, MAX_CLIPBOARD_IMAGE_BYTES, OPEN_CLIPBOARD_MAX_ATTEMPTS,
    };

    const CF_DIB: u32 = 8;
    const CF_UNICODETEXT: u32 = 13;
    const CF_HDROP: u32 = 15;
    const MAX_RAW_DIB_BYTES: usize = 40 * 1024 * 1024;

    #[link(name = "user32")]
    extern "system" {
        fn OpenClipboard(hwnd_new_owner: *mut c_void) -> i32;
        fn CloseClipboard() -> i32;
        fn IsClipboardFormatAvailable(format: u32) -> i32;
        fn GetClipboardData(format: u32) -> *mut c_void;
        fn RegisterClipboardFormatW(lpsz_format: *const u16) -> u32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GlobalLock(hmem: *mut c_void) -> *const u8;
        fn GlobalUnlock(hmem: *mut c_void) -> i32;
        fn GlobalSize(hmem: *mut c_void) -> usize;
    }

    #[link(name = "shell32")]
    extern "system" {
        fn DragQueryFileW(hdrop: *mut c_void, i_file: u32, lpsz_file: *mut u16, cch: u32) -> u32;
    }

    struct ClipboardGuard;
    impl Drop for ClipboardGuard {
        fn drop(&mut self) {
            unsafe {
                CloseClipboard();
            }
        }
    }

    struct GlobalGuard(*mut c_void);
    impl Drop for GlobalGuard {
        fn drop(&mut self) {
            unsafe { GlobalUnlock(self.0) };
        }
    }

    pub fn read_clipboard_media_win() -> ClipboardMedia {
        let (bytes, is_dib) = unsafe {
            if !open_clipboard_retries(
                OPEN_CLIPBOARD_MAX_ATTEMPTS,
                || OpenClipboard(ptr::null_mut()) != 0,
                std::thread::sleep,
            ) {
                return ClipboardMedia::none();
            }
            let _guard = ClipboardGuard;

            let png_name: Vec<u16> = "PNG\0".encode_utf16().collect();
            let cf_png = RegisterClipboardFormatW(png_name.as_ptr());

            let mut formats = Vec::with_capacity(4);
            if IsClipboardFormatAvailable(CF_HDROP) != 0 {
                formats.push(ClipFormat::Files);
            }
            if cf_png != 0 && IsClipboardFormatAvailable(cf_png) != 0 {
                formats.push(ClipFormat::Png);
            }
            if IsClipboardFormatAvailable(CF_DIB) != 0 {
                formats.push(ClipFormat::Dib);
            }
            if IsClipboardFormatAvailable(CF_UNICODETEXT) != 0 {
                formats.push(ClipFormat::Text);
            }

            loop {
                match choose_clipboard_kind(&formats) {
                    ClipKind::Files => {
                        let handle = GetClipboardData(CF_HDROP);
                        if !handle.is_null() {
                            let count = DragQueryFileW(handle, 0xFFFF_FFFF, ptr::null_mut(), 0);
                            let mut paths = Vec::new();
                            for i in 0..count.min(12) {
                                let len = DragQueryFileW(handle, i, ptr::null_mut(), 0);
                                if !(1..32_768).contains(&len) {
                                    continue;
                                }
                                let capacity = len + 1;
                                let mut buf = vec![0u16; capacity as usize];
                                let written =
                                    DragQueryFileW(handle, i, buf.as_mut_ptr(), capacity);
                                if let Some(path) = buf.get(..written as usize) {
                                    let s = String::from_utf16_lossy(path);
                                    if !s.is_empty() {
                                        paths.push(s);
                                    }
                                }
                            }
                            if !paths.is_empty() {
                                return ClipboardMedia {
                                    kind: "files".to_string(),
                                    mime_type: None,
                                    base64_data: None,
                                    paths,
                                };
                            }
                        }
                        formats.retain(|f| *f != ClipFormat::Files);
                    }
                    ClipKind::Image => {
                        let png = read_global_bytes(cf_png, MAX_CLIPBOARD_IMAGE_BYTES)
                            .filter(|b| b.len() > 8 && b.starts_with(b"\x89PNG\r\n\x1a\n"));
                        if let Some(png) = png {
                            break (png, false);
                        }
                        return ClipboardMedia::none();
                    }
                    ClipKind::Dib => {
                        if let Some(dib) = read_global_bytes(CF_DIB, MAX_RAW_DIB_BYTES) {
                            break (dib, true);
                        }
                        return ClipboardMedia::none();
                    }
                    ClipKind::None => return ClipboardMedia::none(),
                }
            }
        };

        let png = if is_dib {
            let Ok(png) = dib_to_png(&bytes) else {
                return ClipboardMedia::none();
            };
            drop(bytes);
            png
        } else {
            bytes
        };
        if png.len() > MAX_CLIPBOARD_IMAGE_BYTES {
            return ClipboardMedia::none();
        }
        ClipboardMedia {
            kind: "image".to_string(),
            mime_type: Some("image/png".to_string()),
            base64_data: Some(base64::engine::general_purpose::STANDARD.encode(png)),
            paths: Vec::new(),
        }
    }

    unsafe fn read_global_bytes(format: u32, max_bytes: usize) -> Option<Vec<u8>> {
        let handle = GetClipboardData(format);
        if handle.is_null() {
            return None;
        }
        let size = GlobalSize(handle);
        if size == 0 || size > max_bytes {
            return None;
        }
        let mut out = Vec::new();
        out.try_reserve_exact(size).ok()?;
        let ptr = GlobalLock(handle);
        if ptr.is_null() {
            return None;
        }
        let _guard = GlobalGuard(handle);
        out.extend_from_slice(std::slice::from_raw_parts(ptr, size));
        Some(out)
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn dib_header(width: i32, height: i32, bpp: u16) -> Vec<u8> {
            let mut dib = vec![0; 40];
            dib[0..4].copy_from_slice(&40u32.to_le_bytes());
            dib[4..8].copy_from_slice(&width.to_le_bytes());
            dib[8..12].copy_from_slice(&height.to_le_bytes());
            dib[12..14].copy_from_slice(&1u16.to_le_bytes());
            dib[14..16].copy_from_slice(&bpp.to_le_bytes());
            dib
        }

        #[test]
        fn rejects_truncated_and_oversized_dibs() {
            assert!(dib_to_png(&[0; 39]).is_err());
            assert!(dib_to_png(&dib_header(i32::MAX, 1, 32)).is_err());
            assert!(dib_to_png(&dib_header(1, i32::MIN, 32)).is_err());
            assert!(dib_to_png(&dib_header(2, 1, 24)).is_err());

            let mut invalid_header = dib_header(1, 1, 32);
            invalid_header[0..4].copy_from_slice(&0u32.to_le_bytes());
            assert!(dib_to_png(&invalid_header).is_err());

            let mut over_budget = dib_header(8192, 2049, 24);
            over_budget.resize(40 + 8192 * 2049 * 3, 0);
            assert!(dib_to_png(&over_budget).is_err());
        }

        #[test]
        fn dib_png_skips_row_padding_and_orders_pixels_top_down() {
            let mut dib = dib_header(1, 2, 24);
            dib.extend_from_slice(&[1, 2, 3, 0xFF, 4, 5, 6, 0xFF]);
            let png = dib_to_png(&dib).unwrap();
            assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
            let idat_len = u32::from_be_bytes(png[33..37].try_into().unwrap()) as usize;
            assert_eq!(&png[37..41], b"IDAT");
            let idat_data = &png[41..41 + idat_len];
            let raw = miniz_oxide::inflate::decompress_to_vec_zlib(idat_data).unwrap();
            assert_eq!(raw, vec![0, 6, 5, 4, 0xFF, 0, 3, 2, 1, 0xFF]);
        }
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use std::io::Read;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::sync::mpsc;
    use std::time::{Duration, Instant};

    use base64::Engine;
    use url::Url;

    use super::{
        choose_clipboard_kind, ClipFormat, ClipKind, ClipboardMedia, MAX_CLIPBOARD_IMAGE_BYTES,
    };

    const MAX_TARGETS_BYTES: usize = 64 * 1024;
    const MAX_FILES_LIST_BYTES: usize = 256 * 1024;
    const MAX_CLIPBOARD_FILES: usize = 12;
    const CMD_TIMEOUT: Duration = Duration::from_millis(500);

    #[derive(Clone, Copy)]
    enum LinuxClipboardTool {
        WlPaste,
        XClip,
    }

    impl LinuxClipboardTool {
        fn program(self) -> &'static str {
            match self {
                Self::WlPaste => "wl-paste",
                Self::XClip => "xclip",
            }
        }

        fn list_args(self) -> &'static [&'static str] {
            match self {
                Self::WlPaste => &["--list-types"],
                Self::XClip => &["-selection", "clipboard", "-t", "TARGETS", "-o"],
            }
        }

        fn read_args(self, target: &str) -> Vec<&str> {
            match self {
                Self::WlPaste => vec!["--no-newline", "--type", target],
                Self::XClip => vec!["-selection", "clipboard", "-t", target, "-o"],
            }
        }
    }

    pub fn read_clipboard_media_linux() -> ClipboardMedia {
        let has_wayland = std::env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty());
        let has_x11 = std::env::var_os("DISPLAY").is_some_and(|v| !v.is_empty());

        if has_wayland {
            if let Some(media) = read_with_backend(LinuxClipboardTool::WlPaste) {
                return media;
            }
        }
        if has_x11 {
            if let Some(media) = read_with_backend(LinuxClipboardTool::XClip) {
                return media;
            }
        }
        ClipboardMedia::none()
    }

    fn parse_target_lines(raw_targets: &[u8]) -> Vec<&str> {
        raw_targets
            .split(|&b| b == b'\n')
            .filter_map(|line| std::str::from_utf8(line).ok())
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .collect()
    }

    /// Returns `Some(media)` when the backend responded with a valid target list
    /// (even if no image/file targets matched, so we avoid stalling on XWayland xclip),
    /// or `None` when the backend was unavailable/errored/timed out.
    fn read_with_backend(tool: LinuxClipboardTool) -> Option<ClipboardMedia> {
        let program = tool.program();
        let raw_targets =
            run_cmd_bounded(program, tool.list_args(), CMD_TIMEOUT, MAX_TARGETS_BYTES)?;
        let targets = parse_target_lines(&raw_targets);

        let file_targets = matching_file_list_targets(&targets);
        let image_targets = matching_image_mimes(&targets);
        let mut formats = Vec::with_capacity(3);
        if !file_targets.is_empty() {
            formats.push(ClipFormat::Files);
        }
        if !image_targets.is_empty() {
            formats.push(ClipFormat::Image);
        }
        if has_text_target(&targets) {
            formats.push(ClipFormat::Text);
        }

        loop {
            match choose_clipboard_kind(&formats) {
                ClipKind::Files => {
                    for file_target in &file_targets {
                        let args = tool.read_args(file_target);
                        if let Some(bytes) =
                            run_cmd_bounded(program, &args, CMD_TIMEOUT, MAX_FILES_LIST_BYTES)
                        {
                            let text = String::from_utf8_lossy(&bytes);
                            let paths = parse_clipboard_file_uris(&text);
                            if !paths.is_empty() {
                                return Some(ClipboardMedia {
                                    kind: "files".to_string(),
                                    mime_type: None,
                                    base64_data: None,
                                    paths,
                                });
                            }
                        }
                    }
                    formats.retain(|f| *f != ClipFormat::Files);
                }
                ClipKind::Image => {
                    for (target_token, canonical_mime) in &image_targets {
                        let args = tool.read_args(target_token);
                        if let Some(bytes) =
                            run_cmd_bounded(program, &args, CMD_TIMEOUT, MAX_CLIPBOARD_IMAGE_BYTES)
                        {
                            if matches_image_magic(canonical_mime, &bytes) {
                                return Some(ClipboardMedia {
                                    kind: "image".to_string(),
                                    mime_type: Some((*canonical_mime).to_string()),
                                    base64_data: Some(
                                        base64::engine::general_purpose::STANDARD.encode(bytes),
                                    ),
                                    paths: Vec::new(),
                                });
                            }
                        }
                    }
                    return Some(ClipboardMedia::none());
                }
                ClipKind::Dib | ClipKind::None => return Some(ClipboardMedia::none()),
            }
        }
    }

    fn has_text_target(targets: &[&str]) -> bool {
        targets.iter().any(|target| {
            let mime = base_mime(target);
            mime.eq_ignore_ascii_case("text/plain")
                || mime.eq_ignore_ascii_case("UTF8_STRING")
                || mime.eq_ignore_ascii_case("STRING")
                || mime.eq_ignore_ascii_case("TEXT")
        })
    }

    fn kill_process_group_and_child(child: &mut std::process::Child) {
        let pid = child.id();
        if pid > 0 {
            if let Ok(pgid) = i32::try_from(pid) {
                unsafe {
                    libc::kill(-pgid, libc::SIGKILL);
                }
            }
        }
        let _ = child.kill();
        let _ = child.wait();
    }

    fn run_cmd_bounded(
        program: &str,
        args: &[&str],
        timeout: Duration,
        max_bytes: usize,
    ) -> Option<Vec<u8>> {
        let mut child = Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .ok()?;

        let mut stdout = child.stdout.take()?;
        let limit = (max_bytes as u64).saturating_add(1);
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let read_ok = stdout.by_ref().take(limit).read_to_end(&mut buf).is_ok();
            let _ = tx.send((read_ok, buf));
        });

        let deadline = Instant::now() + timeout;
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Some(status),
                Ok(None) => {
                    if Instant::now() >= deadline {
                        kill_process_group_and_child(&mut child);
                        break None;
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => {
                    kill_process_group_and_child(&mut child);
                    break None;
                }
            }
        };

        let status = status?;
        if !status.success() {
            return None;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        let (read_ok, buf) = rx.recv_timeout(remaining).ok()?;
        if !read_ok || buf.is_empty() || buf.len() > max_bytes {
            return None;
        }
        Some(buf)
    }

    fn base_mime(target: &str) -> &str {
        target.split(';').next().unwrap_or("").trim()
    }

    fn matching_file_list_targets<'a>(targets: &[&'a str]) -> Vec<&'a str> {
        let mut out = Vec::new();
        for preferred in ["x-special/gnome-copied-files", "text/uri-list"] {
            for &target in targets {
                if base_mime(target).eq_ignore_ascii_case(preferred) && !out.contains(&target) {
                    out.push(target);
                }
            }
        }
        out
    }

    fn matching_image_mimes<'a>(targets: &[&'a str]) -> Vec<(&'a str, &'static str)> {
        let mut out = Vec::new();
        for canonical in ["image/png", "image/jpeg", "image/webp", "image/gif"] {
            for &target in targets {
                if base_mime(target).eq_ignore_ascii_case(canonical)
                    && !out.iter().any(|(existing, _)| *existing == target)
                {
                    out.push((target, canonical));
                }
            }
        }
        out
    }

    fn matches_image_magic(canonical_mime: &str, bytes: &[u8]) -> bool {
        match canonical_mime {
            "image/png" => bytes.len() > 8 && bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
            "image/jpeg" => bytes.len() > 3 && bytes.starts_with(b"\xFF\xD8\xFF"),
            "image/webp" => {
                bytes.len() > 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP"
            }
            "image/gif" => {
                bytes.len() > 6 && (bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a"))
            }
            _ => false,
        }
    }

    fn parse_clipboard_file_uris(raw: &str) -> Vec<String> {
        let mut out = Vec::new();
        let mut first_non_empty = true;
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if first_non_empty {
                first_non_empty = false;
                if trimmed == "copy" || trimmed == "cut" {
                    continue;
                }
            }
            let Ok(url) = Url::parse(trimmed) else {
                continue;
            };
            if url.scheme() != "file" {
                continue;
            }
            if let Some(host) = url.host_str() {
                if !host.is_empty() && !host.eq_ignore_ascii_case("localhost") {
                    continue;
                }
            }
            let Ok(path_buf) = url.to_file_path() else {
                continue;
            };
            let Ok(path) = path_buf.into_os_string().into_string() else {
                continue;
            };
            if !path.is_empty() {
                out.push(path);
                if out.len() >= MAX_CLIPBOARD_FILES {
                    break;
                }
            }
        }
        out
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn parses_gnome_and_uri_list_file_uris() {
            let raw = "copy\n# comment\n\nfile:///tmp/my%20file.txt\r\nfile:///home/user/%D0%BF%D1%80%D0%B8%D0%BC%D0%B5%D1%80.png\nhttps://example.com/a.png\nfile://remote/share/a.txt\nfile://localhost/tmp/ok.md\n";
            let paths = parse_clipboard_file_uris(raw);
            assert_eq!(
                paths,
                vec![
                    "/tmp/my file.txt",
                    "/home/user/пример.png",
                    "/tmp/ok.md",
                ]
            );
        }

        #[test]
        fn skips_cut_prefix_and_caps_at_twelve_paths() {
            let mut lines = vec!["cut".to_string()];
            for i in 0..20 {
                lines.push(format!("file:///tmp/f{i}.txt"));
            }
            let paths = parse_clipboard_file_uris(&lines.join("\n"));
            assert_eq!(paths.len(), 12);
            assert_eq!(paths[0], "/tmp/f0.txt");
            assert_eq!(paths[11], "/tmp/f11.txt");
        }

        #[test]
        fn parses_target_lines_skips_invalid_utf8() {
            let raw = b"TARGETS\n\xff\xfe\n  image/png\r\n\ntext/plain;charset=utf-8\n\x80bad\n";
            assert_eq!(
                parse_target_lines(raw),
                vec!["TARGETS", "image/png", "text/plain;charset=utf-8"]
            );
        }

        #[test]
        fn ignores_non_file_urls() {
            let paths = parse_clipboard_file_uris("https://example.com\nftp://host/a\nnot a uri");
            assert!(paths.is_empty());
        }

        #[test]
        fn picks_preferred_targets_and_image_mime_with_fallbacks() {
            let targets = ["text/plain", "text/uri-list", "x-special/gnome-copied-files"];
            assert_eq!(
                matching_file_list_targets(&targets),
                vec!["x-special/gnome-copied-files", "text/uri-list"]
            );
            assert!(matching_file_list_targets(&["text/plain"]).is_empty());

            let img_targets = ["image/gif", "image/jpeg;charset=binary", "text/html"];
            assert_eq!(
                matching_image_mimes(&img_targets),
                vec![
                    ("image/jpeg;charset=binary", "image/jpeg"),
                    ("image/gif", "image/gif"),
                ]
            );
            let png_targets = ["image/webp", "image/png"];
            assert_eq!(
                matching_image_mimes(&png_targets),
                vec![("image/png", "image/png"), ("image/webp", "image/webp")]
            );
            assert!(matching_image_mimes(&["text/plain"]).is_empty());
        }

        #[test]
        fn validates_image_magic_bytes() {
            assert!(matches_image_magic("image/png", b"\x89PNG\r\n\x1a\nxxxx"));
            assert!(!matches_image_magic("image/png", b"not a png"));
            assert!(matches_image_magic("image/jpeg", b"\xFF\xD8\xFF\xE0"));
            assert!(!matches_image_magic("image/jpeg", b"\xFF\xD8"));
            assert!(matches_image_magic("image/webp", b"RIFF1234WEBPx"));
            assert!(!matches_image_magic("image/webp", b"RIFF1234WEBP"));
            assert!(!matches_image_magic("image/webp", b"RIFF1234WAVEx"));
            assert!(matches_image_magic("image/gif", b"GIF89a\x01\x00"));
            assert!(!matches_image_magic("image/gif", b"GIF88a\x01\x00"));
        }

        #[test]
        fn bounded_command_handles_success_timeout_size_cap_and_inherited_stdout() {
            let ok = run_cmd_bounded("printf", &["hello"], Duration::from_secs(2), 16);
            assert_eq!(ok.as_deref(), Some(b"hello".as_slice()));

            let over = run_cmd_bounded("printf", &["123456789"], Duration::from_secs(2), 4);
            assert!(over.is_none());

            let timed_out = run_cmd_bounded("sleep", &["2"], Duration::from_millis(80), 64);
            assert!(timed_out.is_none());

            let started = Instant::now();
            let grandchild = run_cmd_bounded(
                "sh",
                &["-c", "sleep 5 & echo hi"],
                Duration::from_millis(120),
                64,
            );
            assert!(grandchild.is_none());
            assert!(started.elapsed() < Duration::from_secs(2));

            let missing = run_cmd_bounded(
                "__repultion_nonexistent_cmd__",
                &[],
                Duration::from_millis(200),
                64,
            );
            assert!(missing.is_none());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dib_header(width: i32, height: i32, bpp: u16, header_size: u32, compression: u32) -> Vec<u8> {
        let mut dib = vec![0; header_size as usize];
        dib[0..4].copy_from_slice(&header_size.to_le_bytes());
        dib[4..8].copy_from_slice(&width.to_le_bytes());
        dib[8..12].copy_from_slice(&height.to_le_bytes());
        dib[12..14].copy_from_slice(&1u16.to_le_bytes());
        dib[14..16].copy_from_slice(&bpp.to_le_bytes());
        dib[16..20].copy_from_slice(&compression.to_le_bytes());
        dib
    }

    fn extract_idat_payload(png: &[u8]) -> Vec<u8> {
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
        let mut offset = 8;
        let mut idat = Vec::new();
        while offset + 8 <= png.len() {
            let len = u32::from_be_bytes(png[offset..offset + 4].try_into().unwrap()) as usize;
            let tag = &png[offset + 4..offset + 8];
            let data = &png[offset + 8..offset + 8 + len];
            if tag == b"IDAT" {
                idat.extend_from_slice(data);
            }
            if tag == b"IEND" {
                break;
            }
            offset += 12 + len;
        }
        idat
    }

    #[test]
    fn dib_to_png_is_compressed_and_capped() {
        let width = 1920;
        let height = 1080;
        let mut dib = dib_header(width, -height, 32, 40, 0);
        dib.reserve(dib.len() + (width as usize) * (height as usize) * 4);
        for _ in 0..(width as usize * height as usize) {
            dib.extend_from_slice(&[0x40, 0x80, 0xC0, 0xFF]);
        }
        let png = dib_to_png(&dib).expect("1080p solid DIB should encode");
        assert!(
            png.len() < 1024 * 1024,
            "expected compressed PNG < 1 MiB, got {} bytes",
            png.len()
        );

        let dib_8k = dib_header(7680, -4320, 32, 40, 0);
        assert_eq!(dib_to_png(&dib_8k), Err(DibError::TooLarge));
    }

    #[test]
    fn text_with_synthesized_dib_prefers_text() {
        assert_eq!(
            choose_clipboard_kind(&[ClipFormat::Text, ClipFormat::Dib]),
            ClipKind::None
        );
        assert_eq!(
            choose_clipboard_kind(&[ClipFormat::Text, ClipFormat::Dib, ClipFormat::Png]),
            ClipKind::Image
        );
        assert_eq!(
            choose_clipboard_kind(&[ClipFormat::Text, ClipFormat::Dib, ClipFormat::Files]),
            ClipKind::Files
        );
        assert_eq!(choose_clipboard_kind(&[ClipFormat::Dib]), ClipKind::Dib);
        assert_eq!(choose_clipboard_kind(&[ClipFormat::Text]), ClipKind::None);
    }

    #[test]
    fn bitfields_masks_and_real_alpha_are_respected() {
        // 32-bit BI_BITFIELDS (header size 56 with R/G/B/A masks) where pixel 0 has
        // real alpha 0 (transparent) and pixel 1 has non-zero alpha 128.
        // Swap R and B masks relative to BGRA to ensure masks are actually applied.
        let mut dib = dib_header(2, -1, 32, 56, 3);
        // R = low byte (0x000000FF), G = 0x0000FF00, B = 0x00FF0000, A = 0xFF000000.
        dib[40..44].copy_from_slice(&0x0000_00FFu32.to_le_bytes());
        dib[44..48].copy_from_slice(&0x0000_FF00u32.to_le_bytes());
        dib[48..52].copy_from_slice(&0x00FF_0000u32.to_le_bytes());
        dib[52..56].copy_from_slice(&0xFF00_0000u32.to_le_bytes());
        dib.extend_from_slice(&[10, 20, 30, 0, 40, 50, 60, 128]);

        let png = dib_to_png(&dib).expect("valid BI_BITFIELDS DIB should encode");
        let idat = extract_idat_payload(&png);
        let raw = miniz_oxide::inflate::decompress_to_vec_zlib(&idat).unwrap();
        assert_eq!(raw, vec![0, 10, 20, 30, 0, 40, 50, 60, 128]);

        // All-zero alpha channel in 32-bit BI_RGB means alpha was not populated -> force 255.
        let mut all_zero_alpha = dib_header(2, -1, 32, 40, 0);
        all_zero_alpha.extend_from_slice(&[1, 2, 3, 0, 4, 5, 6, 0]);
        let png_opaque = dib_to_png(&all_zero_alpha).expect("all-zero alpha DIB should encode");
        let raw_opaque =
            miniz_oxide::inflate::decompress_to_vec_zlib(&extract_idat_payload(&png_opaque))
                .unwrap();
        assert_eq!(raw_opaque, vec![0, 3, 2, 1, 255, 6, 5, 4, 255]);

        // Zero R mask in BI_BITFIELDS is invalid and must not panic or divide by zero.
        let mut zero_mask = dib_header(1, -1, 32, 40, 3);
        zero_mask.extend_from_slice(&0u32.to_le_bytes());
        zero_mask.extend_from_slice(&0x0000_FF00u32.to_le_bytes());
        zero_mask.extend_from_slice(&0x0000_00FFu32.to_le_bytes());
        zero_mask.extend_from_slice(&[0, 0, 0, 0]);
        assert!(dib_to_png(&zero_mask).is_err());

        // 10-10-10-2 BI_BITFIELDS mask scales channels to 0..255 cleanly.
        let mut ten_bit = dib_header(1, -1, 32, 56, 3);
        ten_bit[40..44].copy_from_slice(&0x3FF0_0000u32.to_le_bytes());
        ten_bit[44..48].copy_from_slice(&0x000F_FC00u32.to_le_bytes());
        ten_bit[48..52].copy_from_slice(&0x0000_03FFu32.to_le_bytes());
        ten_bit[52..56].copy_from_slice(&0xC000_0000u32.to_le_bytes());
        let word: u32 = (1023 << 20) | (512 << 10) | (2 << 30);
        ten_bit.extend_from_slice(&word.to_le_bytes());
        let png_10bit = dib_to_png(&ten_bit).expect("10-10-10-2 DIB should encode");
        let raw_10bit =
            miniz_oxide::inflate::decompress_to_vec_zlib(&extract_idat_payload(&png_10bit))
                .unwrap();
        assert_eq!(raw_10bit, vec![0, 255, 128, 0, 170]);

        // Overlapping RGB masks are invalid.
        let mut overlap_rgb = dib_header(1, -1, 32, 40, 3);
        overlap_rgb.extend_from_slice(&0x00FF_0000u32.to_le_bytes());
        overlap_rgb.extend_from_slice(&0x000F_F000u32.to_le_bytes());
        overlap_rgb.extend_from_slice(&0x0000_00FFu32.to_le_bytes());
        overlap_rgb.extend_from_slice(&[0, 0, 0, 0]);
        assert_eq!(dib_to_png(&overlap_rgb), Err(DibError::InvalidHeader));

        // Overlapping alpha and color masks are invalid.
        let mut overlap_alpha = dib_header(1, -1, 32, 56, 3);
        overlap_alpha[40..44].copy_from_slice(&0x00FF_0000u32.to_le_bytes());
        overlap_alpha[44..48].copy_from_slice(&0x0000_FF00u32.to_le_bytes());
        overlap_alpha[48..52].copy_from_slice(&0x0000_00FFu32.to_le_bytes());
        overlap_alpha[52..56].copy_from_slice(&0xFF80_0000u32.to_le_bytes());
        overlap_alpha.extend_from_slice(&[0, 0, 0, 0]);
        assert_eq!(dib_to_png(&overlap_alpha), Err(DibError::InvalidHeader));
    }

    #[test]
    fn open_clipboard_retries_succeeds_and_gives_up() {
        let mut calls = 0;
        let mut sleeps = Vec::new();
        let ok = open_clipboard_retries(
            OPEN_CLIPBOARD_MAX_ATTEMPTS,
            || {
                calls += 1;
                calls == 3
            },
            |d| sleeps.push(d),
        );
        assert!(ok);
        assert_eq!(calls, 3);
        assert_eq!(
            sleeps,
            vec![
                std::time::Duration::from_millis(10),
                std::time::Duration::from_millis(10),
            ]
        );

        let mut fail_calls = 0;
        let mut fail_sleeps = Vec::new();
        let failed = open_clipboard_retries(
            OPEN_CLIPBOARD_MAX_ATTEMPTS,
            || {
                fail_calls += 1;
                false
            },
            |d| fail_sleeps.push(d),
        );
        assert!(!failed);
        assert_eq!(fail_calls, OPEN_CLIPBOARD_MAX_ATTEMPTS);
        assert_eq!(fail_sleeps.len(), OPEN_CLIPBOARD_MAX_ATTEMPTS - 1);
    }
}

