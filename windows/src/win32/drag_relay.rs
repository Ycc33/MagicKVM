use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use windows_sys::core::{GUID, HRESULT};
use windows_sys::Win32::Foundation::{
    E_INVALIDARG, E_NOINTERFACE, E_NOTIMPL, E_OUTOFMEMORY, E_POINTER, GlobalFree, HGLOBAL, HWND,
    LPARAM, LRESULT, POINT, S_FALSE, S_OK, WPARAM,
};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, CreateFontW, CreatePen, CreateSolidBrush, DeleteObject, DrawTextW, EndPaint,
    FillRect, InvalidateRect, RoundRect, SelectObject, SetBkMode, SetTextColor,
    CLEARTYPE_QUALITY, DT_LEFT, DT_NOPREFIX, DT_SINGLELINE, DT_VCENTER, PAINTSTRUCT, PS_SOLID,
    TRANSPARENT,
};
use windows_sys::Win32::System::Com::{FORMATETC, STGMEDIUM, TYMED_HGLOBAL};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::System::Ole::{
    DoDragDrop, OleInitialize, OleUninitialize, CF_HDROP, DROPEFFECT_COPY, DROPEFFECT_NONE,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON};
use windows_sys::Win32::UI::Shell::DROPFILES;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, GetClientRect, GetCursorPos, GetMessageW,
    GetWindowLongPtrW, PostThreadMessageW, RegisterClassW, SetLayeredWindowAttributes,
    SetWindowLongPtrW, SetWindowPos, ShowWindow, TranslateMessage, HWND_TOPMOST, LWA_ALPHA, MSG,
    SWP_NOACTIVATE, SWP_SHOWWINDOW, SW_HIDE, SW_SHOWNOACTIVATE, WM_APP, WM_LBUTTONDOWN, WM_PAINT,
    WM_QUIT, WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST,
    WS_EX_TRANSPARENT, WS_POPUP,
};

const DRAGDROP_S_DROP: HRESULT = 0x0004_0100;
const DRAGDROP_S_CANCEL: HRESULT = 0x0004_0101;
const DRAGDROP_S_USEDEFAULTCURSORS: HRESULT = 0x0004_0102;
const DV_E_FORMATETC: HRESULT = -2147221404; // 0x80040064
const OLE_E_ADVISENOTSUPPORTED: HRESULT = -2147221501; // 0x80040003
const MK_LBUTTON: u32 = 0x0001;
const DVASPECT_CONTENT: u32 = 1;
const DATADIR_GET: u32 = 1;

const WM_APP_RELAY_UPDATE_HUD: u32 = WM_APP + 81;
const WM_APP_RELAY_HIDE_HUD: u32 = WM_APP + 82;
const WM_APP_RELAY_START_TRIGGER: u32 = WM_APP + 83;
const WM_APP_RELAY_CANCEL: u32 = WM_APP + 84;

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

fn hdrop_format_etc() -> FORMATETC {
    FORMATETC {
        cfFormat: CF_HDROP,
        ptd: std::ptr::null_mut(),
        dwAspect: DVASPECT_CONTENT,
        lindex: -1,
        tymed: TYMED_HGLOBAL as u32,
    }
}

unsafe extern "system" fn enum_qi(this: *mut FormatEtcEnum, riid: *const GUID, ppv: *mut *mut c_void) -> HRESULT {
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
        return E_POINTER;
    }
    let mut idx = (*this).index.lock().unwrap();
    if *idx == 0 && celt >= 1 {
        *rgelt = hdrop_format_etc();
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
    fn on_request_left_down_trigger(&self, is_local_physical_hold: bool, x: i32, y: i32);
    fn on_request_cancel_ole_drag(&self);
    fn on_fallback_to_clipboard(&self, paths: Vec<PathBuf>);
    fn on_native_drag_ended(&self, paths: Vec<PathBuf>);
}

#[derive(Clone)]
enum RelayPhase {
    Idle,
    Receiving {
        batch_id: String,
        title: String,
        total_bytes: u64,
        completed_bytes: u64,
        is_local_physical_hold: bool,
        released_early: bool,
    },
    ReadyAwaitingTrigger {
        batch_id: String,
        paths: Vec<PathBuf>,
        is_local_physical_hold: bool,
    },
    DraggingNative,
}

struct RelayInner {
    phase: RelayPhase,
    cursor_x: i32,
    cursor_y: i32,
    hud_text: String,
    sta_tid: u32,
}

pub struct DragRelayManager {
    inner: Arc<Mutex<RelayInner>>,
    observer: Arc<dyn DragRelayObserver>,
    hud_update_pending: AtomicBool,
    shutting_down: AtomicBool,
}

impl DragRelayManager {
    pub fn start(observer: Arc<dyn DragRelayObserver>) -> Arc<Self> {
        let inner = Arc::new(Mutex::new(RelayInner {
            phase: RelayPhase::Idle,
            cursor_x: 0,
            cursor_y: 0,
            hud_text: String::new(),
            sta_tid: 0,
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
        match &st.phase {
            RelayPhase::Receiving {
                is_local_physical_hold,
                released_early,
                ..
            } => *is_local_physical_hold && !*released_early,
            RelayPhase::ReadyAwaitingTrigger {
                is_local_physical_hold,
                ..
            } => *is_local_physical_hold,
            _ => false,
        }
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
        let hud_text = format_hud_text(&title, 0, total_bytes);
        let tid = {
            let mut st = self.inner.lock().unwrap();
            st.phase = RelayPhase::Receiving {
                batch_id,
                title,
                total_bytes,
                completed_bytes: 0,
                is_local_physical_hold,
                released_early: false,
            };
            st.cursor_x = x;
            st.cursor_y = y;
            st.hud_text = hud_text;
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
            let show = moved
                && matches!(
                    st.phase,
                    RelayPhase::Receiving {
                        released_early: false,
                        ..
                    }
                );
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
                ref title,
                total_bytes: ref mut tot,
                completed_bytes: ref mut comp,
                released_early,
                ..
            } = st.phase
            {
                if cur_id == batch_id {
                    if total_bytes > 0 {
                        *tot = total_bytes;
                    }
                    *comp = completed_bytes;
                    let text = format_hud_text(title, *comp, *tot);
                    let show = !released_early;
                    st.hud_text = text;
                    (tid, show)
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
        enum Action {
            None,
            Fallback(Vec<PathBuf>, u32),
            Trigger(u32),
        }

        let act = {
            let mut st = self.inner.lock().unwrap();
            let tid = st.sta_tid;
            match &st.phase {
                RelayPhase::Receiving {
                    batch_id: cur_id,
                    is_local_physical_hold,
                    released_early,
                    ..
                } if cur_id == batch_id => {
                    if paths.is_empty() {
                        st.phase = RelayPhase::Idle;
                        Action::None
                    } else if *released_early {
                        st.phase = RelayPhase::Idle;
                        Action::Fallback(paths, tid)
                    } else {
                        let is_local = *is_local_physical_hold;
                        st.phase = RelayPhase::ReadyAwaitingTrigger {
                            batch_id: batch_id.to_string(),
                            paths,
                            is_local_physical_hold: is_local,
                        };
                        Action::Trigger(tid)
                    }
                }
                _ => Action::None,
            }
        };

        match act {
            Action::None => {}
            Action::Fallback(p, tid) => {
                if tid != 0 {
                    unsafe {
                        let _ = PostThreadMessageW(tid, WM_APP_RELAY_HIDE_HUD, 0, 0);
                    }
                }
                self.observer.on_fallback_to_clipboard(p);
            }
            Action::Trigger(tid) => {
                if tid != 0 {
                    unsafe {
                        let _ = PostThreadMessageW(tid, WM_APP_RELAY_HIDE_HUD, 0, 0);
                        let _ = PostThreadMessageW(tid, WM_APP_RELAY_START_TRIGGER, 0, 0);
                    }
                }
            }
        }
    }

    pub fn fail_transfer(&self, batch_id: &str) {
        let tid = {
            let mut st = self.inner.lock().unwrap();
            let matches = match &st.phase {
                RelayPhase::Receiving { batch_id: cur, .. }
                | RelayPhase::ReadyAwaitingTrigger { batch_id: cur, .. } => cur == batch_id,
                _ => false,
            };
            if matches {
                st.phase = RelayPhase::Idle;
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

    pub fn handle_button_released(&self) {
        enum Action {
            None,
            HideHud(u32),
            Fallback(Vec<PathBuf>, u32),
        }
        let act = {
            let mut st = self.inner.lock().unwrap();
            let tid = st.sta_tid;
            match &mut st.phase {
                RelayPhase::Receiving { released_early, .. } if !*released_early => {
                    *released_early = true;
                    Action::HideHud(tid)
                }
                RelayPhase::ReadyAwaitingTrigger { paths, .. } => {
                    let out = std::mem::take(paths);
                    st.phase = RelayPhase::Idle;
                    Action::Fallback(out, tid)
                }
                _ => Action::None,
            }
        };
        match act {
            Action::None => {}
            Action::HideHud(tid) => {
                if tid != 0 {
                    unsafe {
                        let _ = PostThreadMessageW(tid, WM_APP_RELAY_HIDE_HUD, 0, 0);
                    }
                }
            }
            Action::Fallback(p, tid) => {
                if tid != 0 {
                    unsafe {
                        let _ = PostThreadMessageW(tid, WM_APP_RELAY_CANCEL, 0, 0);
                    }
                }
                self.observer.on_fallback_to_clipboard(p);
            }
        }
    }

    pub fn cancel(&self, batch_id: Option<&str>) {
        let (tid, was_dragging) = {
            let mut st = self.inner.lock().unwrap();
            if let Some(target_id) = batch_id {
                let matches = match &st.phase {
                    RelayPhase::Receiving { batch_id: cur, .. }
                    | RelayPhase::ReadyAwaitingTrigger { batch_id: cur, .. } => cur == target_id,
                    _ => false,
                };
                if !matches {
                    return;
                }
            }
            let dragging = matches!(st.phase, RelayPhase::DraggingNative);
            st.phase = RelayPhase::Idle;
            (st.sta_tid, dragging)
        };
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_APP_RELAY_CANCEL, 0, 0);
            }
        }
        if was_dragging {
            self.observer.on_request_cancel_ole_drag();
        }
    }

    fn sta_thread_main(self: Arc<Self>) {
        unsafe {
            let _ = OleInitialize(std::ptr::null());
            let tid = windows_sys::Win32::System::Threading::GetCurrentThreadId();
            self.inner.lock().unwrap().sta_tid = tid;

            let hmod = GetModuleHandleW(std::ptr::null());
            let hud_hwnd = create_hud_window(hmod, Arc::clone(&self.inner));
            let trig_hwnd = create_trigger_window(hmod, Arc::clone(&self));

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                match msg.message {
                    WM_APP_RELAY_UPDATE_HUD => {
                        self.hud_update_pending.store(false, Ordering::Release);
                        if !hud_hwnd.is_null() {
                            let (cx, cy) = {
                                let st = self.inner.lock().unwrap();
                                (st.cursor_x, st.cursor_y)
                            };
                            let _ = SetWindowPos(
                                hud_hwnd,
                                HWND_TOPMOST,
                                cx + 18,
                                cy + 18,
                                240,
                                34,
                                SWP_NOACTIVATE,
                            );
                            let _ = InvalidateRect(hud_hwnd, std::ptr::null(), 1);
                            let _ = ShowWindow(hud_hwnd, SW_SHOWNOACTIVATE);
                        }
                        continue;
                    }
                    WM_APP_RELAY_HIDE_HUD => {
                        if !hud_hwnd.is_null() {
                            let _ = ShowWindow(hud_hwnd, SW_HIDE);
                        }
                        continue;
                    }
                    WM_APP_RELAY_START_TRIGGER => {
                        if !trig_hwnd.is_null() {
                            let trigger_info = {
                                let st = self.inner.lock().unwrap();
                                if let RelayPhase::ReadyAwaitingTrigger {
                                    is_local_physical_hold,
                                    ..
                                } = st.phase
                                {
                                    Some((is_local_physical_hold, st.cursor_x, st.cursor_y))
                                } else {
                                    None
                                }
                            };
                            if let Some((is_local, cx, cy)) = trigger_info {
                                if is_local {
                                    let left_held = (GetAsyncKeyState(VK_LBUTTON as i32) as u16 & 0x8000) != 0;
                                    if left_held {
                                        self.execute_ole_drag_on_sta(trig_hwnd);
                                    } else {
                                        let fallback_paths = {
                                            let mut st = self.inner.lock().unwrap();
                                            let taken = match &mut st.phase {
                                                RelayPhase::ReadyAwaitingTrigger { paths, .. } => {
                                                    std::mem::take(paths)
                                                }
                                                _ => Vec::new(),
                                            };
                                            st.phase = RelayPhase::Idle;
                                            taken
                                        };
                                        if !fallback_paths.is_empty() {
                                            self.observer.on_fallback_to_clipboard(fallback_paths);
                                        }
                                    }
                                } else {
                                    let mut pt = POINT { x: cx, y: cy };
                                    let _ = GetCursorPos(&mut pt);
                                    let _ = SetWindowPos(
                                        trig_hwnd,
                                        HWND_TOPMOST,
                                        pt.x - 48,
                                        pt.y - 48,
                                        96,
                                        96,
                                        SWP_SHOWWINDOW,
                                    );
                                    self.observer.on_request_left_down_trigger(false, pt.x, pt.y);
                                }
                            }
                        }
                        continue;
                    }
                    WM_APP_RELAY_CANCEL => {
                        if !hud_hwnd.is_null() {
                            let _ = ShowWindow(hud_hwnd, SW_HIDE);
                        }
                        if !trig_hwnd.is_null() {
                            let _ = ShowWindow(trig_hwnd, SW_HIDE);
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

    fn execute_ole_drag_on_sta(&self, trigger_hwnd: HWND) {
        unsafe {
            let _ = ShowWindow(trigger_hwnd, SW_HIDE);
        }
        let paths = {
            let mut st = self.inner.lock().unwrap();
            match &mut st.phase {
                RelayPhase::ReadyAwaitingTrigger { paths, .. } => {
                    let taken = std::mem::take(paths);
                    st.phase = RelayPhase::DraggingNative;
                    taken
                }
                _ => Vec::new(),
            }
        };
        if paths.is_empty() {
            return;
        }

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
                &format!("Windows 原生 DoDragDrop 结束: hr=0x{hr:08X} effect={effect} count={}", paths.len()),
            );

            do_release(data_obj);
            ds_release(drop_src);

            {
                let mut st = self.inner.lock().unwrap();
                st.phase = RelayPhase::Idle;
            }
            if hr == DRAGDROP_S_DROP {
                self.observer.on_native_drag_ended(paths);
            }
        }
    }
}

unsafe fn create_hud_window(
    hmod: windows_sys::Win32::Foundation::HMODULE,
    inner: Arc<Mutex<RelayInner>>,
) -> HWND {
    let cls_name: Vec<u16> = "MagicKVMDragRelayHudWnd\0".encode_utf16().collect();
    let ptr = Arc::into_raw(inner) as isize;

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if msg == WM_PAINT {
            let user_ptr = GetWindowLongPtrW(hwnd, -21) as *const Mutex<RelayInner>;
            let text = if !user_ptr.is_null() {
                (&*user_ptr).lock().unwrap().hud_text.clone()
            } else {
                String::new()
            };

            let mut ps: PAINTSTRUCT = std::mem::zeroed();
            let hdc = BeginPaint(hwnd, &mut ps);
            let mut rc = std::mem::zeroed();
            let _ = GetClientRect(hwnd, &mut rc);

            let bg_brush = CreateSolidBrush(0x002B_1F_1A);
            let _ = FillRect(hdc, &rc, bg_brush);
            let _ = DeleteObject(bg_brush as _);

            let pen = CreatePen(PS_SOLID as i32, 1, 0x00FF_B8_60);
            let old_pen = SelectObject(hdc, pen as _);
            let inner_brush = CreateSolidBrush(0x002B_1F_1A);
            let old_brush = SelectObject(hdc, inner_brush as _);
            let _ = RoundRect(hdc, 1, 1, rc.right - 1, rc.bottom - 1, 14, 14);
            SelectObject(hdc, old_brush);
            SelectObject(hdc, old_pen);
            let _ = DeleteObject(pen as _);
            let _ = DeleteObject(inner_brush as _);

            let font_name: Vec<u16> = "Microsoft YaHei UI\0".encode_utf16().collect();
            let font = CreateFontW(
                -13,
                0,
                0,
                0,
                500,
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
            let old_font = SelectObject(hdc, font as _);
            SetBkMode(hdc, TRANSPARENT as i32);
            SetTextColor(hdc, 0x00FF_FF_FF);

            let mut wtext: Vec<u16> = text.encode_utf16().collect();
            let mut text_rc = windows_sys::Win32::Foundation::RECT {
                left: 12,
                top: 0,
                right: rc.right - 12,
                bottom: rc.bottom,
            };
            DrawTextW(
                hdc,
                wtext.as_mut_ptr(),
                wtext.len() as i32,
                &mut text_rc,
                DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
            );
            SelectObject(hdc, old_font);
            let _ = DeleteObject(font as _);
            EndPaint(hwnd, &ps);
            return 0;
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

    let hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
        cls_name.as_ptr(),
        cls_name.as_ptr(),
        WS_POPUP,
        0,
        0,
        240,
        34,
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        hmod,
        std::ptr::null(),
    );
    if !hwnd.is_null() {
        SetWindowLongPtrW(hwnd, -21, ptr);
        let _ = SetLayeredWindowAttributes(hwnd, 0, 235, LWA_ALPHA);
    } else {
        drop(Arc::from_raw(ptr as *const Mutex<RelayInner>));
    }
    hwnd
}

unsafe fn create_trigger_window(
    hmod: windows_sys::Win32::Foundation::HMODULE,
    mgr: Arc<DragRelayManager>,
) -> HWND {
    let cls_name: Vec<u16> = "MagicKVMDragSourceTriggerWnd\0".encode_utf16().collect();
    let ptr = Arc::into_raw(mgr) as isize;

    unsafe extern "system" fn wnd_proc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        if msg == WM_LBUTTONDOWN {
            let user_ptr = GetWindowLongPtrW(hwnd, -21) as *const DragRelayManager;
            if !user_ptr.is_null() {
                (&*user_ptr).execute_ole_drag_on_sta(hwnd);
            }
            return 0;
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

    let hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED,
        cls_name.as_ptr(),
        cls_name.as_ptr(),
        WS_POPUP,
        0,
        0,
        96,
        96,
        std::ptr::null_mut(),
        std::ptr::null_mut(),
        hmod,
        std::ptr::null(),
    );
    if !hwnd.is_null() {
        SetWindowLongPtrW(hwnd, -21, ptr);
        let _ = SetLayeredWindowAttributes(hwnd, 0, 1, LWA_ALPHA);
    } else {
        drop(Arc::from_raw(ptr as *const DragRelayManager));
    }
    hwnd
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

fn format_hud_text(title: &str, completed: u64, total: u64) -> String {
    if total > 0 {
        let pct = ((completed as f64 / total as f64) * 100.0).clamp(0.0, 100.0).round() as u32;
        format!("接力传输: {title} · {pct}%")
    } else {
        format!("正在接收: {title}…")
    }
}
