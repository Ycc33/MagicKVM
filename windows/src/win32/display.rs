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

use crate::protocol::ScreenBounds;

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

#[derive(Clone, Copy)]
struct BoundsSnapshot {
    virtual_bounds: ScreenBounds,
    primary_bounds: ScreenBounds,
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

        // 若 SM_CXVIRTUALSCREEN 为 0（异常情况）则枚举显示器汇总
        let virtual_bounds = if vw > 0.0 && vh > 0.0 {
            ScreenBounds {
                x: vx,
                y: vy,
                width: vw,
                height: vh,
            }
        } else {
            let mut acc = primary;
            let acc_ptr = &mut acc as *mut ScreenBounds as LPARAM;
            unsafe extern "system" fn enum_proc(
                _hmon: HMONITOR,
                _hdc: HDC,
                rect: *mut RECT,
                data: LPARAM,
            ) -> BOOL {
                if !rect.is_null() && data != 0 {
                    let r = &*rect;
                    let b = &mut *(data as *mut ScreenBounds);
                    let min_x = b.x.min(r.left as f64);
                    let min_y = b.y.min(r.top as f64);
                    let max_x = b.max_x().max(r.right as f64);
                    let max_y = b.max_y().max(r.bottom as f64);
                    b.x = min_x;
                    b.y = min_y;
                    b.width = (max_x - min_x).max(1.0);
                    b.height = (max_y - min_y).max(1.0);
                }
                1
            }
            let _ = EnumDisplayMonitors(std::ptr::null_mut(), std::ptr::null(), Some(enum_proc), acc_ptr);
            acc
        };

        BoundsSnapshot {
            virtual_bounds,
            primary_bounds: primary,
        }
    }
}
