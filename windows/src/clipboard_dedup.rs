use std::io::Cursor;

use sha2::{Digest, Sha256};

/// 跨设备剪贴板 SHA-256 内容去重器，彻底消除 Windows 剪贴板历史（Win+V）或格式二次改写引发的回环重发
#[derive(Debug, Default)]
pub struct ClipboardDeduplicator {
    last_received_digest: Option<[u8; 32]>,
    last_sent_digest: Option<[u8; 32]>,
}

impl ClipboardDeduplicator {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn digest_for_text(text: &str) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(b"text:");
        hasher.update(text.as_bytes());
        hasher.finalize().into()
    }

    pub fn digest_for_rgba(w: u32, h: u32, rgba: &[u8]) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(b"rgba:");
        hasher.update(w.to_le_bytes());
        hasher.update(h.to_le_bytes());
        hasher.update(rgba);
        hasher.finalize().into()
    }

    /// 优先将 PNG 解码为规范化 RGBA 像素摘要；即使被 Win+V / CF_DIB 重新压缩编码，只要像素相同即命中去重
    pub fn digest_for_png_bytes(png_data: &[u8]) -> [u8; 32] {
        if let Some((w, h, rgba)) = decode_png_to_rgba(png_data) {
            return Self::digest_for_rgba(w, h, &rgba);
        }
        let mut hasher = Sha256::new();
        hasher.update(b"png:");
        hasher.update(png_data);
        hasher.finalize().into()
    }

    pub fn should_accept_and_mark_text(&mut self, text: &str) -> bool {
        let d = Self::digest_for_text(text);
        if self.last_received_digest == Some(d) || self.last_sent_digest == Some(d) {
            return false;
        }
        self.last_received_digest = Some(d);
        self.last_sent_digest = Some(d);
        true
    }

    pub fn should_accept_and_mark_png(&mut self, png_data: &[u8]) -> bool {
        let d = Self::digest_for_png_bytes(png_data);
        if self.last_received_digest == Some(d) || self.last_sent_digest == Some(d) {
            return false;
        }
        self.last_received_digest = Some(d);
        self.last_sent_digest = Some(d);
        true
    }

    /// 仅当本次文本摘要与最近已同步内容不同时返回 true 并记录摘要
    pub fn mark_sent_text(&mut self, text: &str) -> bool {
        let d = Self::digest_for_text(text);
        if self.last_sent_digest == Some(d) || self.last_received_digest == Some(d) {
            return false;
        }
        self.last_sent_digest = Some(d);
        true
    }

    /// 仅当本次图片摘要与最近已同步内容不同时返回 true 并记录摘要
    pub fn mark_sent_png(&mut self, png_data: &[u8]) -> bool {
        let d = Self::digest_for_png_bytes(png_data);
        if self.last_sent_digest == Some(d) || self.last_received_digest == Some(d) {
            return false;
        }
        self.last_sent_digest = Some(d);
        true
    }

    /// 强制记录最新发送摘要（供用户手动点击“立即同步剪贴板”使用）
    pub fn force_mark_text(&mut self, text: &str) {
        self.last_sent_digest = Some(Self::digest_for_text(text));
    }

    pub fn force_mark_png(&mut self, png_data: &[u8]) {
        self.last_sent_digest = Some(Self::digest_for_png_bytes(png_data));
    }

    pub fn reset(&mut self) {
        self.last_received_digest = None;
        self.last_sent_digest = None;
    }
}

fn decode_png_to_rgba(png_data: &[u8]) -> Option<(u32, u32, Vec<u8>)> {
    let decoder = png::Decoder::new(Cursor::new(png_data));
    let mut reader = decoder.read_info().ok()?;
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader.next_frame(&mut buf).ok()?;
    let w = info.width;
    let h = info.height;
    let raw = &buf[..info.buffer_size()];

    let mut rgba = Vec::with_capacity((w as usize) * (h as usize) * 4);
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
    Some((w, h, rgba))
}
