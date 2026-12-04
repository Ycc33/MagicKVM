use std::ffi::OsString;
use std::io::Cursor;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::path::PathBuf;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::Mutex;

use windows_sys::Win32::Foundation::{GlobalFree, HGLOBAL, HWND};
use windows_sys::Win32::Graphics::Gdi::BITMAPINFOHEADER;
use windows_sys::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, GetClipboardSequenceNumber, OpenClipboard,
    RegisterClipboardFormatW, SetClipboardData,
};
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::System::Ole::{CF_DIB, CF_HDROP, CF_UNICODETEXT};
use windows_sys::Win32::UI::Shell::{DragQueryFileW, DROPFILES, HDROP};

use crate::clipboard_dedup::ClipboardDeduplicator;

pub const MAX_INLINE_IMAGE_BYTES: usize = 30 * 1024 * 1024;

pub enum ClipboardPayload {
    Files(Vec<PathBuf>),
    ImagePNG(Vec<u8>),
    Text(String),
}

pub struct ClipboardBridge {
    last_seq: Mutex<u32>,
    owner_hwnd: AtomicIsize,
    dedup: Mutex<ClipboardDeduplicator>,
}

impl ClipboardBridge {
    pub fn new() -> Self {
        let seq = unsafe { GetClipboardSequenceNumber() };
        Self {
            last_seq: Mutex::new(seq),
            owner_hwnd: AtomicIsize::new(0),
            dedup: Mutex::new(ClipboardDeduplicator::new()),
        }
    }

    /// 绑定主窗口 HWND 作为剪贴板所有者（Win32 规范要求 EmptyClipboard 前 OpenClipboard 必须传入非空窗口句柄）
    pub fn set_owner_hwnd(&self, hwnd: HWND) {
        self.owner_hwnd.store(hwnd as isize, Ordering::SeqCst);
    }

    fn owner_hwnd(&self) -> HWND {
        self.owner_hwnd.load(Ordering::SeqCst) as HWND
    }

    pub fn mark_current_handled(&self) {
        let seq = unsafe { GetClipboardSequenceNumber() };
        *self.last_seq.lock().unwrap() = seq;
    }

    pub fn read_changes_if_needed(&self) -> Option<ClipboardPayload> {
        let seq = unsafe { GetClipboardSequenceNumber() };
        {
            let last = self.last_seq.lock().unwrap();
            if seq == *last {
                return None;
            }
        }

        let payload = unsafe {
            if !open_clipboard_with_retry(self.owner_hwnd()) {
                crate::diagnostics::warn(
                    "clipboard",
                    "读取剪贴板失败：OpenClipboard 被其他程序占用，保留序列号待下次重试",
                );
                return None;
            }
            let result = read_clipboard_locked();
            let _ = CloseClipboard();
            result
        };

        *self.last_seq.lock().unwrap() = seq;

        match payload {
            Some(ClipboardPayload::Text(ref t)) => {
                if !self.dedup.lock().unwrap().mark_sent_text(t) {
                    return None;
                }
            }
            Some(ClipboardPayload::ImagePNG(ref png)) => {
                if !self.dedup.lock().unwrap().mark_sent_png(png) {
                    return None;
                }
            }
            _ => {}
        }
        payload
    }

    /// 强制读取当前剪贴板并同步序列号（供“立即同步剪贴板”按钮使用）
    pub fn read_current_forced(&self) -> Option<ClipboardPayload> {
        let seq = unsafe { GetClipboardSequenceNumber() };
        let payload = unsafe {
            if !open_clipboard_with_retry(self.owner_hwnd()) {
                crate::diagnostics::warn(
                    "clipboard",
                    "强制同步剪贴板失败：OpenClipboard 被其他程序占用",
                );
                return None;
            }
            let result = read_clipboard_locked();
            let _ = CloseClipboard();
            result
        };
        *self.last_seq.lock().unwrap() = seq;
        match payload {
            Some(ClipboardPayload::Text(ref t)) => self.dedup.lock().unwrap().force_mark_text(t),
            Some(ClipboardPayload::ImagePNG(ref png)) => self.dedup.lock().unwrap().force_mark_png(png),
            _ => {}
        }
        payload
    }

    pub fn apply_remote_text(&self, text: &str) {
        if !self.dedup.lock().unwrap().should_accept_and_mark_text(text) {
            self.mark_current_handled();
            return;
        }
        let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
        let byte_len = utf16.len() * 2;
        let opened = unsafe {
            if !open_clipboard_with_retry(self.owner_hwnd()) {
                crate::diagnostics::warn(
                    "clipboard",
                    "写入远端文本剪贴板失败：OpenClipboard 被其他程序占用",
                );
                false
            } else {
                let _ = EmptyClipboard();
                let hmem = GlobalAlloc(GMEM_MOVEABLE, byte_len);
                if !hmem.is_null() {
                    let ptr = GlobalLock(hmem) as *mut u16;
                    if !ptr.is_null() {
                        std::ptr::copy_nonoverlapping(utf16.as_ptr(), ptr, utf16.len());
                        let _ = GlobalUnlock(hmem);
                        if SetClipboardData(CF_UNICODETEXT as u32, hmem as _).is_null() {
                            let _ = GlobalFree(hmem);
                        }
                    } else {
                        let _ = GlobalFree(hmem);
                    }
                }
                let _ = CloseClipboard();
                true
            }
        };
        if opened {
            self.mark_current_handled();
        }
    }

    pub fn apply_remote_image_png(&self, png_data: &[u8]) {
        if png_data.len() > MAX_INLINE_IMAGE_BYTES {
            return;
        }
        if !self.dedup.lock().unwrap().should_accept_and_mark_png(png_data) {
            self.mark_current_handled();
            return;
        }
        let dib_bytes = png_to_dib_v3(png_data);
        let png_fmt = register_png_format();
        let opened = unsafe {
            if !open_clipboard_with_retry(self.owner_hwnd()) {
                crate::diagnostics::warn(
                    "clipboard",
                    "写入远端图片剪贴板失败：OpenClipboard 被其他程序占用",
                );
                false
            } else {
                let _ = EmptyClipboard();
                // 优先注册无损 PNG 格式作为第一顺位，避免聊天/办公软件读取无 DPI 元数据的 CF_DIB 导致放大发虚
                if png_fmt != 0 {
                    set_global_bytes(png_fmt, png_data);
                }
                if let Some(dib) = dib_bytes {
                    set_global_bytes(CF_DIB as u32, &dib);
                }
                let _ = CloseClipboard();
                true
            }
        };
        if opened {
            self.mark_current_handled();
        }
    }

    pub fn apply_remote_files(&self, paths: &[PathBuf]) {
        if paths.is_empty() {
            return;
        }
        let header_size = std::mem::size_of::<DROPFILES>();
        let mut wide_paths: Vec<u16> = Vec::new();
        for p in paths {
            wide_paths.extend(p.as_os_str().encode_wide());
            wide_paths.push(0);
        }
        wide_paths.push(0); // 双零结尾

        let total_bytes = header_size + wide_paths.len() * 2;
        let opened = unsafe {
            if !open_clipboard_with_retry(self.owner_hwnd()) {
                crate::diagnostics::warn(
                    "clipboard",
                    "写入远端文件剪贴板失败：OpenClipboard 被其他程序占用",
                );
                false
            } else {
                let _ = EmptyClipboard();
                let hmem = GlobalAlloc(GMEM_MOVEABLE, total_bytes);
                if !hmem.is_null() {
                    let ptr = GlobalLock(hmem) as *mut u8;
                    if !ptr.is_null() {
                        let df = DROPFILES {
                            pFiles: header_size as u32,
                            pt: windows_sys::Win32::Foundation::POINT { x: 0, y: 0 },
                            fNC: 0,
                            fWide: 1,
                        };
                        std::ptr::copy_nonoverlapping(&df as *const DROPFILES as *const u8, ptr, header_size);
                        std::ptr::copy_nonoverlapping(
                            wide_paths.as_ptr() as *const u8,
                            ptr.add(header_size),
                            wide_paths.len() * 2,
                        );
                        let _ = GlobalUnlock(hmem);
                        if SetClipboardData(CF_HDROP as u32, hmem as _).is_null() {
                            let _ = GlobalFree(hmem);
                        }
                    } else {
                        let _ = GlobalFree(hmem);
                    }
                }
                let _ = CloseClipboard();
                true
            }
        };
        if opened {
            self.mark_current_handled();
        }
    }
}

unsafe fn open_clipboard_with_retry(hwnd: HWND) -> bool {
    for attempt in 0..5 {
        if OpenClipboard(hwnd) != 0 {
            return true;
        }
        if attempt < 4 {
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
    }
    false
}

unsafe fn set_global_bytes(format: u32, bytes: &[u8]) {
    let hmem = GlobalAlloc(GMEM_MOVEABLE, bytes.len());
    if hmem.is_null() {
        return;
    }
    let ptr = GlobalLock(hmem) as *mut u8;
    if !ptr.is_null() {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
        let _ = GlobalUnlock(hmem);
        if SetClipboardData(format, hmem as _).is_null() {
            let _ = GlobalFree(hmem);
        }
    } else {
        let _ = GlobalFree(hmem);
    }
}

unsafe fn read_clipboard_locked() -> Option<ClipboardPayload> {
    // 1. 优先文件列表 CF_HDROP
    let hdrop_handle = GetClipboardData(CF_HDROP as u32);
    if !hdrop_handle.is_null() {
        let hdrop = hdrop_handle as HDROP;
        let count = DragQueryFileW(hdrop, u32::MAX, std::ptr::null_mut(), 0);
        if count > 0 {
            let mut paths = Vec::with_capacity(count as usize);
            for i in 0..count {
                let len = DragQueryFileW(hdrop, i, std::ptr::null_mut(), 0);
                if len > 0 {
                    let mut buf = vec![0u16; len as usize + 1];
                    let copied = DragQueryFileW(hdrop, i, buf.as_mut_ptr(), buf.len() as u32);
                    if copied > 0 {
                        let os = OsString::from_wide(&buf[..copied as usize]);
                        paths.push(PathBuf::from(os));
                    }
                }
            }
            if !paths.is_empty() {
                return Some(ClipboardPayload::Files(paths));
            }
        }
    }

    // 2. 图片（先看原生 PNG 格式，再回退 CF_DIB）
    let png_fmt = register_png_format();
    if png_fmt != 0 {
        let h_png = GetClipboardData(png_fmt) as HGLOBAL;
        if let Some(bytes) = read_hglobal_bytes(h_png) {
            if bytes.len() <= MAX_INLINE_IMAGE_BYTES {
                return Some(ClipboardPayload::ImagePNG(bytes));
            }
        }
    }
    let h_dib = GetClipboardData(CF_DIB as u32) as HGLOBAL;
    if let Some(dib_bytes) = read_hglobal_bytes(h_dib) {
        if let Some(png_bytes) = dib_to_png(&dib_bytes) {
            if png_bytes.len() <= MAX_INLINE_IMAGE_BYTES {
                return Some(ClipboardPayload::ImagePNG(png_bytes));
            }
        }
    }

    // 3. 文本 CF_UNICODETEXT
    let h_text = GetClipboardData(CF_UNICODETEXT as u32) as HGLOBAL;
    if !h_text.is_null() {
        let ptr = GlobalLock(h_text) as *const u16;
        if !ptr.is_null() {
            let max_u16 = GlobalSize(h_text) / 2;
            let slice = std::slice::from_raw_parts(ptr, max_u16);
            let nul_pos = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
            let text = String::from_utf16_lossy(&slice[..nul_pos]);
            let _ = GlobalUnlock(h_text);
            if !text.is_empty() {
                return Some(ClipboardPayload::Text(text));
            }
        }
    }

    None
}

unsafe fn read_hglobal_bytes(h: HGLOBAL) -> Option<Vec<u8>> {
    if h.is_null() {
        return None;
    }
    let size = GlobalSize(h);
    if size == 0 {
        return None;
    }
    let ptr = GlobalLock(h) as *const u8;
    if ptr.is_null() {
        return None;
    }
    let slice = std::slice::from_raw_parts(ptr, size);
    let out = slice.to_vec();
    let _ = GlobalUnlock(h);
    Some(out)
}

fn register_png_format() -> u32 {
    let name: Vec<u16> = "PNG\0".encode_utf16().collect();
    unsafe { RegisterClipboardFormatW(name.as_ptr()) }
}

fn png_to_dib_v3(png_data: &[u8]) -> Option<Vec<u8>> {
    let decoder = png::Decoder::new(Cursor::new(png_data));
    let mut reader = decoder.read_info().ok()?;
    let default_pppm = ((crate::win32::display::system_dpi() as f64) * 39.37007874015748).round() as i32;
    let (ppm_x, ppm_y) = match reader.info().pixel_dims {
        Some(pd) if pd.unit == png::Unit::Meter && pd.xppu > 0 && pd.yppu > 0 => {
            (pd.xppu as i32, pd.yppu as i32)
        }
        _ => (default_pppm, default_pppm),
    };
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).ok()?;
    let w = info.width;
    let h = info.height;
    let raw = &buf[..info.buffer_size()];

    let mut rgba = Vec::with_capacity((w * h * 4) as usize);
    match info.color_type {
        png::ColorType::Rgba => rgba.extend_from_slice(raw),
        png::ColorType::Rgb => {
            for px in raw.chunks_exact(3) {
                rgba.extend_from_slice(&[px[0], px[1], px[2], 255]);
            }
        }
        png::ColorType::Grayscale => {
            for &g in raw {
                rgba.extend_from_slice(&[g, g, g, 255]);
            }
        }
        png::ColorType::GrayscaleAlpha => {
            for px in raw.chunks_exact(2) {
                rgba.extend_from_slice(&[px[0], px[0], px[0], px[1]]);
            }
        }
        _ => return None,
    }

    let hdr_size = std::mem::size_of::<BITMAPINFOHEADER>();
    let mut out = vec![0u8; hdr_size + (w * h * 4) as usize];
    let hdr = BITMAPINFOHEADER {
        biSize: hdr_size as u32,
        biWidth: w as i32,
        biHeight: h as i32, // bottom-up DIB
        biPlanes: 1,
        biBitCount: 32,
        biCompression: 0, // BI_RGB
        biSizeImage: w * h * 4,
        biXPelsPerMeter: ppm_x,
        biYPelsPerMeter: ppm_y,
        biClrUsed: 0,
        biClrImportant: 0,
    };
    unsafe {
        std::ptr::copy_nonoverlapping(&hdr as *const BITMAPINFOHEADER as *const u8, out.as_mut_ptr(), hdr_size);
    }

    let row_bytes = (w * 4) as usize;
    for y in 0..h as usize {
        let src_row = &rgba[(h as usize - 1 - y) * row_bytes..(h as usize - y) * row_bytes];
        let dst_row = &mut out[hdr_size + y * row_bytes..hdr_size + (y + 1) * row_bytes];
        for (src_px, dst_px) in src_row.chunks_exact(4).zip(dst_row.chunks_exact_mut(4)) {
            // RGBA -> BGRA
            dst_px[0] = src_px[2];
            dst_px[1] = src_px[1];
            dst_px[2] = src_px[0];
            dst_px[3] = src_px[3];
        }
    }
    Some(out)
}

fn dib_to_png(dib: &[u8]) -> Option<Vec<u8>> {
    if dib.len() < std::mem::size_of::<BITMAPINFOHEADER>() {
        return None;
    }
    let hdr: BITMAPINFOHEADER = unsafe { std::ptr::read_unaligned(dib.as_ptr() as *const BITMAPINFOHEADER) };
    let bpp = hdr.biBitCount;
    if hdr.biCompression != 0 || (bpp != 24 && bpp != 32) {
        return None;
    }
    let w = hdr.biWidth.unsigned_abs();
    let h = hdr.biHeight.unsigned_abs();
    if w == 0 || h == 0 || w > 16384 || h > 16384 {
        return None;
    }
    let top_down = hdr.biHeight < 0;
    let bytes_per_pixel = (bpp / 8) as usize;
    let stride = ((w as usize * bytes_per_pixel) + 3) & !3;
    let pixel_offset = hdr.biSize as usize;
    if dib.len() < pixel_offset + stride * h as usize {
        return None;
    }

    let mut rgba = vec![0u8; (w * h * 4) as usize];
    for y in 0..h as usize {
        let src_y = if top_down { y } else { h as usize - 1 - y };
        let src_row = &dib[pixel_offset + src_y * stride..pixel_offset + (src_y + 1) * stride];
        let dst_row = &mut rgba[y * (w as usize * 4)..(y + 1) * (w as usize * 4)];
        for x in 0..w as usize {
            let s = &src_row[x * bytes_per_pixel..];
            let d = &mut dst_row[x * 4..];
            d[0] = s[2];
            d[1] = s[1];
            d[2] = s[0];
            d[3] = if bpp == 32 { s[3] } else { 255 };
        }
    }

    let mut png_out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut png_out, w, h);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().ok()?;
        writer.write_image_data(&rgba).ok()?;
    }
    Some(png_out)
}
