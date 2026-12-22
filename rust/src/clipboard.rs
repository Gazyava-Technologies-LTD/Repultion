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

    use super::ClipboardMedia;

    const CF_DIB: u32 = 8;
    const CF_HDROP: u32 = 15;
    const MAX_CLIPBOARD_BYTES: usize = 40 * 1024 * 1024;
    const MAX_SCANLINE_BYTES: usize = 64 * 1024 * 1024;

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
            if OpenClipboard(ptr::null_mut()) == 0 {
                return ClipboardMedia::none();
            }
            let _guard = ClipboardGuard;

            // 1. Explorer-copied files (CF_HDROP)
            if IsClipboardFormatAvailable(CF_HDROP) != 0 {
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
                        let written = DragQueryFileW(handle, i, buf.as_mut_ptr(), capacity);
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
            }

            // 2. Direct PNG clipboard format (browsers, screenshot tools, Electron apps)
            let png_name: Vec<u16> = "PNG\0".encode_utf16().collect();
            let cf_png = RegisterClipboardFormatW(png_name.as_ptr());
            let png = (cf_png != 0 && IsClipboardFormatAvailable(cf_png) != 0)
                .then(|| read_global_bytes(cf_png))
                .flatten()
                .filter(|bytes| bytes.len() > 8 && bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
            if let Some(png) = png {
                (png, false)
            } else if let Some(dib) = (IsClipboardFormatAvailable(CF_DIB) != 0)
                .then(|| read_global_bytes(CF_DIB))
                .flatten()
            {
                (dib, true)
            } else {
                return ClipboardMedia::none();
            }
        };

        let png = if is_dib {
            let Some(png) = dib_to_png(&bytes) else {
                return ClipboardMedia::none();
            };
            drop(bytes);
            png
        } else {
            bytes
        };
        ClipboardMedia {
            kind: "image".to_string(),
            mime_type: Some("image/png".to_string()),
            base64_data: Some(base64::engine::general_purpose::STANDARD.encode(png)),
            paths: Vec::new(),
        }
    }

    unsafe fn read_global_bytes(format: u32) -> Option<Vec<u8>> {
        let handle = GetClipboardData(format);
        if handle.is_null() {
            return None;
        }
        let size = GlobalSize(handle);
        if size == 0 || size > MAX_CLIPBOARD_BYTES {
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

    /// Converts a Windows CF_DIB (24-bit or 32-bit BI_RGB / BI_BITFIELDS) to a valid PNG.
    fn dib_to_png(dib: &[u8]) -> Option<Vec<u8>> {
        let header = dib.get(..40)?;
        let header_size =
            usize::try_from(u32::from_le_bytes(header[0..4].try_into().ok()?)).ok()?;
        let width = u32::try_from(i32::from_le_bytes(header[4..8].try_into().ok()?)).ok()?;
        let signed_height = i32::from_le_bytes(header[8..12].try_into().ok()?);
        let height = signed_height.unsigned_abs();
        let planes = u16::from_le_bytes(header[12..14].try_into().ok()?);
        let bpp = u16::from_le_bytes(header[14..16].try_into().ok()?);
        let compression = u32::from_le_bytes(header[16..20].try_into().ok()?);
        let clr_used = usize::try_from(u32::from_le_bytes(header[32..36].try_into().ok()?)).ok()?;

        if !(1..=8192).contains(&width) || !(1..=8192).contains(&height) || planes != 1 {
            return None;
        }
        if bpp != 24 && bpp != 32 {
            return None;
        }
        // 0 = BI_RGB, 3 = BI_BITFIELDS
        if header_size < 40 || (compression != 0 && compression != 3) {
            return None;
        }

        let extra_masks = match (compression, header_size) {
            (3, 40) => 12,
            (3, 41..=51) => return None,
            _ => 0,
        };
        let pixel_offset = header_size
            .checked_add(extra_masks)?
            .checked_add(clr_used.checked_mul(4)?)?;
        let bytes_per_pixel = usize::from(bpp) / 8;
        let width_usize = usize::try_from(width).ok()?;
        let height_usize = usize::try_from(height).ok()?;
        let row_bytes = width_usize.checked_mul(bytes_per_pixel)?;
        let row_stride = row_bytes.checked_add(3)? & !3;
        let scanline = width_usize.checked_mul(4)?.checked_add(1)?;
        if scanline.checked_mul(height_usize)? > MAX_SCANLINE_BYTES {
            return None;
        }
        let pixel_end = pixel_offset.checked_add(row_stride.checked_mul(height_usize)?)?;
        let mut rows = dib.get(pixel_offset..pixel_end)?.chunks_exact(row_stride);

        // Store each scanline in its own Deflate block directly in the PNG buffer.
        let block_len = u16::try_from(scanline).ok()?;
        let zlib_len = scanline
            .checked_add(5)?
            .checked_mul(height_usize)?
            .checked_add(6)?;
        let mut out = Vec::new();
        out.try_reserve_exact(zlib_len.checked_add(57)?).ok()?;
        out.extend_from_slice(b"\x89PNG\r\n\x1a\n");

        let ihdr = start_chunk(&mut out, 13, b"IHDR");
        out.extend_from_slice(&width.to_be_bytes());
        out.extend_from_slice(&height.to_be_bytes());
        out.extend_from_slice(&[8, 6, 0, 0, 0]);
        finish_chunk(&mut out, ihdr);

        let idat = start_chunk(&mut out, u32::try_from(zlib_len).ok()?, b"IDAT");
        out.extend_from_slice(&[0x78, 0x01]);
        const MOD: u32 = 65521;
        let mut a: u32 = 1;
        let mut b: u32 = 0;
        for remaining in (0..height).rev() {
            let row = if signed_height < 0 {
                rows.next()
            } else {
                rows.next_back()
            }?;
            out.push(u8::from(remaining == 0));
            out.extend_from_slice(&block_len.to_le_bytes());
            out.extend_from_slice(&(!block_len).to_le_bytes());
            let start = out.len();
            out.push(0);
            for pixel in row.get(..row_bytes)?.chunks_exact(bytes_per_pixel) {
                let [blue, green, red, ..] = *pixel else {
                    return None;
                };
                let alpha = pixel
                    .get(3)
                    .copied()
                    .filter(|value| *value != 0)
                    .unwrap_or(255);
                out.extend_from_slice(&[red, green, blue, alpha]);
            }
            for &byte in out.get(start..)? {
                a = (a + u32::from(byte)) % MOD;
                b = (b + a) % MOD;
            }
        }
        out.extend_from_slice(&((b << 16) | a).to_be_bytes());
        finish_chunk(&mut out, idat);
        let iend = start_chunk(&mut out, 0, b"IEND");
        finish_chunk(&mut out, iend);
        Some(out)
    }

    fn start_chunk(out: &mut Vec<u8>, len: u32, tag: &[u8; 4]) -> usize {
        out.extend_from_slice(&len.to_be_bytes());
        let start = out.len();
        out.extend_from_slice(tag);
        start
    }

    fn finish_chunk(out: &mut Vec<u8>, start: usize) {
        let crc = crc32(&out[start..]);
        out.extend_from_slice(&crc.to_be_bytes());
    }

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
            assert!(dib_to_png(&[0; 39]).is_none());
            assert!(dib_to_png(&dib_header(i32::MAX, 1, 32)).is_none());
            assert!(dib_to_png(&dib_header(1, i32::MIN, 32)).is_none());
            assert!(dib_to_png(&dib_header(2, 1, 24)).is_none());

            let mut invalid_header = dib_header(1, 1, 32);
            invalid_header[0..4].copy_from_slice(&0u32.to_le_bytes());
            assert!(dib_to_png(&invalid_header).is_none());

            let mut over_budget = dib_header(8192, 2049, 24);
            over_budget.resize(40 + 8192 * 2049 * 3, 0);
            assert!(dib_to_png(&over_budget).is_none());
        }

        #[test]
        fn dib_png_skips_row_padding_and_orders_pixels_top_down() {
            let mut dib = dib_header(1, 2, 24);
            dib.extend_from_slice(&[1, 2, 3, 0xFF, 4, 5, 6, 0xFF]);
            let png = dib_to_png(&dib).unwrap();
            assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
            assert_eq!(
                &png[33..71],
                b"\x00\x00\x00\x1aIDAT\x78\x01\
                  \x00\x05\x00\xfa\xff\x00\x06\x05\x04\xff\
                  \x01\x05\x00\xfa\xff\x00\x03\x02\x01\xff\
                  \x07\x91\x02\x14\x2c\x1d\x57\x13"
            );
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

    use super::ClipboardMedia;

    // Keep aligned with kMaxAttachmentBytes (15 MiB) in lib/ui/pages/chat/attachments.dart.
    const MAX_CLIPBOARD_BYTES: usize = 15 * 1024 * 1024;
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

    /// Returns `Some(media)` when the backend responded with a valid target list
    /// (even if no image/file targets matched, so we avoid stalling on XWayland xclip),
    /// or `None` when the backend was unavailable/errored/timed out.
    fn read_with_backend(tool: LinuxClipboardTool) -> Option<ClipboardMedia> {
        let program = tool.program();
        let raw_targets =
            run_cmd_bounded(program, tool.list_args(), CMD_TIMEOUT, MAX_TARGETS_BYTES)?;
        let targets_text = std::str::from_utf8(&raw_targets).ok()?;
        let targets: Vec<&str> = targets_text
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .collect();

        // 1. Copied files from file managers (Nautilus, Dolphin, Thunar, etc.).
        for file_target in matching_file_list_targets(&targets) {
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

        // 2. Copied images / screenshots.
        for (target_token, canonical_mime) in matching_image_mimes(&targets) {
            let args = tool.read_args(target_token);
            if let Some(bytes) =
                run_cmd_bounded(program, &args, CMD_TIMEOUT, MAX_CLIPBOARD_BYTES)
            {
                if matches_image_magic(canonical_mime, &bytes) {
                    return Some(ClipboardMedia {
                        kind: "image".to_string(),
                        mime_type: Some(canonical_mime.to_string()),
                        base64_data: Some(
                            base64::engine::general_purpose::STANDARD.encode(bytes),
                        ),
                        paths: Vec::new(),
                    });
                }
            }
        }

        Some(ClipboardMedia::none())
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
