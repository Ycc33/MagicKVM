/// 跨平台纯 Rust 抗锯齿矢量像素画布渲染引擎（32-bit BGRA，零外部依赖）
/// 专为 Windows 高分屏暗色 Studio 控制台提供亚像素抗锯齿圆角、渐变、BrandHeroEmblem 与 StudioDisplay 矢量插画。

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BrandEmblemMode {
    Disconnected,
    Connecting,
    Connected,
    ControllingPeer,
    ControlledByPeer,
    Error,
}

pub struct PixelCanvas {
    pub width: i32,
    pub height: i32,
    /// 按行主序存储 BGRA 字节（兼容 Win32 top-down 32bpp DIBSection：B, G, R, A）
    pub bgra: Vec<u8>,
}

impl PixelCanvas {
    pub fn new(width: i32, height: i32) -> Self {
        let w = width.max(1);
        let h = height.max(1);
        Self {
            width: w,
            height: h,
            bgra: vec![0; (w as usize) * (h as usize) * 4],
        }
    }

    pub fn clear(&mut self, rgb: u32) {
        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;
        for px in self.bgra.chunks_exact_mut(4) {
            px[0] = b;
            px[1] = g;
            px[2] = r;
            px[3] = 255;
        }
    }

    #[inline]
    pub fn blend_pixel(&mut self, x: i32, y: i32, r: u8, g: u8, b: u8, alpha: f32) {
        if x < 0 || y < 0 || x >= self.width || y >= self.height || alpha <= 0.002 {
            return;
        }
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 4;
        let a = alpha.clamp(0.0, 1.0);
        if a >= 0.996 {
            self.bgra[idx] = b;
            self.bgra[idx + 1] = g;
            self.bgra[idx + 2] = r;
            self.bgra[idx + 3] = 255;
            return;
        }
        let inv = 1.0 - a;
        self.bgra[idx] = ((b as f32) * a + (self.bgra[idx] as f32) * inv).round() as u8;
        self.bgra[idx + 1] = ((g as f32) * a + (self.bgra[idx + 1] as f32) * inv).round() as u8;
        self.bgra[idx + 2] = ((r as f32) * a + (self.bgra[idx + 2] as f32) * inv).round() as u8;
        self.bgra[idx + 3] = 255;
    }

    /// Analytical SDF 圆角矩形填充（亚像素平滑边缘）
    pub fn fill_rrect(&mut self, x: f32, y: f32, w: f32, h: f32, radius: f32, rgb: u32, alpha: f32) {
        self.fill_rrect_vgrad(x, y, w, h, radius, rgb, rgb, alpha);
    }

    pub fn fill_rrect_vgrad(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        top_rgb: u32,
        bottom_rgb: u32,
        alpha: f32,
    ) {
        if w <= 0.5 || h <= 0.5 || alpha <= 0.002 {
            return;
        }
        let rad = radius.min(w * 0.5).min(h * 0.5).max(0.0);
        let x0 = (x.floor() as i32 - 1).max(0);
        let y0 = (y.floor() as i32 - 1).max(0);
        let x1 = ((x + w).ceil() as i32 + 1).min(self.width - 1);
        let y1 = ((y + h).ceil() as i32 + 1).min(self.height - 1);
        let cx = x + w * 0.5;
        let cy = y + h * 0.5;
        let bx = (w * 0.5 - rad).max(0.0);
        let by = (h * 0.5 - rad).max(0.0);

        let tr = ((top_rgb >> 16) & 0xFF) as f32;
        let tg = ((top_rgb >> 8) & 0xFF) as f32;
        let tb = (top_rgb & 0xFF) as f32;
        let br = ((bottom_rgb >> 16) & 0xFF) as f32;
        let bg = ((bottom_rgb >> 8) & 0xFF) as f32;
        let bb = (bottom_rgb & 0xFF) as f32;

        for py in y0..=y1 {
            let fy = (py as f32 + 0.5 - y) / h;
            let t = fy.clamp(0.0, 1.0);
            let cr = (tr + (br - tr) * t).round() as u8;
            let cg = (tg + (bg - tg) * t).round() as u8;
            let cb = (tb + (bb - tb) * t).round() as u8;

            for px in x0..=x1 {
                let dx = (px as f32 + 0.5 - cx).abs() - bx;
                let dy = (py as f32 + 0.5 - cy).abs() - by;
                let ox = dx.max(0.0);
                let oy = dy.max(0.0);
                let dist = (ox * ox + oy * oy).sqrt() + dx.max(dy).min(0.0) - rad;
                let cov = (0.5 - dist).clamp(0.0, 1.0);
                if cov > 0.002 {
                    self.blend_pixel(px, py, cr, cg, cb, cov * alpha);
                }
            }
        }
    }

    pub fn stroke_rrect(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        stroke_w: f32,
        rgb: u32,
        alpha: f32,
    ) {
        if w <= 0.5 || h <= 0.5 || stroke_w <= 0.05 || alpha <= 0.002 {
            return;
        }
        let rad = radius.min(w * 0.5).min(h * 0.5).max(0.0);
        let pad = stroke_w.ceil() as i32 + 2;
        let x0 = (x.floor() as i32 - pad).max(0);
        let y0 = (y.floor() as i32 - pad).max(0);
        let x1 = ((x + w).ceil() as i32 + pad).min(self.width - 1);
        let y1 = ((y + h).ceil() as i32 + pad).min(self.height - 1);
        let cx = x + w * 0.5;
        let cy = y + h * 0.5;
        let bx = (w * 0.5 - rad).max(0.0);
        let by = (h * 0.5 - rad).max(0.0);

        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;

        for py in y0..=y1 {
            for px in x0..=x1 {
                let dx = (px as f32 + 0.5 - cx).abs() - bx;
                let dy = (py as f32 + 0.5 - cy).abs() - by;
                let ox = dx.max(0.0);
                let oy = dy.max(0.0);
                let d_outer = (ox * ox + oy * oy).sqrt() + dx.max(dy).min(0.0) - rad;
                // 内向描边 [0 .. -stroke_w]
                let cov_out = (0.5 - d_outer).clamp(0.0, 1.0);
                let cov_in = (0.5 - (-stroke_w - d_outer)).clamp(0.0, 1.0);
                let cov = (cov_out - (1.0 - cov_in)).clamp(0.0, 1.0);
                if cov > 0.002 {
                    self.blend_pixel(px, py, r, g, b, cov * alpha);
                }
            }
        }
    }

    pub fn draw_dashed_rrect(
        &mut self,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        stroke_w: f32,
        rgb: u32,
        alpha: f32,
    ) {
        // 用分段线条在圆角内缩边界上绘制精致虚线框
        let r = radius.min(w * 0.5).min(h * 0.5);
        let dash = 7.0f32;
        let gap = 5.0f32;
        // 顶边与底边
        let mut cur = x + r;
        while cur < x + w - r {
            let end = (cur + dash).min(x + w - r);
            self.draw_line_aa(cur, y, end, y, stroke_w, rgb, alpha);
            self.draw_line_aa(cur, y + h, end, y + h, stroke_w, rgb, alpha);
            cur += dash + gap;
        }
        // 左边与右边
        let mut cy = y + r;
        while cy < y + h - r {
            let end = (cy + dash).min(y + h - r);
            self.draw_line_aa(x, cy, x, end, stroke_w, rgb, alpha);
            self.draw_line_aa(x + w, cy, x + w, end, stroke_w, rgb, alpha);
            cy += dash + gap;
        }
    }

    pub fn fill_circle(&mut self, cx: f32, cy: f32, radius: f32, rgb: u32, alpha: f32) {
        if radius <= 0.1 || alpha <= 0.002 {
            return;
        }
        let x0 = ((cx - radius).floor() as i32 - 1).max(0);
        let y0 = ((cy - radius).floor() as i32 - 1).max(0);
        let x1 = ((cx + radius).ceil() as i32 + 1).min(self.width - 1);
        let y1 = ((cy + radius).ceil() as i32 + 1).min(self.height - 1);
        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;
        for py in y0..=y1 {
            for px in x0..=x1 {
                let d = ((px as f32 + 0.5 - cx).hypot(py as f32 + 0.5 - cy)) - radius;
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.002 {
                    self.blend_pixel(px, py, r, g, b, cov * alpha);
                }
            }
        }
    }

    pub fn draw_line_aa(
        &mut self,
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        thickness: f32,
        rgb: u32,
        alpha: f32,
    ) {
        let half = (thickness * 0.5).max(0.4);
        let pad = (half + 1.5).ceil() as i32;
        let min_x = (x1.min(x2).floor() as i32 - pad).max(0);
        let max_x = (x1.max(x2).ceil() as i32 + pad).min(self.width - 1);
        let min_y = (y1.min(y2).floor() as i32 - pad).max(0);
        let max_y = (y1.max(y2).ceil() as i32 + pad).min(self.height - 1);

        let vx = x2 - x1;
        let vy = y2 - y1;
        let len_sq = vx * vx + vy * vy;
        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;

        for py in min_y..=max_y {
            for px in min_x..=max_x {
                let cx = px as f32 + 0.5;
                let cy = py as f32 + 0.5;
                let d = if len_sq < 1e-4 {
                    (cx - x1).hypot(cy - y1) - half
                } else {
                    let t = (((cx - x1) * vx + (cy - y1) * vy) / len_sq).clamp(0.0, 1.0);
                    let proj_x = x1 + vx * t;
                    let proj_y = y1 + vy * t;
                    (cx - proj_x).hypot(cy - proj_y) - half
                };
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.002 {
                    self.blend_pixel(px, py, r, g, b, cov * alpha);
                }
            }
        }
    }

    pub fn fill_radial_glow(&mut self, cx: f32, cy: f32, radius: f32, rgb: u32, max_alpha: f32) {
        if radius <= 1.0 || max_alpha <= 0.002 {
            return;
        }
        let x0 = ((cx - radius).floor() as i32).max(0);
        let y0 = ((cy - radius).floor() as i32).max(0);
        let x1 = ((cx + radius).ceil() as i32).min(self.width - 1);
        let y1 = ((cy + radius).ceil() as i32).min(self.height - 1);
        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;
        for py in y0..=y1 {
            for px in x0..=x1 {
                let d = (px as f32 + 0.5 - cx).hypot(py as f32 + 0.5 - cy) / radius;
                if d < 1.0 {
                    let falloff = (1.0 - d) * (1.0 - d);
                    self.blend_pixel(px, py, r, g, b, falloff * max_alpha);
                }
            }
        }
    }

    /// 1:1 复刻 macOS v1.2.14 BrandHeroEmblem：黑曜石圆角玻璃方徽章 + 双屏无缝桥接矢量图形
    pub fn draw_brand_hero_emblem(&mut self, x: f32, y: f32, size: f32, accent_rgb: u32, mode: BrandEmblemMode) {
        let radius = size * 0.28;
        self.fill_rrect_vgrad(x, y, size, size, radius, 0x252A37, 0x171B24, 1.0);
        // 内部状态径向微光
        let pad = size * 0.14;
        self.fill_radial_glow(x + size * 0.5, y + size * 0.5, size * 0.44, accent_rgb, 0.26);
        self.stroke_rrect(x, y, size, size, radius, 1.0, accent_rgb, 0.48);
        self.stroke_rrect(x + 1.0, y + 1.0, size - 2.0, size - 2.0, radius - 1.0, 0.8, 0xFFFFFF, 0.10);

        // 双圆角微屏线框 + 中央连通桥接符号
        let sw = size * 0.26;
        let sh = size * 0.30;
        let sy = y + (size - sh) * 0.5;
        let lx = x + pad + size * 0.04;
        let rx = x + size - pad - size * 0.04 - sw;
        let lw = (size * 0.042).max(1.25);

        let (la, ra) = match mode {
            BrandEmblemMode::Disconnected => (0.90, 0.38),
            BrandEmblemMode::ControllingPeer => (0.40, 0.96),
            BrandEmblemMode::ControlledByPeer => (0.96, 0.40),
            BrandEmblemMode::Error => (0.48, 0.48),
            _ => (0.92, 0.92),
        };
        self.stroke_rrect(lx, sy, sw, sh, size * 0.06, lw, 0xF4F7FF, la);
        self.stroke_rrect(rx, sy, sw, sh, size * 0.06, lw, 0xF4F7FF, ra);

        let mx = x + size * 0.5;
        let my = y + size * 0.5;
        match mode {
            BrandEmblemMode::Connected => {
                // 四芒星光点桥接
                self.draw_line_aa(mx - size * 0.09, my, mx + size * 0.09, my, lw * 0.9, 0xFFFFFF, 1.0);
                self.draw_line_aa(mx, my - size * 0.09, mx, my + size * 0.09, lw * 0.9, 0xFFFFFF, 1.0);
                self.fill_circle(mx, my, lw * 1.15, 0xFFFFFF, 1.0);
            }
            BrandEmblemMode::ControllingPeer => {
                self.draw_line_aa(mx - size * 0.10, my, mx + size * 0.10, my, lw, 0xFFFFFF, 1.0);
                self.draw_line_aa(mx + size * 0.04, my - size * 0.06, mx + size * 0.10, my, lw, 0xFFFFFF, 1.0);
                self.draw_line_aa(mx + size * 0.04, my + size * 0.06, mx + size * 0.10, my, lw, 0xFFFFFF, 1.0);
            }
            BrandEmblemMode::ControlledByPeer => {
                self.draw_line_aa(mx + size * 0.10, my, mx - size * 0.10, my, lw, 0xFFFFFF, 1.0);
                self.draw_line_aa(mx - size * 0.04, my - size * 0.06, mx - size * 0.10, my, lw, 0xFFFFFF, 1.0);
                self.draw_line_aa(mx - size * 0.04, my + size * 0.06, mx - size * 0.10, my, lw, 0xFFFFFF, 1.0);
            }
            BrandEmblemMode::Error => {
                self.draw_line_aa(mx, my - size * 0.08, mx, my + size * 0.02, lw * 1.1, 0xFF6B6B, 1.0);
                self.fill_circle(mx, my + size * 0.08, lw * 0.65, 0xFF6B6B, 1.0);
            }
            BrandEmblemMode::Connecting => {
                self.fill_circle(mx - size * 0.06, my, lw * 0.55, 0xFFFFFF, 0.78);
                self.fill_circle(mx, my, lw * 0.72, 0xFFFFFF, 1.0);
                self.fill_circle(mx + size * 0.06, my, lw * 0.55, 0xFFFFFF, 0.78);
            }
            BrandEmblemMode::Disconnected => {
                self.draw_line_aa(lx + sw * 0.22, sy + sh + size * 0.05, lx + sw * 0.78, sy + sh + size * 0.05, lw * 0.85, 0xF4F7FF, 0.65);
            }
        }
    }

    /// 1:1 复刻 macOS StudioDisplayIllustration：钛金属显示器 + 极光渐变屏 + OS 微细节 + 阳极铝支架底座
    pub fn draw_studio_display(
        &mut self,
        cx: f32,
        top_y: f32,
        width: f32,
        is_windows_peer: bool,
        is_online: bool,
        is_local: bool,
        alpha: f32,
    ) {
        let sh = width * 0.64;
        let x = cx - width * 0.5;
        let corner = (width * 0.10).max(3.5);

        // 1. 钛金属外壳与高光描边
        self.fill_rrect_vgrad(x, top_y, width, sh, corner, 0x424752, 0x20232B, alpha);
        self.stroke_rrect(
            x,
            top_y,
            width,
            sh,
            corner,
            1.0,
            0xFFFFFF,
            alpha * if is_online || is_local { 0.34 } else { 0.14 },
        );

        // 2. 内屏极光渐变
        let pad = (width * 0.055).max(2.2);
        let sx = x + pad;
        let sy = top_y + pad;
        let sw = width - pad * 2.0;
        let inner_h = sh - pad * 2.0;
        let inner_r = (corner - 1.5).max(1.5);

        let (top_c, bot_c) = if is_local {
            (0x198FF0u32, 0x3847C2u32)
        } else if !is_online {
            (0x1E2129, 0x16181E)
        } else if is_windows_peer {
            (0x1F70E0, 0x243D9E)
        } else {
            (0x1FAD9E, 0x335CC7)
        };
        self.fill_rrect_vgrad(sx, sy, sw, inner_h, inner_r, top_c, bot_c, alpha);

        // 3. OS 微缩细节
        if is_online || is_local {
            // 顶部反光高亮
            self.fill_rrect(sx + 1.0, sy + 1.0, sw - 2.0, inner_h * 0.35, inner_r, 0xFFFFFF, alpha * 0.12);

            if is_windows_peer && !is_local {
                // Windows 四格视窗徽标与任务栏
                let sq = (width * 0.085).max(3.0);
                let gap = 1.6;
                let gx = cx - sq - gap * 0.5;
                let gy = sy + inner_h * 0.5 - sq - gap * 0.5 - 1.0;
                self.fill_rrect(gx, gy, sq, sq, 0.8, 0xFFFFFF, alpha * 0.68);
                self.fill_rrect(gx + sq + gap, gy, sq, sq, 0.8, 0xFFFFFF, alpha * 0.50);
                self.fill_rrect(gx, gy + sq + gap, sq, sq, 0.8, 0xFFFFFF, alpha * 0.50);
                self.fill_rrect(gx + sq + gap, gy + sq + gap, sq, sq, 0.8, 0xFFFFFF, alpha * 0.68);
                let tb_h = (width * 0.045).max(2.0);
                self.fill_rrect(sx + 2.0, sy + inner_h - tb_h - 1.5, sw - 4.0, tb_h, 1.0, 0xFFFFFF, alpha * 0.34);
            } else {
                // macOS 顶部菜单栏 + 底部悬浮毛玻璃 Dock
                let bar_h = (width * 0.032).max(1.6);
                self.fill_rrect(cx - sw * 0.32, sy + 2.5, sw * 0.64, bar_h, 1.0, 0xFFFFFF, alpha * 0.30);
                let dock_h = (width * 0.056).max(2.2);
                self.fill_rrect(cx - sw * 0.24, sy + inner_h - dock_h - 2.5, sw * 0.48, dock_h, 1.2, 0xFFFFFF, alpha * 0.48);
            }
        } else {
            self.stroke_rrect(sx + 2.5, sy + 2.5, sw - 5.0, inner_h - 5.0, inner_r, 0.8, 0xFFFFFF, alpha * 0.08);
        }

        // 4. 阳极氧化铝支架与薄底座
        let neck_w = (width * 0.16).max(5.0);
        let neck_h = (width * 0.085).max(3.5);
        self.fill_rrect_vgrad(cx - neck_w * 0.5, top_y + sh, neck_w, neck_h, 0.5, 0x70747D, 0xA2A6B0, alpha);

        let base_w = width * 0.42;
        let base_h = (width * 0.045).max(2.5);
        self.fill_rrect_vgrad(cx - base_w * 0.5, top_y + sh + neck_h, base_w, base_h, 1.4, 0xB8BCC6, 0x7A7E87, alpha);

        // 5. 右上角状态指示圆点
        let dot_r = (width * 0.075).max(3.8);
        let dx = x + width - 1.0;
        let dy = top_y + 1.0;
        self.fill_circle(dx, dy, dot_r + 1.5, 0x161922, alpha);
        self.fill_circle(dx, dy, dot_r, if is_online || is_local { 0x34D399 } else { 0x6B7280 }, alpha);
    }

    /// macOS / Fluent 风格圆润胶囊开关
    pub fn draw_toggle_switch(&mut self, x: f32, y: f32, scale: f32, is_on: bool, is_hovered: bool) {
        let w = 36.0 * scale;
        let h = 20.0 * scale;
        let track_rgb = if is_on {
            if is_hovered { 0x459BFF } else { 0x2F84F6 }
        } else if is_hovered {
            0x4A505E
        } else {
            0x363B46
        };
        self.fill_rrect(x, y, w, h, h * 0.5, track_rgb, 1.0);
        if !is_on {
            self.stroke_rrect(x, y, w, h, h * 0.5, 1.0, 0xFFFFFF, 0.12);
        }
        let knob_r = h * 0.39;
        let knob_cx = if is_on { x + w - h * 0.5 } else { x + h * 0.5 };
        let knob_cy = y + h * 0.5;
        self.fill_circle(knob_cx, knob_cy, knob_r, 0xFFFFFF, 0.98);
    }

    pub fn stroke_circle(&mut self, cx: f32, cy: f32, radius: f32, stroke_w: f32, rgb: u32, alpha: f32) {
        if radius <= 0.1 || stroke_w <= 0.05 || alpha <= 0.002 {
            return;
        }
        let pad = stroke_w * 0.5 + 1.5;
        let x0 = ((cx - radius - pad).floor() as i32).max(0);
        let y0 = ((cy - radius - pad).floor() as i32).max(0);
        let x1 = ((cx + radius + pad).ceil() as i32).min(self.width - 1);
        let y1 = ((cy + radius + pad).ceil() as i32).min(self.height - 1);
        let r = ((rgb >> 16) & 0xFF) as u8;
        let g = ((rgb >> 8) & 0xFF) as u8;
        let b = (rgb & 0xFF) as u8;
        let half = stroke_w * 0.5;
        for py in y0..=y1 {
            for px in x0..=x1 {
                let d = ((px as f32 + 0.5 - cx).hypot(py as f32 + 0.5 - cy) - radius).abs() - half;
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.002 {
                    self.blend_pixel(px, py, r, g, b, cov * alpha);
                }
            }
        }
    }

    pub fn stroke_arc(
        &mut self,
        cx: f32,
        cy: f32,
        radius: f32,
        start_rad: f32,
        end_rad: f32,
        stroke_w: f32,
        rgb: u32,
        alpha: f32,
    ) {
        if radius <= 0.1 || stroke_w <= 0.05 || alpha <= 0.002 {
            return;
        }
        let span = (end_rad - start_rad).abs();
        let steps = ((span / (std::f32::consts::PI / 18.0)).ceil() as usize).clamp(4, 48);
        let mut prev_x = cx + radius * start_rad.cos();
        let mut prev_y = cy + radius * start_rad.sin();
        for i in 1..=steps {
            let t = i as f32 / steps as f32;
            let ang = start_rad + (end_rad - start_rad) * t;
            let nx = cx + radius * ang.cos();
            let ny = cy + radius * ang.sin();
            self.draw_line_aa(prev_x, prev_y, nx, ny, stroke_w, rgb, alpha);
            prev_x = nx;
            prev_y = ny;
        }
    }

    pub fn from_subrect_bgra(src_bgra: &[u8], src_w: i32, src_h: i32, rx: i32, ry: i32, rw: i32, rh: i32) -> Self {
        let mut canvas = Self::new(rw, rh);
        if src_w <= 0 || src_h <= 0 || rw <= 0 || rh <= 0 {
            return canvas;
        }
        let src_stride = (src_w as usize) * 4;
        let dst_stride = (canvas.width as usize) * 4;
        for row in 0..canvas.height {
            let sy = ry + row;
            if sy < 0 || sy >= src_h {
                continue;
            }
            for col in 0..canvas.width {
                let sx = rx + col;
                if sx < 0 || sx >= src_w {
                    continue;
                }
                let s_off = (sy as usize) * src_stride + (sx as usize) * 4;
                let d_off = (row as usize) * dst_stride + (col as usize) * 4;
                if s_off + 4 <= src_bgra.len() && d_off + 4 <= canvas.bgra.len() {
                    canvas.bgra[d_off..d_off + 4].copy_from_slice(&src_bgra[s_off..s_off + 4]);
                }
            }
        }
        canvas
    }

    pub fn blit_to_bgra(&self, dst_bgra: &mut [u8], dst_w: i32, dst_h: i32, rx: i32, ry: i32) {
        if dst_w <= 0 || dst_h <= 0 || self.width <= 0 || self.height <= 0 {
            return;
        }
        let src_stride = (self.width as usize) * 4;
        let dst_stride = (dst_w as usize) * 4;
        for row in 0..self.height {
            let dy = ry + row;
            if dy < 0 || dy >= dst_h {
                continue;
            }
            let x_start = (-rx).max(0);
            let x_end = (dst_w - rx).min(self.width);
            if x_end <= x_start {
                continue;
            }
            let count = ((x_end - x_start) as usize) * 4;
            let s_off = (row as usize) * src_stride + (x_start as usize) * 4;
            let d_off = (dy as usize) * dst_stride + ((rx + x_start) as usize) * 4;
            if s_off + count <= self.bgra.len() && d_off + count <= dst_bgra.len() {
                dst_bgra[d_off..d_off + count].copy_from_slice(&self.bgra[s_off..s_off + count]);
            }
        }
    }

    /// 绘制与 macOS Apple SF Symbols 风格一致的抗锯齿线性矢量图标
    pub fn draw_snip_icon(&mut self, icon: SnipIcon, cx: f32, cy: f32, size: f32, rgb: u32, alpha: f32) {
        if size <= 2.0 || alpha <= 0.002 {
            return;
        }
        let u = size;
        let lw = (u * 0.092).max(1.35);
        let pi = std::f32::consts::PI;

        match icon {
            SnipIcon::Rect => {
                self.stroke_rrect(cx - 0.39 * u, cy - 0.29 * u, 0.78 * u, 0.58 * u, 0.11 * u, lw, rgb, alpha);
            }
            SnipIcon::Ellipse => {
                self.stroke_circle(cx, cy, 0.33 * u, lw, rgb, alpha);
            }
            SnipIcon::Arrow => {
                let x0 = cx - 0.26 * u;
                let y0 = cy + 0.26 * u;
                let x1 = cx + 0.26 * u;
                let y1 = cy - 0.26 * u;
                self.draw_line_aa(x0, y0, x1, y1, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.01 * u, y1, x1, y1, lw, rgb, alpha);
                self.draw_line_aa(x1, y1, x1, cy + 0.01 * u, lw, rgb, alpha);
            }
            SnipIcon::Line => {
                self.draw_line_aa(cx - 0.28 * u, cy + 0.28 * u, cx + 0.28 * u, cy - 0.28 * u, lw, rgb, alpha);
            }
            SnipIcon::Pen => {
                // 45° 斜放铅笔：笔尾右上 -> 笔尖左下
                let d = 0.70710677_f32;
                let hw = 0.092 * u;
                let tail_x = cx + 0.20 * u;
                let tail_y = cy - 0.20 * u;
                let col_x = cx - 0.12 * u;
                let col_y = cy + 0.12 * u;
                let tip_x = cx - 0.33 * u;
                let tip_y = cy + 0.33 * u;
                let nx = -d * hw;
                let ny = -d * hw;

                // 笔尾封口 & 笔领横线 & 笔身双边
                self.draw_line_aa(tail_x + nx, tail_y + ny, tail_x - nx, tail_y - ny, lw, rgb, alpha);
                self.draw_line_aa(col_x + nx, col_y + ny, col_x - nx, col_y - ny, lw * 0.9, rgb, alpha);
                self.draw_line_aa(tail_x + nx, tail_y + ny, col_x + nx, col_y + ny, lw, rgb, alpha);
                self.draw_line_aa(tail_x - nx, tail_y - ny, col_x - nx, col_y - ny, lw, rgb, alpha);
                // 笔尖收拢
                self.draw_line_aa(col_x + nx, col_y + ny, tip_x, tip_y, lw, rgb, alpha);
                self.draw_line_aa(col_x - nx, col_y - ny, tip_x, tip_y, lw, rgb, alpha);
            }
            SnipIcon::Highlighter => {
                // 45° 宽身荧光马克笔 + 底部荧光短线
                let d = 0.70710677_f32;
                let hw = 0.122 * u;
                let tail_x = cx + 0.20 * u;
                let tail_y = cy - 0.20 * u;
                let col_x = cx - 0.06 * u;
                let col_y = cy + 0.06 * u;
                let nx = -d * hw;
                let ny = -d * hw;

                self.draw_line_aa(tail_x + nx, tail_y + ny, tail_x - nx, tail_y - ny, lw, rgb, alpha);
                self.draw_line_aa(col_x + nx, col_y + ny, col_x - nx, col_y - ny, lw * 0.9, rgb, alpha);
                self.draw_line_aa(tail_x + nx, tail_y + ny, col_x + nx, col_y + ny, lw, rgb, alpha);
                self.draw_line_aa(tail_x - nx, tail_y - ny, col_x - nx, col_y - ny, lw, rgb, alpha);

                // 斜切平头笔尖
                let tip_ax = cx - 0.27 * u;
                let tip_ay = cy + 0.18 * u;
                let tip_bx = cx - 0.17 * u;
                let tip_by = cy + 0.29 * u;
                self.draw_line_aa(col_x + nx, col_y + ny, tip_ax, tip_ay, lw * 0.92, rgb, alpha);
                self.draw_line_aa(col_x - nx, col_y - ny, tip_bx, tip_by, lw * 0.92, rgb, alpha);
                self.draw_line_aa(tip_ax, tip_ay, tip_bx, tip_by, lw * 0.92, rgb, alpha);

                // 底部荧光标线
                self.draw_line_aa(cx - 0.34 * u, cy + 0.35 * u, cx + 0.02 * u, cy + 0.35 * u, lw, rgb, alpha);
            }
            SnipIcon::Mosaic => {
                let outer_lw = (lw * 0.85).max(1.2);
                self.stroke_rrect(cx - 0.37 * u, cy - 0.33 * u, 0.74 * u, 0.66 * u, 0.09 * u, outer_lw, rgb, alpha);
                let gx = cx - 0.27 * u;
                let gy = cy - 0.23 * u;
                let cw = 0.18 * u;
                let ch = 0.155 * u;
                for row in 0..3 {
                    for col in 0..3 {
                        if (row + col) % 2 == 0 {
                            self.fill_rrect(
                                gx + col as f32 * cw,
                                gy + row as f32 * ch,
                                cw,
                                ch,
                                0.0,
                                rgb,
                                alpha * 0.92,
                            );
                        }
                    }
                }
            }
            SnipIcon::Text => {
                // 简洁现代衬线 T
                self.draw_line_aa(cx - 0.28 * u, cy - 0.28 * u, cx + 0.28 * u, cy - 0.28 * u, lw * 1.05, rgb, alpha);
                self.draw_line_aa(cx - 0.28 * u, cy - 0.28 * u, cx - 0.28 * u, cy - 0.17 * u, lw * 0.95, rgb, alpha);
                self.draw_line_aa(cx + 0.28 * u, cy - 0.28 * u, cx + 0.28 * u, cy - 0.17 * u, lw * 0.95, rgb, alpha);
                self.draw_line_aa(cx, cy - 0.28 * u, cx, cy + 0.30 * u, lw * 1.05, rgb, alpha);
                self.draw_line_aa(cx - 0.14 * u, cy + 0.30 * u, cx + 0.14 * u, cy + 0.30 * u, lw * 0.95, rgb, alpha);
            }
            SnipIcon::Eraser => {
                let d = 0.70710677_f32;
                let hw = 0.145 * u;
                let nx = -d * hw;
                let ny = -d * hw;
                let p0x = cx + 0.18 * u;
                let p0y = cy - 0.21 * u;
                let p1x = cx - 0.18 * u;
                let p1y = cy + 0.15 * u;
                let mx = (p0x + p1x) * 0.5;
                let my = (p0y + p1y) * 0.5;

                self.draw_line_aa(p0x + nx, p0y + ny, p0x - nx, p0y - ny, lw, rgb, alpha);
                self.draw_line_aa(p1x + nx, p1y + ny, p1x - nx, p1y - ny, lw, rgb, alpha);
                self.draw_line_aa(p0x + nx, p0y + ny, p1x + nx, p1y + ny, lw, rgb, alpha);
                self.draw_line_aa(p0x - nx, p0y - ny, p1x - nx, p1y - ny, lw, rgb, alpha);
                self.draw_line_aa(mx + nx, my + ny, mx - nx, my - ny, lw * 0.88, rgb, alpha);
                // 底部擦除基线
                self.draw_line_aa(cx - 0.10 * u, cy + 0.32 * u, cx + 0.29 * u, cy + 0.32 * u, lw, rgb, alpha);
            }
            SnipIcon::Undo => {
                let r = 0.21 * u;
                let arc_cx = cx + 0.10 * u;
                let arc_cy = cy + 0.06 * u;
                self.stroke_arc(arc_cx, arc_cy, r, -pi * 0.5, pi * 0.5, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.26 * u, arc_cy - r, arc_cx, arc_cy - r, lw, rgb, alpha);
                self.draw_line_aa(arc_cx, arc_cy + r, cx - 0.12 * u, arc_cy + r, lw, rgb, alpha);
                // 向左 V 型箭头
                self.draw_line_aa(cx - 0.13 * u, arc_cy - r - 0.14 * u, cx - 0.28 * u, arc_cy - r, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.28 * u, arc_cy - r, cx - 0.13 * u, arc_cy - r + 0.14 * u, lw, rgb, alpha);
            }
            SnipIcon::Redo => {
                let r = 0.21 * u;
                let arc_cx = cx - 0.10 * u;
                let arc_cy = cy + 0.06 * u;
                self.stroke_arc(arc_cx, arc_cy, r, pi * 0.5, pi * 1.5, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.26 * u, arc_cy - r, arc_cx, arc_cy - r, lw, rgb, alpha);
                self.draw_line_aa(arc_cx, arc_cy + r, cx + 0.12 * u, arc_cy + r, lw, rgb, alpha);
                // 向右 V 型箭头
                self.draw_line_aa(cx + 0.13 * u, arc_cy - r - 0.14 * u, cx + 0.28 * u, arc_cy - r, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.28 * u, arc_cy - r, cx + 0.13 * u, arc_cy - r + 0.14 * u, lw, rgb, alpha);
            }
            SnipIcon::Cancel => {
                self.draw_line_aa(cx - 0.25 * u, cy - 0.25 * u, cx + 0.25 * u, cy + 0.25 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.25 * u, cy - 0.25 * u, cx - 0.25 * u, cy + 0.25 * u, lw, rgb, alpha);
            }
            SnipIcon::Pin => {
                // 45° 斜放图钉
                self.draw_line_aa(cx + 0.07 * u, cy - 0.33 * u, cx + 0.33 * u, cy - 0.07 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.13 * u, cy - 0.27 * u, cx - 0.02 * u, cy - 0.08 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.27 * u, cy - 0.13 * u, cx + 0.08 * u, cy + 0.02 * u, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.18 * u, cy - 0.14 * u, cx + 0.14 * u, cy + 0.18 * u, lw * 1.05, rgb, alpha);
                self.draw_line_aa(cx - 0.02 * u, cy + 0.02 * u, cx - 0.32 * u, cy + 0.32 * u, lw, rgb, alpha);
            }
            SnipIcon::Share => {
                // 纸飞机 paperplane
                let nose_x = cx + 0.33 * u;
                let nose_y = cy - 0.33 * u;
                let left_x = cx - 0.34 * u;
                let left_y = cy - 0.05 * u;
                let right_x = cx + 0.05 * u;
                let right_y = cy + 0.34 * u;
                let fold_x = cx - 0.04 * u;
                let fold_y = cy + 0.04 * u;
                self.draw_line_aa(left_x, left_y, nose_x, nose_y, lw, rgb, alpha);
                self.draw_line_aa(right_x, right_y, nose_x, nose_y, lw, rgb, alpha);
                self.draw_line_aa(left_x, left_y, fold_x, fold_y, lw, rgb, alpha);
                self.draw_line_aa(fold_x, fold_y, right_x, right_y, lw, rgb, alpha);
                self.draw_line_aa(fold_x, fold_y, nose_x, nose_y, lw * 0.85, rgb, alpha);
            }
            SnipIcon::Save => {
                // 底部 U 型托盘 + 中央向下箭头
                self.draw_line_aa(cx - 0.31 * u, cy + 0.05 * u, cx - 0.31 * u, cy + 0.31 * u, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.31 * u, cy + 0.31 * u, cx + 0.31 * u, cy + 0.31 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.31 * u, cy + 0.31 * u, cx + 0.31 * u, cy + 0.05 * u, lw, rgb, alpha);
                self.draw_line_aa(cx, cy - 0.33 * u, cx, cy + 0.12 * u, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.16 * u, cy - 0.04 * u, cx, cy + 0.13 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.16 * u, cy - 0.04 * u, cx, cy + 0.13 * u, lw, rgb, alpha);
            }
            SnipIcon::Copy => {
                // 前景文档 + 背景左上错位文档 (doc.on.doc)
                self.stroke_rrect(cx - 0.11 * u, cy - 0.12 * u, 0.43 * u, 0.47 * u, 0.08 * u, lw, rgb, alpha);
                let cr = 0.08 * u;
                self.stroke_arc(cx - 0.24 * u, cy - 0.25 * u, cr, pi, pi * 1.5, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.24 * u, cy - 0.33 * u, cx + 0.09 * u, cy - 0.33 * u, lw, rgb, alpha);
                self.draw_line_aa(cx + 0.09 * u, cy - 0.33 * u, cx + 0.09 * u, cy - 0.20 * u, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.32 * u, cy - 0.25 * u, cx - 0.32 * u, cy + 0.14 * u, lw, rgb, alpha);
                self.draw_line_aa(cx - 0.32 * u, cy + 0.14 * u, cx - 0.20 * u, cy + 0.14 * u, lw, rgb, alpha);
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SnipIcon {
    Rect,
    Ellipse,
    Arrow,
    Line,
    Pen,
    Highlighter,
    Mosaic,
    Text,
    Eraser,
    Undo,
    Redo,
    Cancel,
    Pin,
    Share,
    Save,
    Copy,
}
