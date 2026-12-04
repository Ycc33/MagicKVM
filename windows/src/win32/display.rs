use std::sync::Mutex;
use windows_sys::Win32::Foundation::{BOOL, HWND, LPARAM, POINT, RECT};
use windows_sys::Win32::Graphics::Gdi::{
    EnumDisplayMonitors, GetMonitorInfoW, MonitorFromPoint, HDC, HMONITOR, MONITORINFO,
    MONITOR_DEFAULTTOPRIMARY,
};
use windows_sys::Win32::UI::HiDpi::{
    GetDpiForSystem, GetDpiForWindow, SetProcessDpiAwareness, SetProcessDpiAwarenessContext,
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, PROCESS_PER_MONITOR_DPI_AWARE,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, SM_CXSCREEN, SM_CXVIRTUALSCREEN, SM_CYSCREEN, SM_CYVIRTUALSCREEN,
    SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
};

use crate::protocol::{ScreenBounds, ScreenEdge};

pub fn init_per_monitor_dpi() {
    unsafe {
        if SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) == 0 {
            let _ = SetProcessDpiAwareness(PROCESS_PER_MONITOR_DPI_AWARE);
        }
    }
}

pub fn system_dpi() -> u32 {
    let dpi = unsafe { GetDpiForSystem() };
    if dpi >= 96 { dpi } else { 96 }
}

pub fn window_dpi(hwnd: HWND) -> u32 {
    if !hwnd.is_null() {
        let dpi = unsafe { GetDpiForWindow(hwnd) };
        if dpi >= 96 {
            return dpi;
        }
    }
    system_dpi()
}

pub struct DisplayGeometry {
    bounds: Mutex<BoundsSnapshot>,
}

#[derive(Clone)]
struct BoundsSnapshot {
    virtual_bounds: ScreenBounds,
    primary_bounds: ScreenBounds,
    monitors: Vec<ScreenBounds>,
}

impl DisplayGeometry {
    pub fn new() -> Self {
        let g = Self {
            bounds: Mutex::new(query_bounds()),
        };
        g
    }

    pub fn refresh(&self) {
        let next = query_bounds();
        *self.bounds.lock().unwrap() = next;
    }

    pub fn virtual_bounds(&self) -> ScreenBounds {
        self.bounds.lock().unwrap().virtual_bounds
    }

    pub fn primary_bounds(&self) -> ScreenBounds {
        self.bounds.lock().unwrap().primary_bounds
    }

    pub fn safe_hide_cursor_point(
        &self,
        preferred_y: f64,
        avoid_edge: ScreenEdge,
        avoid_edges_mask: u8,
    ) -> (i32, i32) {
        let snap = self.bounds.lock().unwrap();
        compute_safe_hide_point_with_mask(
            &snap.monitors,
            snap.primary_bounds,
            preferred_y,
            avoid_edge,
            avoid_edges_mask,
        )
    }

    pub fn clamp_to_virtual(&self, x: f64, y: f64) -> (f64, f64) {
        let b = self.virtual_bounds();
        (
            x.clamp(b.min_x(), (b.max_x() - 1.0).max(b.min_x())),
            y.clamp(b.min_y(), (b.max_y() - 1.0).max(b.min_y())),
        )
    }

    /// 转换为 SendInput(MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK) 所需的 [0, 65535] 坐标
    pub fn to_virtual_desktop_abs(&self, x: f64, y: f64) -> (i32, i32) {
        let b = self.virtual_bounds();
        let w = b.width.max(1.0);
        let h = b.height.max(1.0);
        let nx = (((x - b.x) + 0.5) * 65535.0 / w).clamp(0.0, 65535.0);
        let ny = (((y - b.y) + 0.5) * 65535.0 / h).clamp(0.0, 65535.0);
        (nx.round() as i32, ny.round() as i32)
    }
}

fn query_bounds() -> BoundsSnapshot {
    unsafe {
        let vx = GetSystemMetrics(SM_XVIRTUALSCREEN) as f64;
        let vy = GetSystemMetrics(SM_YVIRTUALSCREEN) as f64;
        let vw = GetSystemMetrics(SM_CXVIRTUALSCREEN) as f64;
        let vh = GetSystemMetrics(SM_CYVIRTUALSCREEN) as f64;

        let mut primary = ScreenBounds {
            x: 0.0,
            y: 0.0,
            width: GetSystemMetrics(SM_CXSCREEN).max(1) as f64,
            height: GetSystemMetrics(SM_CYSCREEN).max(1) as f64,
        };

        let hmon = MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY);
        if !hmon.is_null() {
            let mut mi = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                rcMonitor: RECT {
                    left: 0,
                    top: 0,
                    right: 0,
                    bottom: 0,
                },
                rcWork: RECT {
                    left: 0,
                    top: 0,
                    right: 0,
                    bottom: 0,
                },
                dwFlags: 0,
            };
            if GetMonitorInfoW(hmon, &mut mi) != 0 {
                primary = ScreenBounds {
                    x: mi.rcMonitor.left as f64,
                    y: mi.rcMonitor.top as f64,
                    width: (mi.rcMonitor.right - mi.rcMonitor.left).max(1) as f64,
                    height: (mi.rcMonitor.bottom - mi.rcMonitor.top).max(1) as f64,
                };
            }
        }

        let mut monitors: Vec<ScreenBounds> = Vec::new();
        let mon_ptr = &mut monitors as *mut Vec<ScreenBounds> as LPARAM;
        unsafe extern "system" fn collect_monitors_proc(
            _hmon: HMONITOR,
            _hdc: HDC,
            rect: *mut RECT,
            data: LPARAM,
        ) -> BOOL {
            if !rect.is_null() && data != 0 {
                let r = &*rect;
                let w = (r.right - r.left) as f64;
                let h = (r.bottom - r.top) as f64;
                if w > 0.0 && h > 0.0 {
                    let list = &mut *(data as *mut Vec<ScreenBounds>);
                    list.push(ScreenBounds {
                        x: r.left as f64,
                        y: r.top as f64,
                        width: w,
                        height: h,
                    });
                }
            }
            1
        }
        let _ = EnumDisplayMonitors(
            std::ptr::null_mut(),
            std::ptr::null(),
            Some(collect_monitors_proc),
            mon_ptr,
        );
        if monitors.is_empty() {
            monitors.push(primary);
        }

        // 若 SM_CXVIRTUALSCREEN 为 0（异常情况）则枚举显示器汇总
        let virtual_bounds = if vw > 0.0 && vh > 0.0 {
            ScreenBounds {
                x: vx,
                y: vy,
                width: vw,
                height: vh,
            }
        } else {
            let mut acc = monitors[0];
            for b in &monitors[1..] {
                let min_x = acc.x.min(b.x);
                let min_y = acc.y.min(b.y);
                let max_x = acc.max_x().max(b.max_x());
                let max_y = acc.max_y().max(b.max_y());
                acc.x = min_x;
                acc.y = min_y;
                acc.width = (max_x - min_x).max(1.0);
                acc.height = (max_y - min_y).max(1.0);
            }
            acc
        };

        BoundsSnapshot {
            virtual_bounds,
            primary_bounds: primary,
            monitors,
        }
    }
}

/// 根据真实显示器矩形选择安全的从机隐藏光标坐标，避免多屏异形拼接时落入虚拟外接矩形死角或误触对端边缘
pub fn compute_safe_hide_point(
    monitors: &[ScreenBounds],
    primary: ScreenBounds,
    preferred_y: f64,
    avoid_edge: ScreenEdge,
) -> (i32, i32) {
    compute_safe_hide_point_with_mask(
        monitors,
        primary,
        preferred_y,
        avoid_edge,
        avoid_edge.bit_mask(),
    )
}

/// 在多设备布局下避开所有活跃对端边缘（`avoid_edges_mask | avoid_edge`）选择安全的从机光标停靠点
pub fn compute_safe_hide_point_with_mask(
    monitors: &[ScreenBounds],
    primary: ScreenBounds,
    preferred_y: f64,
    avoid_edge: ScreenEdge,
    avoid_edges_mask: u8,
) -> (i32, i32) {
    let blocked = avoid_edges_mask | avoid_edge.bit_mask();
    let target_edge = if (blocked & ScreenEdge::Right.bit_mask()) == 0 {
        ScreenEdge::Right
    } else if (blocked & ScreenEdge::Left.bit_mask()) == 0 {
        ScreenEdge::Left
    } else if (blocked & ScreenEdge::Bottom.bit_mask()) == 0 {
        ScreenEdge::Bottom
    } else if (blocked & ScreenEdge::Top.bit_mask()) == 0 {
        ScreenEdge::Top
    } else if avoid_edge == ScreenEdge::Right {
        ScreenEdge::Left
    } else {
        ScreenEdge::Right
    };

    let list: &[ScreenBounds] = if monitors.is_empty() {
        std::slice::from_ref(&primary)
    } else {
        monitors
    };

    match target_edge {
        ScreenEdge::Right => {
            let chosen = *list
                .iter()
                .max_by(|a, b| {
                    a.max_x().total_cmp(&b.max_x()).then_with(|| {
                        (b.mid_y() - preferred_y)
                            .abs()
                            .total_cmp(&(a.mid_y() - preferred_y).abs())
                    })
                })
                .unwrap();
            let hide_x = (chosen.max_x() - 1.0).round() as i32;
            let hide_y = if chosen.height > 128.0 {
                preferred_y.clamp(chosen.min_y() + 64.0, chosen.max_y() - 64.0)
            } else {
                chosen.mid_y()
            };
            (hide_x, hide_y.round() as i32)
        }
        ScreenEdge::Left => {
            let chosen = *list
                .iter()
                .min_by(|a, b| {
                    a.min_x().total_cmp(&b.min_x()).then_with(|| {
                        (a.mid_y() - preferred_y)
                            .abs()
                            .total_cmp(&(b.mid_y() - preferred_y).abs())
                    })
                })
                .unwrap();
            let hide_x = chosen.min_x().round() as i32;
            let hide_y = if chosen.height > 128.0 {
                preferred_y.clamp(chosen.min_y() + 64.0, chosen.max_y() - 64.0)
            } else {
                chosen.mid_y()
            };
            (hide_x, hide_y.round() as i32)
        }
        ScreenEdge::Bottom => {
            let chosen = *list
                .iter()
                .max_by(|a, b| a.max_y().total_cmp(&b.max_y()))
                .unwrap();
            let hide_x = if chosen.width > 128.0 {
                chosen.mid_x().clamp(chosen.min_x() + 64.0, chosen.max_x() - 64.0)
            } else {
                chosen.mid_x()
            };
            let hide_y = (chosen.max_y() - 1.0).round() as i32;
            (hide_x.round() as i32, hide_y)
        }
        ScreenEdge::Top => {
            let chosen = *list
                .iter()
                .min_by(|a, b| a.min_y().total_cmp(&b.min_y()))
                .unwrap();
            let hide_x = if chosen.width > 128.0 {
                chosen.mid_x().clamp(chosen.min_x() + 64.0, chosen.max_x() - 64.0)
            } else {
                chosen.mid_x()
            };
            let hide_y = chosen.min_y().round() as i32;
            (hide_x.round() as i32, hide_y)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{compute_safe_hide_point, compute_safe_hide_point_with_mask};
    use crate::protocol::{ScreenBounds, ScreenEdge};

    #[test]
    fn single_monitor_avoids_active_edge() {
        let primary = ScreenBounds {
            x: 0.0,
            y: 0.0,
            width: 2160.0,
            height: 1440.0,
        };
        assert_eq!(
            compute_safe_hide_point(&[primary], primary, 700.0, ScreenEdge::Left),
            (2159, 700)
        );
        assert_eq!(
            compute_safe_hide_point(&[primary], primary, 700.0, ScreenEdge::Right),
            (0, 700)
        );
    }

    #[test]
    fn asymmetric_dual_monitors_clamp_inside_target_monitor_not_dead_zone() {
        let primary = ScreenBounds {
            x: 0.0,
            y: 0.0,
            width: 1920.0,
            height: 1080.0,
        };
        let secondary = ScreenBounds {
            x: 1920.0,
            y: 0.0,
            width: 1920.0,
            height: 720.0,
        };
        // 若按虚拟外接矩形 3840x1080 计算会落在死角 (3839, 1000)；修正后应严格钳制在副屏 [64, 656] 内
        let (hx, hy) = compute_safe_hide_point(&[primary, secondary], primary, 1000.0, ScreenEdge::Left);
        assert_eq!(hx, 3839);
        assert_eq!(hy, 656);
    }

    #[test]
    fn middle_machine_with_left_and_right_peers_parks_on_bottom_edge() {
        let primary = ScreenBounds {
            x: 0.0,
            y: 0.0,
            width: 1920.0,
            height: 1080.0,
        };
        let mask = ScreenEdge::Left.bit_mask() | ScreenEdge::Right.bit_mask();
        let (hx, hy) =
            compute_safe_hide_point_with_mask(&[primary], primary, 500.0, ScreenEdge::Left, mask);
        assert_eq!((hx, hy), (960, 1079));
    }
}
