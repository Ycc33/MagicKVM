use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use windows_sys::core::{GUID, HRESULT};
use windows_sys::Win32::Foundation::{
    E_INVALIDARG, E_NOINTERFACE, E_NOTIMPL, E_OUTOFMEMORY, E_POINTER, GlobalFree, HGLOBAL, HWND,
    LPARAM, LRESULT, POINT, RECT, S_FALSE, S_OK, WPARAM,
};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, BitBlt, CreateCompatibleDC, CreateDIBSection, CreateFontW, DeleteDC, DeleteObject,
    EndPaint, GdiFlush, GetMonitorInfoW, InvalidateRect, MonitorFromPoint, SelectObject, SetBkMode,
    SetTextColor, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CLEARTYPE_QUALITY, DIB_RGB_COLORS,
    DT_END_ELLIPSIS, DT_LEFT, DT_NOPREFIX, DT_RIGHT, DT_SINGLELINE, DT_VCENTER, HFONT, HGDIOBJ,
    MONITORINFO, MONITOR_DEFAULTTONEAREST, PAINTSTRUCT, SRCCOPY, TRANSPARENT,
};
use windows_sys::Win32::System::Com::{FORMATETC, STGMEDIUM, TYMED_HGLOBAL};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::System::Ole::{
    DoDragDrop, OleInitialize, OleUninitialize, CF_HDROP, DROPEFFECT_COPY, DROPEFFECT_NONE,
};
use windows_sys::Win32::UI::Controls::WM_MOUSELEAVE;
use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    ReleaseCapture, SetCapture, TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT,
};
use windows_sys::Win32::UI::Shell::{ShellExecuteW, DROPFILES};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, GetClientRect, GetMessageW,
    GetWindowLongPtrW, GetWindowLongW, GetWindowRect, PostThreadMessageW, RegisterClassW,
    SetLayeredWindowAttributes, SetWindowLongPtrW, SetWindowLongW, SetWindowPos, ShowWindow,
    TranslateMessage, GWL_EXSTYLE, HWND_TOPMOST, LWA_ALPHA, MSG, SWP_FRAMECHANGED, SWP_NOACTIVATE,
    SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER, SW_HIDE, SW_SHOWNOACTIVATE, SW_SHOWNORMAL, WM_APP,
    WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE, WM_MOUSEWHEEL, WM_PAINT, WM_QUIT,
    WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT,
    WS_POPUP,
};

use crate::canvas_ui::{PixelCanvas, SnipIcon};

const DRAGDROP_S_DROP: HRESULT = 0x0004_0100;
const DRAGDROP_S_CANCEL: HRESULT = 0x0004_0101;
const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x0004_0102;
const DV_E_FORMATETC: HRESULT = -2147221404; // 0x80040064
const OLE_E_ADVISENOTSUPPORTED: HRESULT = -2147221501; // 0x80040003
const MK_LBUTTON: u32 = 0x0001;
const DVASPECT_CONTENT: u32 = 1;
const DATADIR_GET: u32 = 1;

const MAX_VISIBLE_ROWS: usize = 6;

const WM_APP_RELAY_UPDATE_HUD: u32 = WM_APP + 81;
const WM_APP_RELAY_SHOW_READY: u32 = WM_APP + 83;
const WM_APP_RELAY_CANCEL: u32 = WM_APP + 84;
const WM_APP_RELAY_REFRESH_LAYOUT: u32 = WM_APP + 85;

const IID_IUNKNOWN: GUID = GUID {
    data1: 0x0000_0000,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

const IID_IDATAOBJECT: GUID = GUID {
    data1: 0x0000_010E,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

const IID_IDROPSOURCE: GUID = GUID {
    data1: 0x0000_0121,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

const IID_IENUMFORMATETC: GUID = GUID {
    data1: 0x0000_0103,
    data2: 0x0000,
    data3: 0x0000,
    data4: [0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46],
};

fn guid_eq(a: &GUID, b: &GUID) -> bool {
    a.data1 == b.data1 && a.data2 == b.data2 && a.data3 == b.data3 && a.data4 == b.data4
}

// MARK: - COM IEnumFORMATETC

#[repr(C)]
struct IEnumFormatEtcVtbl {
    query_interface: unsafe extern "system" fn(*mut FormatEtcEnum, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut FormatEtcEnum) -> u32,
    release: unsafe extern "system" fn(*mut FormatEtcEnum) -> u32,
    next: unsafe extern "system" fn(*mut FormatEtcEnum, u32, *mut FORMATETC, *mut u32) -> HRESULT,
    skip: unsafe extern "system" fn(*mut FormatEtcEnum, u32) -> HRESULT,
    reset: unsafe extern "system" fn(*mut FormatEtcEnum) -> HRESULT,
    clone: unsafe extern "system" fn(*mut FormatEtcEnum, *mut *mut FormatEtcEnum) -> HRESULT,
}

#[repr(C)]
struct FormatEtcEnum {
    vtbl: *const IEnumFormatEtcVtbl,
    ref_count: AtomicU32,
    index: Mutex<usize>,
}

static FORMAT_ETC_ENUM_VTBL: IEnumFormatEtcVtbl = IEnumFormatEtcVtbl {
    query_interface: enum_qi,
    add_ref: enum_add_ref,
    release: enum_release,
    next: enum_next,
    skip: enum_skip,
    reset: enum_reset,
    clone: enum_clone,
};

unsafe extern "system" fn enum_qi(
    this: *mut FormatEtcEnum,
    riid: *const GUID,
    ppv: *mut *mut c_void,
) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    let g = &*riid;
    if guid_eq(g, &IID_IUNKNOWN) || guid_eq(g, &IID_IENUMFORMATETC) {
        *ppv = this as *mut c_void;
        enum_add_ref(this);
        S_OK
    } else {
        *ppv = std::ptr::null_mut();
        E_NOINTERFACE
    }
}

unsafe extern "system" fn enum_add_ref(this: *mut FormatEtcEnum) -> u32 {
    (*this).ref_count.fetch_add(1, Ordering::Relaxed) + 1
}

unsafe extern "system" fn enum_release(this: *mut FormatEtcEnum) -> u32 {
    let prev = (*this).ref_count.fetch_sub(1, Ordering::Release);
    if prev == 1 {
        std::sync::atomic::fence(Ordering::Acquire);
        drop(Box::from_raw(this));
    }
    prev - 1
}

unsafe extern "system" fn enum_next(
    this: *mut FormatEtcEnum,
    celt: u32,
    rgelt: *mut FORMATETC,
    pcelt_fetched: *mut u32,
) -> HRESULT {
    if rgelt.is_null() {
        return E_INVALIDARG;
    }
    let mut idx = (*this).index.lock().unwrap();
    if *idx == 0 && celt >= 1 {
        *rgelt = FORMATETC {
            cfFormat: CF_HDROP,
            ptd: std::ptr::null_mut(),
            dwAspect: DVASPECT_CONTENT,
            lindex: -1,
            tymed: TYMED_HGLOBAL as u32,
        };
        *idx = 1;
        if !pcelt_fetched.is_null() {
            *pcelt_fetched = 1;
        }
        if celt == 1 {
            S_OK
        } else {
            S_FALSE
        }
    } else {
        if !pcelt_fetched.is_null() {
            *pcelt_fetched = 0;
        }
        S_FALSE
    }
}

unsafe extern "system" fn enum_skip(this: *mut FormatEtcEnum, celt: u32) -> HRESULT {
    let mut idx = (*this).index.lock().unwrap();
    if *idx == 0 && celt == 0 {
        S_OK
    } else if *idx == 0 && celt == 1 {
        *idx = 1;
        S_OK
    } else {
        *idx = 1;
        S_FALSE
    }
}

unsafe extern "system" fn enum_reset(this: *mut FormatEtcEnum) -> HRESULT {
    *(*this).index.lock().unwrap() = 0;
    S_OK
}

unsafe extern "system" fn enum_clone(this: *mut FormatEtcEnum, pp: *mut *mut FormatEtcEnum) -> HRESULT {
    if pp.is_null() {
        return E_POINTER;
    }
    let cur = *(*this).index.lock().unwrap();
    let cloned = Box::new(FormatEtcEnum {
        vtbl: &FORMAT_ETC_ENUM_VTBL,
        ref_count: AtomicU32::new(1),
        index: Mutex::new(cur),
    });
    *pp = Box::into_raw(cloned);
    S_OK
}

// MARK: - COM IDataObject

#[repr(C)]
struct IDataObjectVtbl {
    query_interface: unsafe extern "system" fn(*mut FileDataObject, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut FileDataObject) -> u32,
    release: unsafe extern "system" fn(*mut FileDataObject) -> u32,
    get_data: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC, *mut STGMEDIUM) -> HRESULT,
    get_data_here: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC, *mut STGMEDIUM) -> HRESULT,
    query_get_data: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC) -> HRESULT,
    get_canonical_format_etc: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC, *mut FORMATETC) -> HRESULT,
    set_data: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC, *const STGMEDIUM, i32) -> HRESULT,
    enum_format_etc: unsafe extern "system" fn(*mut FileDataObject, u32, *mut *mut FormatEtcEnum) -> HRESULT,
    d_advise: unsafe extern "system" fn(*mut FileDataObject, *const FORMATETC, u32, *mut c_void, *mut u32) -> HRESULT,
    d_unadvise: unsafe extern "system" fn(*mut FileDataObject, u32) -> HRESULT,
    enum_d_advise: unsafe extern "system" fn(*mut FileDataObject, *mut *mut c_void) -> HRESULT,
}

#[repr(C)]
struct FileDataObject {
    vtbl: *const IDataObjectVtbl,
    ref_count: AtomicU32,
    paths: Vec<PathBuf>,
}

static FILE_DATA_OBJECT_VTBL: IDataObjectVtbl = IDataObjectVtbl {
    query_interface: do_qi,
    add_ref: do_add_ref,
    release: do_release,
    get_data: do_get_data,
    get_data_here: do_get_data_here,
    query_get_data: do_query_get_data,
    get_canonical_format_etc: do_get_canonical,
    set_data: do_set_data,
    enum_format_etc: do_enum_format_etc,
    d_advise: do_d_advise,
    d_unadvise: do_d_unadvise,
    enum_d_advise: do_enum_d_advise,
};

fn is_hdrop_format(fmt: &FORMATETC) -> bool {
    fmt.cfFormat == CF_HDROP
        && (fmt.dwAspect & DVASPECT_CONTENT) != 0
        && (fmt.tymed & TYMED_HGLOBAL as u32) != 0
}

unsafe fn build_hdrop_hglobal(paths: &[PathBuf]) -> Option<HGLOBAL> {
    if paths.is_empty() {
        return None;
    }
    let header_size = std::mem::size_of::<DROPFILES>();
    let mut wide_paths: Vec<u16> = Vec::new();
    for p in paths {
        wide_paths.extend(p.as_os_str().encode_wide());
        wide_paths.push(0);
    }
    wide_paths.push(0);
    let total_bytes = header_size + wide_paths.len() * 2;
    let hmem = GlobalAlloc(GMEM_MOVEABLE, total_bytes);
    if hmem.is_null() {
        return None;
    }
    let ptr = GlobalLock(hmem) as *mut u8;
    if ptr.is_null() {
        let _ = GlobalFree(hmem);
        return None;
    }
    let df = DROPFILES {
        pFiles: header_size as u32,
        pt: POINT { x: 0, y: 0 },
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
    Some(hmem)
}

unsafe extern "system" fn do_qi(this: *mut FileDataObject, riid: *const GUID, ppv: *mut *mut c_void) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    let g = &*riid;
    if guid_eq(g, &IID_IUNKNOWN) || guid_eq(g, &IID_IDATAOBJECT) {
        *ppv = this as *mut c_void;
        do_add_ref(this);
        S_OK
    } else {
        *ppv = std::ptr::null_mut();
        E_NOINTERFACE
    }
}

unsafe extern "system" fn do_add_ref(this: *mut FileDataObject) -> u32 {
    (*this).ref_count.fetch_add(1, Ordering::Relaxed) + 1
}

unsafe extern "system" fn do_release(this: *mut FileDataObject) -> u32 {
    let prev = (*this).ref_count.fetch_sub(1, Ordering::Release);
    if prev == 1 {
        std::sync::atomic::fence(Ordering::Acquire);
        drop(Box::from_raw(this));
    }
    prev - 1
}

unsafe extern "system" fn do_get_data(
    this: *mut FileDataObject,
    pformatetc: *const FORMATETC,
    pmedium: *mut STGMEDIUM,
) -> HRESULT {
    if pformatetc.is_null() || pmedium.is_null() {
        return E_INVALIDARG;
    }
    if !is_hdrop_format(&*pformatetc) {
        return DV_E_FORMATETC;
    }
    let Some(hmem) = build_hdrop_hglobal(&(*this).paths) else {
        return E_OUTOFMEMORY;
    };
    (*pmedium).tymed = TYMED_HGLOBAL as u32;
    (*pmedium).u.hGlobal = hmem;
    (*pmedium).pUnkForRelease = std::ptr::null_mut();
    S_OK
}

unsafe extern "system" fn do_get_data_here(
    _this: *mut FileDataObject,
    _pformatetc: *const FORMATETC,
    _pmedium: *mut STGMEDIUM,
) -> HRESULT {
    E_NOTIMPL
}

unsafe extern "system" fn do_query_get_data(
    _this: *mut FileDataObject,
    pformatetc: *const FORMATETC,
) -> HRESULT {
    if pformatetc.is_null() {
        return E_INVALIDARG;
    }
    if is_hdrop_format(&*pformatetc) {
        S_OK
    } else {
        DV_E_FORMATETC
    }
}

unsafe extern "system" fn do_get_canonical(
    _this: *mut FileDataObject,
    _pformatect_in: *const FORMATETC,
    pformatetc_out: *mut FORMATETC,
) -> HRESULT {
    if !pformatetc_out.is_null() {
        (*pformatetc_out).ptd = std::ptr::null_mut();
    }
    0x0004_0130 // DATA_S_SAMEFORMATETC
}

unsafe extern "system" fn do_set_data(
    _this: *mut FileDataObject,
    _pformatetc: *const FORMATETC,
    _pmedium: *const STGMEDIUM,
    _f_release: i32,
) -> HRESULT {
    E_NOTIMPL
}

unsafe extern "system" fn do_enum_format_etc(
    _this: *mut FileDataObject,
    dw_direction: u32,
    ppenum: *mut *mut FormatEtcEnum,
) -> HRESULT {
    if ppenum.is_null() {
        return E_POINTER;
    }
    if dw_direction != DATADIR_GET {
        *ppenum = std::ptr::null_mut();
        return E_NOTIMPL;
    }
    let e = Box::new(FormatEtcEnum {
        vtbl: &FORMAT_ETC_ENUM_VTBL,
        ref_count: AtomicU32::new(1),
        index: Mutex::new(0),
    });
    *ppenum = Box::into_raw(e);
    S_OK
}

unsafe extern "system" fn do_d_advise(
    _this: *mut FileDataObject,
    _pformatetc: *const FORMATETC,
    _advf: u32,
    _padv_sink: *mut c_void,
    _pdw_connection: *mut u32,
) -> HRESULT {
    OLE_E_ADVISENOTSUPPORTED
}

unsafe extern "system" fn do_d_unadvise(_this: *mut FileDataObject, _dw_connection: u32) -> HRESULT {
    OLE_E_ADVISENOTSUPPORTED
}

unsafe extern "system" fn do_enum_d_advise(_this: *mut FileDataObject, _ppenum: *mut *mut c_void) -> HRESULT {
    OLE_E_ADVISENOTSUPPORTED
}

// MARK: - COM IDropSource

#[repr(C)]
struct IDropSourceVtbl {
    query_interface: unsafe extern "system" fn(*mut RelayDropSource, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut RelayDropSource) -> u32,
    release: unsafe extern "system" fn(*mut RelayDropSource) -> u32,
    query_continue_drag: unsafe extern "system" fn(*mut RelayDropSource, i32, u32) -> HRESULT,
    give_feedback: unsafe extern "system" fn(*mut RelayDropSource, u32) -> HRESULT,
}

#[repr(C)]
struct RelayDropSource {
    vtbl: *const IDropSourceVtbl,
    ref_count: AtomicU32,
}

static RELAY_DROP_SOURCE_VTBL: IDropSourceVtbl = IDropSourceVtbl {
    query_interface: ds_qi,
    add_ref: ds_add_ref,
    release: ds_release,
    query_continue_drag: ds_query_continue,
    give_feedback: ds_give_feedback,
};

unsafe extern "system" fn ds_qi(this: *mut RelayDropSource, riid: *const GUID, ppv: *mut *mut c_void) -> HRESULT {
    if ppv.is_null() {
        return E_POINTER;
    }
    let g = &*riid;
    if guid_eq(g, &IID_IUNKNOWN) || guid_eq(g, &IID_IDROPSOURCE) {
        *ppv = this as *mut c_void;
        ds_add_ref(this);
        S_OK
    } else {
        *ppv = std::ptr::null_mut();
        E_NOINTERFACE
    }
}

unsafe extern "system" fn ds_add_ref(this: *mut RelayDropSource) -> u32 {
    (*this).ref_count.fetch_add(1, Ordering::Relaxed) + 1
}

unsafe extern "system" fn ds_release(this: *mut RelayDropSource) -> u32 {
    let prev = (*this).ref_count.fetch_sub(1, Ordering::Release);
    if prev == 1 {
        std::sync::atomic::fence(Ordering::Acquire);
        drop(Box::from_raw(this));
    }
    prev - 1
}

unsafe extern "system" fn ds_query_continue(
    _this: *mut RelayDropSource,
    f_escape_pressed: i32,
    grf_key_state: u32,
) -> HRESULT {
    if f_escape_pressed != 0 {
        DRAGDROP_S_CANCEL
    } else if (grf_key_state & MK_LBUTTON) == 0 {
        DRAGDROP_S_DROP
    } else {
        S_OK
    }
}

unsafe extern "system" fn ds_give_feedback(_this: *mut RelayDropSource, _dw_effect: u32) -> HRESULT {
    DRAGDROP_S_USEDEFAULTCURSORS
}

// MARK: - STA DragRelayManager

pub trait DragRelayObserver: Send + Sync {
    fn on_files_ready_for_clipboard(&self, paths: Vec<PathBuf>);
    fn on_shelf_drag_started(&self);
    fn on_native_drag_ended(&self, paths: Vec<PathBuf>);
}

#[derive(Clone)]
struct ShelfItem {
    path: PathBuf,
    name: String,
    size_text: String,
    size_bytes: u64,
    is_dir: bool,
}

impl ShelfItem {
    fn from_path(path: PathBuf) -> Self {
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .map(str::to_string)
            .unwrap_or_else(|| path.to_string_lossy().into_owned());
        let meta = std::fs::metadata(&path).ok();
        let is_dir = meta.as_ref().map(|m| m.is_dir()).unwrap_or(false);
        let size_bytes = if is_dir {
            0
        } else {
            meta.as_ref().map(|m| m.len()).unwrap_or(0)
        };
        let size_text = if is_dir {
            "文件夹".to_string()
        } else {
            format_byte_size(size_bytes)
        };
        Self {
            path,
            name,
            size_text,
            size_bytes,
            is_dir,
        }
    }
}

#[derive(Clone)]
enum RelayPhase {
    Idle,
    Receiving {
        batch_id: String,
        total_bytes: u64,
        completed_bytes: u64,
        is_local_physical_hold: bool,
    },
    Ready {
        batch_id: String,
        items: Vec<ShelfItem>,
    },
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DragTarget {
    All,
    Single(usize),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HeaderBtn {
    Reveal,
    Close,
}

struct RelayInner {
    phase: RelayPhase,
    cursor_x: i32,
    cursor_y: i32,
    dpi_scale: f32,
    title_text: String,
    subtitle_text: String,
    progress_fraction: f64,
    is_ready: bool,
    items: Vec<ShelfItem>,
    scroll_offset: usize,
    hovered_row: Option<usize>,
    hovered_row_close: Option<usize>,
    hovered_header_btn: Option<HeaderBtn>,
    mouse_tracked: bool,
    sta_tid: u32,
    drag_down_pos: Option<(i32, i32)>,
    drag_target: Option<DragTarget>,
}

pub fn compute_shelf_size(is_ready: bool, item_count: usize, scale: f32) -> (i32, i32) {
    let s = scale.clamp(1.0, 2.5);
    if !is_ready || item_count <= 1 {
        ((288.0 * s).round() as i32, (68.0 * s).round() as i32)
    } else {
        let visible = item_count.min(MAX_VISIBLE_ROWS);
        let header_h = (44.0 * s).round() as i32;
        let row_h = (40.0 * s).round() as i32;
        let pad_b = (8.0 * s).round() as i32;
        ((296.0 * s).round() as i32, header_h + (visible as i32) * row_h + pad_b)
    }
}

pub struct DragRelayManager {
    inner: Arc<Mutex<RelayInner>>,
    observer: Arc<dyn DragRelayObserver>,
    hud_update_pending: AtomicBool,
    shutting_down: AtomicBool,
}

impl DragRelayManager {
    pub fn start(observer: Arc<dyn DragRelayObserver>) -> Arc<Self> {
        let dpi = unsafe { GetDpiForSystem() };
        let dpi_scale = ((dpi as f32) / 96.0).clamp(1.0, 2.5);
        let inner = Arc::new(Mutex::new(RelayInner {
            phase: RelayPhase::Idle,
            cursor_x: 0,
            cursor_y: 0,
            dpi_scale,
            title_text: String::new(),
            subtitle_text: String::new(),
            progress_fraction: 0.0,
            is_ready: false,
            items: Vec::new(),
            scroll_offset: 0,
            hovered_row: None,
            hovered_row_close: None,
            hovered_header_btn: None,
            mouse_tracked: false,
            sta_tid: 0,
            drag_down_pos: None,
            drag_target: None,
        }));
        let mgr = Arc::new(Self {
            inner: Arc::clone(&inner),
            observer: Arc::clone(&observer),
            hud_update_pending: AtomicBool::new(false),
            shutting_down: AtomicBool::new(false),
        });
        let mgr_thread = Arc::clone(&mgr);
        let _ = thread::Builder::new()
            .name("magickvm-drag-relay-sta".into())
            .spawn(move || {
                mgr_thread.sta_thread_main();
            });
        mgr
    }

    pub fn shutdown(&self) {
        self.shutting_down.store(true, Ordering::SeqCst);
        let tid = self.inner.lock().unwrap().sta_tid;
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, 0, 0);
            }
        }
    }

    pub fn is_waiting_local_physical_release(&self) -> bool {
        let st = self.inner.lock().unwrap();
        matches!(
            st.phase,
            RelayPhase::Receiving {
                is_local_physical_hold: true,
                ..
            }
        )
    }

    pub fn begin_receiving(
        &self,
        batch_id: String,
        top_level_names: &[String],
        total_bytes: u64,
        x: i32,
        y: i32,
        is_local_physical_hold: bool,
    ) {
        let title = format_title(top_level_names);
        let subtitle = format_receiving_subtitle(0, total_bytes);
        let tid = {
            let mut st = self.inner.lock().unwrap();
            st.phase = RelayPhase::Receiving {
                batch_id,
                total_bytes,
                completed_bytes: 0,
                is_local_physical_hold,
            };
            st.cursor_x = x;
            st.cursor_y = y;
            st.title_text = title;
            st.subtitle_text = subtitle;
            st.progress_fraction = 0.0;
            st.is_ready = false;
            st.items.clear();
            st.scroll_offset = 0;
            st.hovered_row = None;
            st.hovered_row_close = None;
            st.hovered_header_btn = None;
            st.drag_down_pos = None;
            st.drag_target = None;
            st.sta_tid
        };
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_UPDATE_HUD, 0, 0);
            }
        }
    }

    pub fn update_cursor(&self, x: i32, y: i32) {
        let (tid, should_update) = {
            let mut st = self.inner.lock().unwrap();
            let moved = (x - st.cursor_x).abs() >= 2 || (y - st.cursor_y).abs() >= 2;
            st.cursor_x = x;
            st.cursor_y = y;
            let show = moved && matches!(st.phase, RelayPhase::Receiving { .. });
            (st.sta_tid, show)
        };
        if should_update && tid != 0 && !self.hud_update_pending.swap(true, Ordering::AcqRel) {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_UPDATE_HUD, 0, 0);
            }
        }
    }

    pub fn update_progress(&self, batch_id: &str, completed_bytes: u64, total_bytes: u64) {
        let (tid, should_update) = {
            let mut st = self.inner.lock().unwrap();
            let tid = st.sta_tid;
            if let RelayPhase::Receiving {
                batch_id: ref cur_id,
                total_bytes: ref mut tot,
                completed_bytes: ref mut comp,
                ..
            } = st.phase
            {
                if cur_id == batch_id {
                    if total_bytes > 0 {
                        *tot = total_bytes;
                    }
                    *comp = completed_bytes;
                    let frac = if *tot > 0 {
                        (*comp as f64 / *tot as f64).clamp(0.0, 1.0)
                    } else {
                        0.0
                    };
                    let subtitle = format_receiving_subtitle(*comp, *tot);
                    st.subtitle_text = subtitle;
                    st.progress_fraction = frac;
                    (tid, true)
                } else {
                    (tid, false)
                }
            } else {
                (tid, false)
            }
        };
        if should_update && tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_UPDATE_HUD, 0, 0);
            }
        }
    }

    pub fn complete_transfer(&self, batch_id: &str, paths: Vec<PathBuf>) {
        let (tid, ready_paths) = {
            let mut st = self.inner.lock().unwrap();
            let tid = st.sta_tid;
            match &st.phase {
                RelayPhase::Receiving {
                    batch_id: cur_id,
                    total_bytes,
                    ..
                } if cur_id == batch_id => {
                    if paths.is_empty() {
                        st.phase = RelayPhase::Idle;
                        st.is_ready = false;
                        st.items.clear();
                        (tid, None)
                    } else {
                        let items: Vec<ShelfItem> = paths.iter().cloned().map(ShelfItem::from_path).collect();
                        let actual_bytes: u64 = items.iter().map(|i| i.size_bytes).sum();
                        let display_bytes = if actual_bytes > 0 { actual_bytes } else { *total_bytes };
                        refresh_ready_texts(&mut st, &items, display_bytes);
                        st.phase = RelayPhase::Ready {
                            batch_id: batch_id.to_string(),
                            items: items.clone(),
                        };
                        st.items = items;
                        st.progress_fraction = 1.0;
                        st.is_ready = true;
                        st.scroll_offset = 0;
                        st.hovered_row = None;
                        st.hovered_row_close = None;
                        st.hovered_header_btn = None;
                        st.drag_down_pos = None;
                        st.drag_target = None;
                        (tid, Some(paths))
                    }
                }
                _ => (tid, None),
            }
        };

        if let Some(p) = ready_paths {
            self.observer.on_files_ready_for_clipboard(p);
            if tid != 0 {
                unsafe {
                    let _ = PostThreadMessageW(tid, WM_APP_RELAY_SHOW_READY, 0, 0);
                }
            }
        } else if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_CANCEL, 0, 0);
            }
        }
    }

    pub fn fail_transfer(&self, batch_id: &str) {
        self.cancel(Some(batch_id));
    }

    pub fn handle_button_released(&self) {
        let mut st = self.inner.lock().unwrap();
        if let RelayPhase::Receiving {
            is_local_physical_hold,
            ..
        } = &mut st.phase
        {
            *is_local_physical_hold = false;
        }
    }

    pub fn cancel_if_receiving(&self) {
        let tid = {
            let mut st = self.inner.lock().unwrap();
            if matches!(st.phase, RelayPhase::Receiving { .. }) {
                st.phase = RelayPhase::Idle;
                st.is_ready = false;
                st.items.clear();
                st.sta_tid
            } else {
                0
            }
        };
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_CANCEL, 0, 0);
            }
        }
    }

    pub fn cancel(&self, batch_id: Option<&str>) {
        let tid = {
            let mut st = self.inner.lock().unwrap();
            if let Some(target_id) = batch_id {
                let matches = match &st.phase {
                    RelayPhase::Receiving { batch_id: cur, .. }
                    | RelayPhase::Ready { batch_id: cur, .. } => cur == target_id,
                    _ => false,
                };
                if !matches {
                    return;
                }
            }
            st.phase = RelayPhase::Idle;
            st.is_ready = false;
            st.items.clear();
            st.scroll_offset = 0;
            st.hovered_row = None;
            st.hovered_row_close = None;
            st.hovered_header_btn = None;
            st.drag_down_pos = None;
            st.drag_target = None;
            st.sta_tid
        };
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_CANCEL, 0, 0);
            }
        }
    }

    fn remove_item_at(&self, idx: usize) {
        let (tid, became_empty) = {
            let mut st = self.inner.lock().unwrap();
            if idx >= st.items.len() {
                return;
            }
            st.items.remove(idx);
            st.hovered_row = None;
            st.hovered_row_close = None;
            if st.items.is_empty() {
                st.phase = RelayPhase::Idle;
                st.is_ready = false;
                st.scroll_offset = 0;
                (st.sta_tid, true)
            } else {
                let max_off = st.items.len().saturating_sub(MAX_VISIBLE_ROWS);
                st.scroll_offset = st.scroll_offset.min(max_off);
                let items_clone = st.items.clone();
                let bytes: u64 = items_clone.iter().map(|i| i.size_bytes).sum();
                refresh_ready_texts(&mut st, &items_clone, bytes);
                if let RelayPhase::Ready { ref mut items, .. } = st.phase {
                    *items = items_clone;
                }
                (st.sta_tid, false)
            }
        };
        if tid != 0 {
            unsafe {
                let msg = if became_empty {
                    WM_APP_RELAY_CANCEL
                } else {
                    WM_APP_RELAY_REFRESH_LAYOUT
                };
                let _ = PostThreadMessageW(tid, msg, 0, 0);
            }
        }
    }

    fn sta_thread_main(self: Arc<Self>) {
        unsafe {
            let _ = OleInitialize(std::ptr::null());
            let tid = windows_sys::Win32::System::Threading::GetCurrentThreadId();
            self.inner.lock().unwrap().sta_tid = tid;

            let hmod = GetModuleHandleW(std::ptr::null());
            let shelf_hwnd = create_shelf_window(hmod, Arc::clone(&self));

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                match msg.message {
                    WM_APP_RELAY_UPDATE_HUD => {
                        self.hud_update_pending.store(false, Ordering::Release);
                        if !shelf_hwnd.is_null() {
                            let (cx, cy, s) = {
                                let st = self.inner.lock().unwrap();
                                (st.cursor_x, st.cursor_y, st.dpi_scale)
                            };
                            let (w, h) = compute_shelf_size(false, 1, s);
                            set_shelf_transparent(shelf_hwnd, true);
                            let (px, py) = clamp_shelf_pos(cx + 18, cy + 18, w, h);
                            let _ = SetWindowPos(shelf_hwnd, HWND_TOPMOST, px, py, w, h, SWP_NOACTIVATE);
                            let _ = InvalidateRect(shelf_hwnd, std::ptr::null(), 0);
                            let _ = ShowWindow(shelf_hwnd, SW_SHOWNOACTIVATE);
                        }
                        continue;
                    }
                    WM_APP_RELAY_SHOW_READY => {
                        if !shelf_hwnd.is_null() {
                            let (cx, cy, count, s) = {
                                let st = self.inner.lock().unwrap();
                                (st.cursor_x, st.cursor_y, st.items.len(), st.dpi_scale)
                            };
                            let (w, h) = compute_shelf_size(true, count, s);
                            set_shelf_transparent(shelf_hwnd, false);
                            let (px, py) = clamp_shelf_pos(cx + 14, cy + 14, w, h);
                            let _ = SetWindowPos(shelf_hwnd, HWND_TOPMOST, px, py, w, h, SWP_NOACTIVATE);
                            let _ = InvalidateRect(shelf_hwnd, std::ptr::null(), 0);
                            let _ = ShowWindow(shelf_hwnd, SW_SHOWNOACTIVATE);
                        }
                        continue;
                    }
                    WM_APP_RELAY_REFRESH_LAYOUT => {
                        if !shelf_hwnd.is_null() {
                            let (count, s) = {
                                let st = self.inner.lock().unwrap();
                                (st.items.len(), st.dpi_scale)
                            };
                            if count == 0 {
                                let _ = ShowWindow(shelf_hwnd, SW_HIDE);
                            } else {
                                let mut cur_rc: RECT = std::mem::zeroed();
                                let _ = GetWindowRect(shelf_hwnd, &mut cur_rc);
                                let (w, h) = compute_shelf_size(true, count, s);
                                let (px, py) = clamp_shelf_pos(cur_rc.left, cur_rc.top, w, h);
                                let _ = SetWindowPos(shelf_hwnd, HWND_TOPMOST, px, py, w, h, SWP_NOACTIVATE);
                                let _ = InvalidateRect(shelf_hwnd, std::ptr::null(), 0);
                            }
                        }
                        continue;
                    }
                    WM_APP_RELAY_CANCEL => {
                        if !shelf_hwnd.is_null() {
                            let _ = ShowWindow(shelf_hwnd, SW_HIDE);
                        }
                        continue;
                    }
                    _ => {}
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            OleUninitialize();
        }
    }

    fn execute_shelf_ole_drag(&self, shelf_hwnd: HWND, target: DragTarget) {
        let paths: Vec<PathBuf> = {
            let st = self.inner.lock().unwrap();
            if !st.is_ready {
                Vec::new()
            } else {
                match target {
                    DragTarget::All => st.items.iter().map(|i| i.path.clone()).collect(),
                    DragTarget::Single(idx) => st.items.get(idx).map(|i| vec![i.path.clone()]).unwrap_or_default(),
                }
            }
        };
        if paths.is_empty() {
            return;
        }
        self.observer.on_shelf_drag_started();

        unsafe {
            let data_obj = Box::into_raw(Box::new(FileDataObject {
                vtbl: &FILE_DATA_OBJECT_VTBL,
                ref_count: AtomicU32::new(1),
                paths: paths.clone(),
            }));
            let drop_src = Box::into_raw(Box::new(RelayDropSource {
                vtbl: &RELAY_DROP_SOURCE_VTBL,
                ref_count: AtomicU32::new(1),
            }));

            let mut effect: u32 = DROPEFFECT_NONE;
            let hr = DoDragDrop(
                data_obj as *mut c_void,
                drop_src as *mut c_void,
                DROPEFFECT_COPY,
                &mut effect,
            );
            crate::diagnostics::info(
                "drag.relay",
                &format!(
                    "Windows 随手浮卡 DoDragDrop 结束: hr=0x{hr:08X} effect={effect} count={}",
                    paths.len()
                ),
            );

            do_release(data_obj);
            ds_release(drop_src);

            if hr == DRAGDROP_S_DROP && effect != DROPEFFECT_NONE {
                match target {
                    DragTarget::All => {
                        {
                            let mut st = self.inner.lock().unwrap();
                            st.phase = RelayPhase::Idle;
                            st.is_ready = false;
                            st.items.clear();
                        }
                        let _ = ShowWindow(shelf_hwnd, SW_HIDE);
                    }
                    DragTarget::Single(idx) => {
                        self.remove_item_at(idx);
                    }
                }
                self.observer.on_native_drag_ended(paths);
            }
        }
    }
}

fn refresh_ready_texts(st: &mut RelayInner, items: &[ShelfItem], display_bytes: u64) {
    if items.len() <= 1 {
        st.title_text = items
            .first()
            .map(|i| i.name.clone())
            .unwrap_or_else(|| "接力文件".to_string());
        st.subtitle_text = format!("{} · 拖走使用 · Ctrl+V", format_byte_size(display_bytes));
    } else {
        st.title_text = format!("已收到 {} 项 · {}", items.len(), format_byte_size(display_bytes));
        st.subtitle_text = "拖此处全选 · 按行单拖 · Ctrl+V".to_string();
    }
}

unsafe fn open_explorer_selecting(path: &Path) {
    let op: Vec<u16> = "open\0".encode_utf16().collect();
    let exe: Vec<u16> = "explorer.exe\0".encode_utf16().collect();
    let arg_str = format!("/select,\"{}\"", path.to_string_lossy());
    let mut arg: Vec<u16> = arg_str.encode_utf16().collect();
    arg.push(0);
    let _ = ShellExecuteW(
        std::ptr::null_mut(),
        op.as_ptr(),
        exe.as_ptr(),
        arg.as_ptr(),
        std::ptr::null(),
        SW_SHOWNORMAL,
    );
}

unsafe fn set_shelf_transparent(hwnd: HWND, transparent: bool) {
    let cur = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32;
    let next = if transparent {
        cur | WS_EX_TRANSPARENT
    } else {
        cur & !WS_EX_TRANSPARENT
    };
    if next != cur {
        SetWindowLongW(hwnd, GWL_EXSTYLE, next as i32);
        let _ = SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
        );
    }
}

unsafe fn clamp_shelf_pos(x: i32, y: i32, w: i32, h: i32) -> (i32, i32) {
    let pt = POINT { x, y };
    let hmon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    let mut mi: MONITORINFO = std::mem::zeroed();
    mi.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
    if GetMonitorInfoW(hmon, &mut mi) != 0 {
        let wa: RECT = mi.rcWork;
        let margin = 16;
        let min_x = wa.left + margin;
        let max_x = (wa.right - w - margin).max(min_x);
        let min_y = wa.top + margin;
        let max_y = (wa.bottom - h - margin).max(min_y);
        return (x.clamp(min_x, max_x), y.clamp(min_y, max_y));
    }
    (x, y)
}

#[inline]
fn pt_in_rect(rc: RECT, x: i32, y: i32) -> bool {
    x >= rc.left && x < rc.right && y >= rc.top && y < rc.bottom
}

fn header_button_rects(w: i32, is_list: bool, s: f32) -> (RECT, RECT) {
    let btn_sz = (22.0 * s).round() as i32;
    let cy = if is_list {
        (44.0 * s).round() as i32 / 2
    } else {
        (68.0 * s).round() as i32 / 2
    };
    let close_r = w - (10.0 * s).round() as i32;
    let close_l = close_r - btn_sz;
    let top = cy - btn_sz / 2;
    let close_rc = RECT { left: close_l, top, right: close_r, bottom: top + btn_sz };

    let rev_r = close_l - (4.0 * s).round() as i32;
    let rev_l = rev_r - btn_sz;
    let rev_rc = RECT { left: rev_l, top, right: rev_r, bottom: top + btn_sz };
    (rev_rc, close_rc)
}

fn row_rects(w: i32, vis_idx: usize, s: f32) -> (RECT, RECT) {
    let header_h = (44.0 * s).round() as i32;
    let row_h = (40.0 * s).round() as i32;
    let top = header_h + 1 + (vis_idx as i32) * row_h;
    let row_rc = RECT { left: 0, top, right: w, bottom: top + row_h };
    let rm_sz = (18.0 * s).round() as i32;
    let rm_r = w - (10.0 * s).round() as i32;
    let rm_t = top + (row_h - rm_sz) / 2;
    let rm_rc = RECT { left: rm_r - rm_sz, top: rm_t, right: rm_r, bottom: rm_t + rm_sz };
    (row_rc, rm_rc)
}

unsafe fn create_shelf_window(
    hmod: windows_sys::Win32::Foundation::HMODULE,
    mgr: Arc<DragRelayManager>,
) -> HWND {
    let cls_name: Vec<u16> = "MagicKVMDragRelayShelfWnd\0".encode_utf16().collect();
    let ptr = Arc::into_raw(mgr) as isize;

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let user_ptr = GetWindowLongPtrW(hwnd, -21) as *const DragRelayManager;
        match msg {
            WM_LBUTTONDOWN if !user_ptr.is_null() => {
                let mgr = &*user_ptr;
                let x = (lparam as i16) as i32;
                let y = ((lparam >> 16) as i16) as i32;
                let mut rc: RECT = std::mem::zeroed();
                let _ = GetClientRect(hwnd, &mut rc);
                let w = rc.right - rc.left;

                enum ClickOutcome {
                    None,
                    CloseAll,
                    Reveal(PathBuf),
                    RemoveRow(usize),
                    BeginDrag,
                }

                let outcome = {
                    let mut st = mgr.inner.lock().unwrap();
                    if !st.is_ready {
                        ClickOutcome::None
                    } else {
                        let s = st.dpi_scale;
                        let is_list = st.items.len() >= 2;
                        let (rev_rc, close_rc) = header_button_rects(w, is_list, s);
                        if pt_in_rect(close_rc, x, y) {
                            ClickOutcome::CloseAll
                        } else if pt_in_rect(rev_rc, x, y) {
                            if let Some(first) = st.items.first() {
                                ClickOutcome::Reveal(first.path.clone())
                            } else {
                                ClickOutcome::None
                            }
                        } else if !is_list {
                            st.drag_down_pos = Some((x, y));
                            st.drag_target = Some(DragTarget::All);
                            ClickOutcome::BeginDrag
                        } else {
                            let header_h = (44.0 * s).round() as i32;
                            if y < header_h {
                                st.drag_down_pos = Some((x, y));
                                st.drag_target = Some(DragTarget::All);
                                ClickOutcome::BeginDrag
                            } else {
                                let mut found = ClickOutcome::None;
                                let vis_count = st.items.len().saturating_sub(st.scroll_offset).min(MAX_VISIBLE_ROWS);
                                for vis_idx in 0..vis_count {
                                    let (row_rc, rm_rc) = row_rects(w, vis_idx, s);
                                    let actual_idx = st.scroll_offset + vis_idx;
                                    if pt_in_rect(rm_rc, x, y) {
                                        found = ClickOutcome::RemoveRow(actual_idx);
                                        break;
                                    } else if pt_in_rect(row_rc, x, y) {
                                        st.drag_down_pos = Some((x, y));
                                        st.drag_target = Some(DragTarget::Single(actual_idx));
                                        found = ClickOutcome::BeginDrag;
                                        break;
                                    }
                                }
                                found
                            }
                        }
                    }
                };

                match outcome {
                    ClickOutcome::CloseAll => mgr.cancel(None),
                    ClickOutcome::Reveal(p) => open_explorer_selecting(&p),
                    ClickOutcome::RemoveRow(idx) => mgr.remove_item_at(idx),
                    ClickOutcome::BeginDrag => {
                        SetCapture(hwnd);
                    }
                    ClickOutcome::None => {}
                }
                return 0;
            }
            WM_MOUSEMOVE if !user_ptr.is_null() => {
                let mgr = &*user_ptr;
                let x = (lparam as i16) as i32;
                let y = ((lparam >> 16) as i16) as i32;
                let mut rc: RECT = std::mem::zeroed();
                let _ = GetClientRect(hwnd, &mut rc);
                let w = rc.right - rc.left;

                let (drag_to_start, need_repaint, need_track) = {
                    let mut st = mgr.inner.lock().unwrap();
                    let need_track = !st.mouse_tracked;
                    st.mouse_tracked = true;

                    if let (Some((ox, oy)), Some(target)) = (st.drag_down_pos, st.drag_target) {
                        if ((x - ox).abs() >= 4 || (y - oy).abs() >= 4) && st.is_ready {
                            st.drag_down_pos = None;
                            st.drag_target = None;
                            (Some(target), false, need_track)
                        } else {
                            (None, false, need_track)
                        }
                    } else if st.is_ready {
                        let s = st.dpi_scale;
                        let is_list = st.items.len() >= 2;
                        let (rev_rc, close_rc) = header_button_rects(w, is_list, s);
                        let new_hbtn = if pt_in_rect(close_rc, x, y) {
                            Some(HeaderBtn::Close)
                        } else if pt_in_rect(rev_rc, x, y) {
                            Some(HeaderBtn::Reveal)
                        } else {
                            None
                        };
                        let mut new_row = None;
                        let mut new_row_close = None;
                        if is_list && new_hbtn.is_none() {
                            let vis_count = st.items.len().saturating_sub(st.scroll_offset).min(MAX_VISIBLE_ROWS);
                            for vis_idx in 0..vis_count {
                                let (row_rc, rm_rc) = row_rects(w, vis_idx, s);
                                if pt_in_rect(row_rc, x, y) {
                                    let actual = st.scroll_offset + vis_idx;
                                    new_row = Some(actual);
                                    if pt_in_rect(rm_rc, x, y) {
                                        new_row_close = Some(actual);
                                    }
                                    break;
                                }
                            }
                        }
                        let changed = new_hbtn != st.hovered_header_btn
                            || new_row != st.hovered_row
                            || new_row_close != st.hovered_row_close;
                        st.hovered_header_btn = new_hbtn;
                        st.hovered_row = new_row;
                        st.hovered_row_close = new_row_close;
                        (None, changed, need_track)
                    } else {
                        (None, false, need_track)
                    }
                };

                if need_track {
                    let mut tme = TRACKMOUSEEVENT {
                        cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                        dwFlags: TME_LEAVE,
                        hwndTrack: hwnd,
                        dwHoverTime: 0,
                    };
                    let _ = TrackMouseEvent(&mut tme);
                }

                if let Some(target) = drag_to_start {
                    let _ = ReleaseCapture();
                    mgr.execute_shelf_ole_drag(hwnd, target);
                } else if need_repaint {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
                return 0;
            }
            WM_MOUSELEAVE if !user_ptr.is_null() => {
                let mgr = &*user_ptr;
                let mut st = mgr.inner.lock().unwrap();
                st.mouse_tracked = false;
                let had_hover = st.hovered_row.is_some()
                    || st.hovered_row_close.is_some()
                    || st.hovered_header_btn.is_some();
                st.hovered_row = None;
                st.hovered_row_close = None;
                st.hovered_header_btn = None;
                drop(st);
                if had_hover {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
                return 0;
            }
            WM_MOUSEWHEEL if !user_ptr.is_null() => {
                let mgr = &*user_ptr;
                let delta = ((wparam >> 16) as i16) as i32;
                let changed = {
                    let mut st = mgr.inner.lock().unwrap();
                    if st.items.len() > MAX_VISIBLE_ROWS {
                        let max_off = st.items.len() - MAX_VISIBLE_ROWS;
                        let next = if delta > 0 {
                            st.scroll_offset.saturating_sub(1)
                        } else {
                            (st.scroll_offset + 1).min(max_off)
                        };
                        let c = next != st.scroll_offset;
                        st.scroll_offset = next;
                        c
                    } else {
                        false
                    }
                };
                if changed {
                    let _ = InvalidateRect(hwnd, std::ptr::null(), 0);
                }
                return 0;
            }
            WM_LBUTTONUP if !user_ptr.is_null() => {
                let mgr = &*user_ptr;
                let mut st = mgr.inner.lock().unwrap();
                st.drag_down_pos = None;
                st.drag_target = None;
                drop(st);
                let _ = ReleaseCapture();
                return 0;
            }
            WM_PAINT => {
                paint_shelf(hwnd, user_ptr);
                return 0;
            }
            _ => {}
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    let wc = WNDCLASSW {
        style: 0,
        lpfnWndProc: Some(wnd_proc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: hmod,
        hIcon: std::ptr::null_mut(),
        hCursor: std::ptr::null_mut(),
        hbrBackground: std::ptr::null_mut(),
        lpszMenuName: std::ptr::null(),
        lpszClassName: cls_name.as_ptr(),
    };
    RegisterClassW(&wc);

    let (init_w, init_h) = compute_shelf_size(false, 1, 1.0);
    let hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
        cls_name.as_ptr(),
        cls_name.as_ptr(),
        WS_POPUP,
        0,
        0,
        init_w,
        init_h,
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        hmod,
        std::ptr::null(),
    );
    if !hwnd.is_null() {
        SetWindowLongPtrW(hwnd, -21, ptr);
        let _ = SetLayeredWindowAttributes(hwnd, 0, 245, LWA_ALPHA);
    } else {
        drop(Arc::from_raw(ptr as *const DragRelayManager));
    }
    hwnd
}

unsafe fn paint_shelf(hwnd: HWND, user_ptr: *const DragRelayManager) {
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let hdc = BeginPaint(hwnd, &mut ps);
    let mut rc: RECT = std::mem::zeroed();
    let _ = GetClientRect(hwnd, &mut rc);
    let w = (rc.right - rc.left).max(1);
    let h = (rc.bottom - rc.top).max(1);

    let snapshot = if !user_ptr.is_null() {
        let st = (&*user_ptr).inner.lock().unwrap();
        Some((
            st.dpi_scale,
            st.title_text.clone(),
            st.subtitle_text.clone(),
            st.progress_fraction,
            st.is_ready,
            st.items.clone(),
            st.scroll_offset,
            st.hovered_row,
            st.hovered_row_close,
            st.hovered_header_btn,
        ))
    } else {
        None
    };

    let Some((s, title, subtitle, frac, is_ready, items, scroll_offset, hovered_row, hovered_row_close, hovered_hbtn)) = snapshot else {
        EndPaint(hwnd, &mut ps);
        return;
    };

    let mem_dc = CreateCompatibleDC(hdc);
    let mut bmi: BITMAPINFO = std::mem::zeroed();
    bmi.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h;
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    let mut dib_bits: *mut c_void = std::ptr::null_mut();
    let mem_bm = CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut dib_bits, std::ptr::null_mut(), 0);
    if mem_bm.is_null() || dib_bits.is_null() {
        DeleteDC(mem_dc);
        EndPaint(hwnd, &mut ps);
        return;
    }
    let old_bm = SelectObject(mem_dc, mem_bm as HGDIOBJ);

    let mut canvas = PixelCanvas::new(w, h);
    canvas.clear(0x1E2128);
    canvas.fill_rrect(0.0, 0.0, w as f32, h as f32, 12.0 * s, 0x242832, 1.0);
    canvas.stroke_rrect(0.5, 0.5, w as f32 - 1.0, h as f32 - 1.0, 12.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.20);

    let is_list = is_ready && items.len() >= 2;
    let (rev_rc, close_rc) = header_button_rects(w, is_list, s);

    if !is_list {
        // 紧凑单卡模式（接收中 或 单文件就绪）
        let badge_x = 12.0 * s;
        let badge_y = (h as f32 - 38.0 * s) * 0.5;
        let badge_sz = 38.0 * s;
        let badge_bg = if is_ready { 0x2080F7 } else { 0x353A46 };
        canvas.fill_rrect(badge_x, badge_y, badge_sz, badge_sz, 9.0 * s, badge_bg, if is_ready { 0.22 } else { 1.0 });
        if is_ready {
            let is_dir = items.first().map(|i| i.is_dir).unwrap_or(false);
            draw_file_or_folder_icon(&mut canvas, badge_x + badge_sz * 0.5, badge_y + badge_sz * 0.5, 22.0 * s, is_dir);
        } else {
            canvas.draw_snip_icon(SnipIcon::Save, badge_x + badge_sz * 0.5, badge_y + badge_sz * 0.5, 19.0 * s, 0x5CBDFF, 1.0);
        }

        if is_ready {
            draw_header_buttons(&mut canvas, rev_rc, close_rc, hovered_hbtn, s);
        } else {
            let bar_x = 12.0 * s;
            let bar_w = (w as f32 - 24.0 * s).max(1.0);
            let bar_y = h as f32 - 8.0 * s;
            let bar_h = (3.0 * s).max(2.0);
            canvas.fill_rrect(bar_x, bar_y, bar_w, bar_h, bar_h * 0.5, 0xFFFFFF, 0.14);
            let fill_w = bar_w * (frac.clamp(0.0, 1.0) as f32);
            if fill_w > 1.0 {
                canvas.fill_rrect(bar_x, bar_y, fill_w, bar_h, bar_h * 0.5, 0x2F84F6, 1.0);
            }
        }
    } else {
        // 多文件列表模式
        let header_h = (44.0 * s).round() as i32;
        // 顶部蓝色数量胶囊
        let pill_x = 12.0 * s;
        let pill_w = 24.0 * s;
        let pill_h = 20.0 * s;
        let pill_y = (header_h as f32 - pill_h) * 0.5;
        canvas.fill_rrect(pill_x, pill_y, pill_w, pill_h, pill_h * 0.5, 0x2F84F6, 1.0);
        draw_header_buttons(&mut canvas, rev_rc, close_rc, hovered_hbtn, s);
        canvas.draw_line_aa(10.0 * s, header_h as f32, w as f32 - 10.0 * s, header_h as f32, (1.0 * s).max(1.0), 0xFFFFFF, 0.12);

        let vis_count = items.len().saturating_sub(scroll_offset).min(MAX_VISIBLE_ROWS);
        for vis_idx in 0..vis_count {
            let actual_idx = scroll_offset + vis_idx;
            let item = &items[actual_idx];
            let (row_rc, rm_rc) = row_rects(w, vis_idx, s);

            if hovered_row == Some(actual_idx) {
                canvas.fill_rrect(
                    6.0 * s,
                    row_rc.top as f32 + 2.0 * s,
                    w as f32 - 12.0 * s,
                    (row_rc.bottom - row_rc.top) as f32 - 4.0 * s,
                    8.0 * s,
                    0xFFFFFF,
                    0.09,
                );
            }

            let icon_cx = 24.0 * s;
            let icon_cy = (row_rc.top + row_rc.bottom) as f32 * 0.5;
            draw_file_or_folder_icon(&mut canvas, icon_cx, icon_cy, 19.0 * s, item.is_dir);

            let is_rm_hover = hovered_row_close == Some(actual_idx);
            if is_rm_hover {
                canvas.fill_rrect(
                    rm_rc.left as f32,
                    rm_rc.top as f32,
                    (rm_rc.right - rm_rc.left) as f32,
                    (rm_rc.bottom - rm_rc.top) as f32,
                    5.0 * s,
                    0xFFFFFF,
                    0.16,
                );
            }
            let rm_alpha = if is_rm_hover {
                0.98
            } else if hovered_row == Some(actual_idx) {
                0.78
            } else {
                0.42
            };
            canvas.draw_snip_icon(
                SnipIcon::Cancel,
                (rm_rc.left + rm_rc.right) as f32 * 0.5,
                (rm_rc.top + rm_rc.bottom) as f32 * 0.5,
                10.5 * s,
                0xD1D5DB,
                rm_alpha,
            );
        }

        // 超出 6 行时在右侧边缘绘制滚动条指示器
        if items.len() > MAX_VISIBLE_ROWS {
            let track_top = header_h as f32 + 4.0 * s;
            let track_bot = h as f32 - 6.0 * s;
            let track_h = (track_bot - track_top).max(20.0);
            let thumb_h = (track_h * (MAX_VISIBLE_ROWS as f32 / items.len() as f32)).max(16.0 * s);
            let max_off = (items.len() - MAX_VISIBLE_ROWS) as f32;
            let ratio = if max_off > 0.0 { scroll_offset as f32 / max_off } else { 0.0 };
            let thumb_y = track_top + (track_h - thumb_h) * ratio;
            canvas.fill_rrect(w as f32 - 5.0 * s, thumb_y, 3.0 * s, thumb_h, 1.5 * s, 0xFFFFFF, 0.30);
        }
    }

    let total_bytes = (w as usize) * (h as usize) * 4;
    let dst_slice = std::slice::from_raw_parts_mut(dib_bits as *mut u8, total_bytes);
    if canvas.bgra.len() >= total_bytes {
        dst_slice.copy_from_slice(&canvas.bgra[..total_bytes]);
    }
    let _ = GdiFlush();

    SetBkMode(mem_dc, TRANSPARENT as i32);
    let font_name: Vec<u16> = "Microsoft YaHei UI\0".encode_utf16().collect();
    let title_font: HFONT = CreateFontW(
        -(12.5 * s).round() as i32,
        0,
        0,
        0,
        600,
        0,
        0,
        0,
        1,
        0,
        0,
        CLEARTYPE_QUALITY as u32,
        0,
        font_name.as_ptr(),
    );
    let sub_font: HFONT = CreateFontW(
        -(10.8 * s).round() as i32,
        0,
        0,
        0,
        400,
        0,
        0,
        0,
        1,
        0,
        0,
        CLEARTYPE_QUALITY as u32,
        0,
        font_name.as_ptr(),
    );

    if !is_list {
        let right_edge = if is_ready { rev_rc.left - (6.0 * s).round() as i32 } else { w - (12.0 * s).round() as i32 };
        let old_f = SelectObject(mem_dc, title_font as HGDIOBJ);
        SetTextColor(mem_dc, 0x00FA_F5_F2);
        let mut t_rc = RECT {
            left: (58.0 * s).round() as i32,
            top: (13.0 * s).round() as i32,
            right: right_edge,
            bottom: (33.0 * s).round() as i32,
        };
        crate::win32::draw_text_w_safe(mem_dc, &title, &mut t_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);

        SelectObject(mem_dc, sub_font as HGDIOBJ);
        SetTextColor(mem_dc, 0x00AF_A3_9C);
        let mut s_rc = RECT {
            left: (58.0 * s).round() as i32,
            top: (35.0 * s).round() as i32,
            right: right_edge,
            bottom: (53.0 * s).round() as i32,
        };
        crate::win32::draw_text_w_safe(mem_dc, &subtitle, &mut s_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        SelectObject(mem_dc, old_f);
    } else {
        let header_h = (44.0 * s).round() as i32;
        let old_f = SelectObject(mem_dc, title_font as HGDIOBJ);
        SetTextColor(mem_dc, 0x00FF_FF_FF);
        let mut badge_rc = RECT {
            left: (12.0 * s).round() as i32,
            top: 0,
            right: (36.0 * s).round() as i32,
            bottom: header_h,
        };
        crate::win32::draw_text_w_safe(
            mem_dc,
            &format!("{}", items.len()),
            &mut badge_rc,
            windows_sys::Win32::Graphics::Gdi::DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        );

        let right_edge = rev_rc.left - (6.0 * s).round() as i32;
        SetTextColor(mem_dc, 0x00FA_F5_F2);
        let mut ht_rc = RECT {
            left: (44.0 * s).round() as i32,
            top: (6.0 * s).round() as i32,
            right: right_edge,
            bottom: (24.0 * s).round() as i32,
        };
        crate::win32::draw_text_w_safe(mem_dc, &title, &mut ht_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);

        SelectObject(mem_dc, sub_font as HGDIOBJ);
        SetTextColor(mem_dc, 0x00AF_A3_9C);
        let mut hs_rc = RECT {
            left: (44.0 * s).round() as i32,
            top: (24.0 * s).round() as i32,
            right: right_edge,
            bottom: (39.0 * s).round() as i32,
        };
        crate::win32::draw_text_w_safe(mem_dc, &subtitle, &mut hs_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);

        // 渲染列表行文件名与大小
        let vis_count = items.len().saturating_sub(scroll_offset).min(MAX_VISIBLE_ROWS);
        let size_col_w = (54.0 * s).round() as i32;
        for vis_idx in 0..vis_count {
            let item = &items[scroll_offset + vis_idx];
            let (row_rc, rm_rc) = row_rects(w, vis_idx, s);

            SelectObject(mem_dc, sub_font as HGDIOBJ);
            SetTextColor(mem_dc, 0x00A6_9E_95);
            let mut sz_rc = RECT {
                left: rm_rc.left - size_col_w - (4.0 * s).round() as i32,
                top: row_rc.top,
                right: rm_rc.left - (4.0 * s).round() as i32,
                bottom: row_rc.bottom,
            };
            crate::win32::draw_text_w_safe(mem_dc, &item.size_text, &mut sz_rc, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);

            SelectObject(mem_dc, title_font as HGDIOBJ);
            SetTextColor(mem_dc, 0x00FA_F5_F2);
            let mut nm_rc = RECT {
                left: (40.0 * s).round() as i32,
                top: row_rc.top,
                right: sz_rc.left - (6.0 * s).round() as i32,
                bottom: row_rc.bottom,
            };
            crate::win32::draw_text_w_safe(mem_dc, &item.name, &mut nm_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        }

        SelectObject(mem_dc, old_f);
    }

    let _ = DeleteObject(title_font as HGDIOBJ);
    let _ = DeleteObject(sub_font as HGDIOBJ);

    let _ = GdiFlush();
    BitBlt(hdc, 0, 0, w, h, mem_dc, 0, 0, SRCCOPY);
    SelectObject(mem_dc, old_bm);
    let _ = DeleteObject(mem_bm as HGDIOBJ);
    DeleteDC(mem_dc);
    EndPaint(hwnd, &ps);
}

fn draw_header_buttons(
    canvas: &mut PixelCanvas,
    rev_rc: RECT,
    close_rc: RECT,
    hovered_hbtn: Option<HeaderBtn>,
    s: f32,
) {
    if hovered_hbtn == Some(HeaderBtn::Reveal) {
        canvas.fill_rrect(
            rev_rc.left as f32,
            rev_rc.top as f32,
            (rev_rc.right - rev_rc.left) as f32,
            (rev_rc.bottom - rev_rc.top) as f32,
            6.0 * s,
            0xFFFFFF,
            0.16,
        );
    }
    let rev_cx = (rev_rc.left + rev_rc.right) as f32 * 0.5;
    let rev_cy = (rev_rc.top + rev_rc.bottom) as f32 * 0.5;
    draw_folder_outline_icon(canvas, rev_cx, rev_cy, 13.0 * s, 0xD1D5DB);

    if hovered_hbtn == Some(HeaderBtn::Close) {
        canvas.fill_rrect(
            close_rc.left as f32,
            close_rc.top as f32,
            (close_rc.right - close_rc.left) as f32,
            (close_rc.bottom - close_rc.top) as f32,
            6.0 * s,
            0xFFFFFF,
            0.16,
        );
    }
    let cl_cx = (close_rc.left + close_rc.right) as f32 * 0.5;
    let cl_cy = (close_rc.top + close_rc.bottom) as f32 * 0.5;
    canvas.draw_snip_icon(SnipIcon::Cancel, cl_cx, cl_cy, 12.0 * s, 0xD1D5DB, 0.95);
}

fn draw_folder_outline_icon(canvas: &mut PixelCanvas, cx: f32, cy: f32, size: f32, rgb: u32) {
    let lw = (size * 0.11).max(1.2);
    let w = size * 0.86;
    let h = size * 0.66;
    let x0 = cx - w * 0.5;
    let y0 = cy - h * 0.45;
    canvas.stroke_rrect(x0, y0 + h * 0.14, w, h * 0.86, size * 0.12, lw, rgb, 0.92);
    canvas.draw_line_aa(x0 + size * 0.08, y0, x0 + w * 0.42, y0, lw, rgb, 0.92);
}

fn draw_file_or_folder_icon(canvas: &mut PixelCanvas, cx: f32, cy: f32, size: f32, is_dir: bool) {
    if is_dir {
        let w = size * 0.86;
        let h = size * 0.66;
        let x0 = cx - w * 0.5;
        let y0 = cy - h * 0.46;
        canvas.fill_rrect(x0, y0, w * 0.42, h * 0.28, size * 0.08, 0xF59E0B, 0.95);
        canvas.fill_rrect(x0, y0 + h * 0.16, w, h * 0.84, size * 0.14, 0xFBBF24, 0.95);
    } else {
        let w = size * 0.68;
        let h = size * 0.84;
        let x0 = cx - w * 0.5;
        let y0 = cy - h * 0.5;
        canvas.fill_rrect(x0, y0, w, h, size * 0.12, 0xDCE7F7, 0.96);
        let lw = (size * 0.08).max(1.1);
        canvas.draw_line_aa(x0 + w * 0.22, cy - h * 0.14, x0 + w * 0.78, cy - h * 0.14, lw, 0x64748B, 0.85);
        canvas.draw_line_aa(x0 + w * 0.22, cy + h * 0.04, x0 + w * 0.78, cy + h * 0.04, lw, 0x64748B, 0.85);
        canvas.draw_line_aa(x0 + w * 0.22, cy + h * 0.22, x0 + w * 0.58, cy + h * 0.22, lw, 0x64748B, 0.85);
    }
}

fn format_title(names: &[String]) -> String {
    let Some(first) = names.first() else {
        return "接力文件".to_string();
    };
    if names.len() == 1 {
        first.clone()
    } else {
        format!("{first} 等 {} 项", names.len())
    }
}

fn format_receiving_subtitle(completed: u64, total: u64) -> String {
    if total > 0 {
        let pct = ((completed as f64 / total as f64) * 100.0).clamp(0.0, 100.0).round() as u32;
        format!("正在接收 · {pct}%")
    } else {
        "正在接收文件…".to_string()
    }
}

fn format_byte_size(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.1} KB", bytes as f64 / 1024.0)
    } else if bytes < 1024 * 1024 * 1024 {
        format!("{:.1} MB", bytes as f64 / (1024.0 * 1024.0))
    } else {
        format!("{:.2} GB", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
    }
}
