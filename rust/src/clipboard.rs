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
    #[cfg(not(target_os = "windows"))]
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
