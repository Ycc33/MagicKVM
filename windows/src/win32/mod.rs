pub mod clipboard;
pub mod display;
pub mod drag_relay;
pub mod drop_overlay;
pub mod gui;
pub mod input_hook;
pub mod input_inject;
pub mod service;
pub mod snipaste;

use serde::{Deserialize, Serialize};
use std::fs;
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use windows_sys::Win32::Foundation::HWND;
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER,
    GAA_FLAG_SKIP_MULTICAST, IP_ADAPTER_ADDRESSES_LH,
};
use windows_sys::Win32::Networking::WinSock::{
    AF_INET, SOCKADDR_IN, WSAStartup, WSADATA,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_APP};

use crate::crypto::{LocalIdentity, PeerPlatform, TrustedPeer, TrustedPeerStore};
use crate::keymap::{MAC_FLAG_ALTERNATE, MAC_FLAG_COMMAND, MAC_FLAG_CONTROL, MAC_FLAG_SHIFT};
use crate::mdns::{MdnsDiscoveredPeer, MdnsService};
use crate::peer::{NetworkSessionState, PeerNetworkManager, PeerObserver, DEFAULT_PORT};
use crate::protocol::{entry_point, ScreenEdge, TransferPurpose, WireMessage};
use crate::transfer::{
    FileTransferEngine, TransferEventSink, TransferProgressRecord, TransferStatus,
};
use crate::win32::clipboard::{ClipboardBridge, ClipboardPayload};
use crate::win32::display::DisplayGeometry;
use crate::win32::drag_relay::{DragRelayManager, DragRelayObserver};
use crate::win32::input_hook::{InputCapture, InputCaptureObserver};
use crate::win32::input_inject::{InputInjector, InputInjectorObserver};
use crate::win32::service::{InputAgentClient, ServiceInstallState};

pub const WM_APP_STATE_CHANGED: u32 = WM_APP + 10;
pub const WM_APP_EDGE_DROP_SHOW: u32 = WM_APP + 11;
pub const WM_APP_EDGE_DROP_HIDE: u32 = WM_APP + 12;
pub const WM_APP_SHOW_REMOTE_PIN: u32 = WM_APP + 13;
pub const WM_APP_TRIGGER_SNIP: u32 = WM_APP + 14;
pub const WM_APP_EDGE_DROP_FORCE_HIDE: u32 = WM_APP + 15;
pub const WM_APP_ACTIVATE_INSTANCE: u32 = WM_APP + 16;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KvmRole {
    Idle,
    ControllingPeer(String),
    ControlledByPeer(String),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct LastConnectedPeer {
    device_id: String,
    device_name: String,
    #[serde(default)]
    host: Option<String>,
    #[serde(default)]
    port: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppSettings {
    edge_towards_peer: ScreenEdge,
    edge_drop_enabled: bool,
    #[serde(default = "default_true")]
    seamless_drag_relay_enabled: bool,
    clipboard_sync_enabled: bool,
    smart_modifier_mapping: bool,
    #[serde(default)]
    f1_screenshot_enabled: bool,
    #[serde(default = "default_true")]
    auto_pin_remote_screenshot: bool,
    #[serde(default)]
    auto_save_screenshot: bool,
    #[serde(default = "default_true")]
    archive_incoming_screenshot: bool,
    #[serde(default = "default_true")]
    auto_reconnect_enabled: bool,
    #[serde(default)]
    diagnostic_logging_enabled: bool,
    #[serde(default)]
    last_connected_peer: Option<LastConnectedPeer>,
    drop_dir: String,
    #[serde(default)]
    screenshot_save_dir: String,
}

fn default_true() -> bool {
    true
}

pub struct UiSnapshot {
    pub local_device_name: String,
    pub local_ips: Vec<Ipv4Addr>,
    pub listening_port: Option<u16>,
    pub discovered_peers: Vec<MdnsDiscoveredPeer>,
    pub trusted_peers: Vec<TrustedPeer>,
    pub session_state: NetworkSessionState,
    pub kvm_role: KvmRole,
    pub edge_towards_peer: ScreenEdge,
    pub edge_drop_enabled: bool,
    pub seamless_drag_relay_enabled: bool,
    pub clipboard_sync_enabled: bool,
    pub smart_modifier_mapping: bool,
    pub f1_screenshot_enabled: bool,
    pub auto_pin_remote_screenshot: bool,
    pub auto_save_screenshot: bool,
    pub archive_incoming_screenshot: bool,
    pub auto_reconnect_enabled: bool,
    pub diagnostic_logging_enabled: bool,
    pub input_service_state: ServiceInstallState,
    pub input_service_busy: bool,
    pub input_service_notice: Option<(bool, String)>,
    pub pinned_count: usize,
    pub drop_dir: PathBuf,
    pub screenshot_save_dir: PathBuf,
    pub transfers: Vec<TransferProgressRecord>,
    pub last_notice: Option<String>,
}

struct CoordinatorInner {
    listening_port: Option<u16>,
    discovered_peers: Vec<MdnsDiscoveredPeer>,
    session_state: NetworkSessionState,
    kvm_role: KvmRole,
    connected_peer_name: String,
    edge_towards_peer: ScreenEdge,
    edge_drop_enabled: bool,
    seamless_drag_relay_enabled: bool,
    connected_protocol_version: i32,
    clipboard_sync_enabled: bool,
    smart_modifier_mapping: bool,
    f1_screenshot_enabled: bool,
    auto_pin_remote_screenshot: bool,
    auto_save_screenshot: bool,
    archive_incoming_screenshot: bool,
    auto_reconnect_enabled: bool,
    diagnostic_logging_enabled: bool,
    input_service_state: ServiceInstallState,
    input_service_busy: bool,
    input_service_notice: Option<(bool, String)>,
    pinned_count: usize,
    pending_remote_pins: Vec<Vec<u8>>,
    drop_dir: PathBuf,
    screenshot_save_dir: PathBuf,
    transfers: Vec<TransferProgressRecord>,
    last_notice: Option<String>,
    did_initiate_conn: bool,
    is_applying_remote_edge: bool,
    ui_hwnd: usize,
    suppressed_remote_snip_kc: Option<u16>,
    edge_drop_anchor: Option<(ScreenEdge, i32, i32)>,
    last_connected_peer: Option<LastConnectedPeer>,
    pending_outgoing_endpoint: Option<(String, u16)>,
}

pub struct WinCoordinator {
    config_dir: PathBuf,
    local_device_name: String,
    pub display: Arc<DisplayGeometry>,
    clipboard: Arc<ClipboardBridge>,
    clipboard_tx: Mutex<Option<std::sync::mpsc::Sender<ClipboardPayload>>>,
    trusted_store: Arc<TrustedPeerStore>,
    network: Arc<PeerNetworkManager>,
    transfer: Arc<FileTransferEngine>,
    capture: Arc<InputCapture>,
    injector: Arc<InputInjector>,
    drag_relay: Arc<DragRelayManager>,
    agent_client: Arc<InputAgentClient>,
    mdns: Arc<MdnsService>,
    inner: Mutex<CoordinatorInner>,
    shutting_down: AtomicBool,
}

struct BridgeAdapter {
    coord: std::sync::Weak<WinCoordinator>,
}

impl PeerObserver for BridgeAdapter {
    fn on_listening_port(&self, port: Option<u16>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_listening_port(port);
        }
    }
    fn on_session_state(&self, state: NetworkSessionState) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_session_state(state);
        }
    }
    fn on_message(&self, msg: WireMessage) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_wire_message(msg);
        }
    }
}

impl TransferEventSink for BridgeAdapter {
    fn on_progress(&self, record: TransferProgressRecord) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_transfer_progress(record);
        }
    }
    fn on_receive_completed(&self, purpose: TransferPurpose, saved_paths: Vec<PathBuf>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_receive_completed(purpose, saved_paths);
        }
    }
    fn notify_bulk_ready(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.network.notify_bulk_available();
        }
    }
}

impl InputCaptureObserver for BridgeAdapter {
    fn on_cross_to_remote(&self, normalized_offset: f64) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_cross_to_remote(normalized_offset);
        }
    }
    fn on_emergency_return(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.force_return_local_control(Some("已通过紧急热键 Ctrl+Alt+Esc 切回本机控制".into()));
        }
    }
    fn on_remote_hid(&self, msg: WireMessage) {
        if let Some(c) = self.coord.upgrade() {
            c.network.send(msg);
        }
    }
    fn on_edge_drag_hover(&self, edge: ScreenEdge, cursor_x: i32, cursor_y: i32, near_edge: bool) {
        if let Some(c) = self.coord.upgrade() {
            c.update_edge_drop_anchor(if near_edge {
                Some((edge, cursor_x, cursor_y))
            } else {
                None
            });
            c.post_edge_overlay(near_edge);
        }
    }
    fn on_end_file_drag(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.update_edge_drop_anchor(None);
            c.post_edge_overlay(false);
        }
    }
    fn on_local_dest_drag_relay_move(&self, x: i32, y: i32) {
        if let Some(c) = self.coord.upgrade() {
            c.drag_relay.update_cursor(x, y);
        }
    }
    fn on_local_dest_drag_relay_release(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.drag_relay.handle_button_released();
        }
    }
    fn on_local_dest_drag_relay_cancel(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.drag_relay.cancel(None);
        }
    }
}

impl InputInjectorObserver for BridgeAdapter {
    fn on_cross_return_edge(&self, normalized_offset: f64, parked: Option<(i32, i32)>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_injector_return_edge(normalized_offset, parked);
        }
    }
    fn on_cross_exit_edge(&self, exit_edge: ScreenEdge, normalized_offset: f64, parked: Option<(i32, i32)>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_injector_exit_edge(exit_edge, normalized_offset, parked);
        }
    }
    fn on_remote_edge_drag_hover(&self, edge: ScreenEdge, cursor_x: i32, cursor_y: i32, near_edge: bool) {
        if let Some(c) = self.coord.upgrade() {
            c.update_edge_drop_anchor(if near_edge {
                Some((edge, cursor_x, cursor_y))
            } else {
                None
            });
            c.post_edge_overlay(near_edge);
        }
    }
    fn on_remote_end_file_drag(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.update_edge_drop_anchor(None);
            c.post_edge_overlay(false);
        }
    }
    fn on_remote_drag_relay_cursor_move(&self, x: i32, y: i32) {
        if let Some(c) = self.coord.upgrade() {
            c.drag_relay.update_cursor(x, y);
        }
    }
    fn on_remote_drag_relay_released(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.drag_relay.handle_button_released();
        }
    }
}

impl DragRelayObserver for BridgeAdapter {
    fn on_files_ready_for_clipboard(&self, paths: Vec<PathBuf>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_drag_relay_files_ready(paths);
        }
    }
    fn on_shelf_drag_started(&self) {
        if let Some(c) = self.coord.upgrade() {
            c.capture.set_dest_drag_relay_waiting(false);
        }
    }
    fn on_native_drag_ended(&self, paths: Vec<PathBuf>) {
        if let Some(c) = self.coord.upgrade() {
            c.handle_drag_relay_native_ended(paths);
        }
    }
}

impl WinCoordinator {
    pub fn create() -> Result<Arc<Self>, String> {
        init_winsock();
        display::init_per_monitor_dpi();

        let appdata = std::env::var_os("APPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let config_dir = appdata.join("MagicKVM");
        fs::create_dir_all(&config_dir).map_err(|e| format!("创建配置目录失败: {e}"))?;

        let host_name = std::env::var("COMPUTERNAME")
            .ok()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Windows-PC".to_string());

        let identity = LocalIdentity::load_or_create(&config_dir, host_name.clone(), PeerPlatform::Windows)?;
        let trusted_store = Arc::new(TrustedPeerStore::new(&config_dir)?);

        let default_downloads = default_downloads_dir();
        let default_screenshots = default_screenshots_dir();
        let settings = load_settings(&config_dir, &default_downloads, &default_screenshots);
        let drop_dir = PathBuf::from(&settings.drop_dir);
        let screenshot_save_dir = if settings.screenshot_save_dir.is_empty() {
            default_screenshots.clone()
        } else {
            PathBuf::from(&settings.screenshot_save_dir)
        };
        let cache_root = config_dir.join("ClipboardCache");

        let display = Arc::new(DisplayGeometry::new());
        let local_ips = enumerate_local_ipv4();
        let initial_diag_enabled = settings.diagnostic_logging_enabled;
        let _ = crate::diagnostics::init_global(config_dir.join("logs"), initial_diag_enabled);

        let coord = Arc::new_cyclic(|weak| {
            let adapter = Arc::new(BridgeAdapter {
                coord: weak.clone(),
            });
            let observer_peer: Arc<dyn PeerObserver> = adapter.clone();
            let sink_transfer: Arc<dyn TransferEventSink> = adapter.clone();
            let obs_capture: Arc<dyn InputCaptureObserver> = adapter.clone();
            let obs_injector: Arc<dyn InputInjectorObserver> = adapter.clone();
            let obs_relay: Arc<dyn DragRelayObserver> = adapter.clone();

            let network = PeerNetworkManager::new(
                identity.clone(),
                Arc::clone(&trusted_store),
                observer_peer,
            );
            network.set_auto_reconnect_enabled(settings.auto_reconnect_enabled);
            let transfer = Arc::new(FileTransferEngine::new(
                drop_dir.clone(),
                cache_root,
                sink_transfer,
            ));

            let transfer_for_prod = Arc::clone(&transfer);
            network.set_bulk_producer(Arc::new(move || transfer_for_prod.next_outgoing_message()));

            let agent_client = Arc::new(InputAgentClient::new());
            if service::is_service_running() {
                if let Err(err) = agent_client.connect() {
                    crate::diagnostics::warn(
                        "service",
                        &format!("启动时连接系统输入代理失败: {err}"),
                    );
                }
            }
            let initial_service_state = service::query_service_state(&agent_client);
            let outdated_notice = if agent_client.is_outdated() {
                Some(
                    "检测到旧版系统输入服务仍在运行，请前往「安全与信任设备」点击「更新 / 重装服务」"
                        .to_string(),
                )
            } else {
                None
            };

            let capture = InputCapture::start(Arc::clone(&display), obs_capture);
            capture.set_edge_towards_peer(settings.edge_towards_peer);
            capture.set_edge_drop_enabled(settings.edge_drop_enabled);

            let injector = Arc::new(InputInjector::new(
                Arc::clone(&display),
                obs_injector,
                Arc::clone(&agent_client),
            ));
            injector.set_smart_modifier_mapping(settings.smart_modifier_mapping);
            injector.set_edge_drop_enabled(settings.edge_drop_enabled);
            let drag_relay = DragRelayManager::start(obs_relay);

            let weak_mdns = weak.clone();
            let mdns = MdnsService::start(
                identity.device_id.clone(),
                identity.device_name.clone(),
                PeerPlatform::Windows,
                local_ips,
                move |peers| {
                    if let Some(c) = weak_mdns.upgrade() {
                        c.handle_discovered_peers(peers);
                    }
                },
            );

            let clipboard = Arc::new(ClipboardBridge::new());
            let (clipboard_tx, clipboard_rx) = std::sync::mpsc::channel::<ClipboardPayload>();
            let clipboard_worker_bridge = Arc::clone(&clipboard);
            let _ = std::thread::Builder::new()
                .name("magickvm-clipboard-apply".into())
                .spawn(move || {
                    while let Ok(payload) = clipboard_rx.recv() {
                        match payload {
                            ClipboardPayload::Text(text) => {
                                clipboard_worker_bridge.apply_remote_text(&text);
                            }
                            ClipboardPayload::ImagePNG(png) => {
                                clipboard_worker_bridge.apply_remote_image_png(&png);
                            }
                            ClipboardPayload::Files(paths) => {
                                clipboard_worker_bridge.apply_remote_files(&paths);
                            }
                        }
                    }
                });

            WinCoordinator {
                config_dir,
                local_device_name: host_name,
                display,
                clipboard,
                clipboard_tx: Mutex::new(Some(clipboard_tx)),
                trusted_store,
                network,
                transfer,
                capture,
                injector,
                drag_relay,
                agent_client,
                mdns,
                inner: Mutex::new(CoordinatorInner {
                    listening_port: None,
                    discovered_peers: Vec::new(),
                    session_state: NetworkSessionState::Idle,
                    kvm_role: KvmRole::Idle,
                    connected_peer_name: "对端设备".into(),
                    edge_towards_peer: settings.edge_towards_peer,
                    edge_drop_enabled: settings.edge_drop_enabled,
                    seamless_drag_relay_enabled: settings.seamless_drag_relay_enabled,
                    connected_protocol_version: 2,
                    clipboard_sync_enabled: settings.clipboard_sync_enabled,
                    smart_modifier_mapping: settings.smart_modifier_mapping,
                    f1_screenshot_enabled: settings.f1_screenshot_enabled,
                    auto_pin_remote_screenshot: settings.auto_pin_remote_screenshot,
                    auto_save_screenshot: settings.auto_save_screenshot,
                    archive_incoming_screenshot: settings.archive_incoming_screenshot,
                    auto_reconnect_enabled: settings.auto_reconnect_enabled,
                    diagnostic_logging_enabled: settings.diagnostic_logging_enabled,
                    input_service_state: initial_service_state,
                    input_service_busy: false,
                    input_service_notice: outdated_notice.as_ref().map(|m| (true, m.clone())),
                    pinned_count: 0,
                    pending_remote_pins: Vec::new(),
                    drop_dir,
                    screenshot_save_dir,
                    transfers: Vec::new(),
                    last_notice: outdated_notice,
                    did_initiate_conn: false,
                    is_applying_remote_edge: false,
                    ui_hwnd: 0,
                    suppressed_remote_snip_kc: None,
                    edge_drop_anchor: None,
                    last_connected_peer: settings.last_connected_peer.clone(),
                    pending_outgoing_endpoint: None,
                }),
                shutting_down: AtomicBool::new(false),
            }
        });

        if initial_diag_enabled {
            let boot_note = coord.startup_diag_note("MagicKVM 启动诊断日志");
            crate::diagnostics::set_enabled(
                true,
                60,
                Some(coord.make_sampler_context_provider()),
                Some(&boot_note),
            );
        }
        coord.network.start_listener(DEFAULT_PORT);
        if settings.auto_reconnect_enabled {
            if let Some(last_peer) = settings.last_connected_peer {
                let is_still_trusted = coord
                    .trusted_store
                    .all_peers()
                    .iter()
                    .any(|p| p.device_id == last_peer.device_id);
                if is_still_trusted {
                    let short_id: String = last_peer.device_id.chars().take(8).collect();
                    crate::diagnostics::info(
                        "net.peer",
                        &format!(
                            "启动恢复上次连接设备自动回连: peer={}({short_id}) host={:?} port={:?}",
                            last_peer.device_name, last_peer.host, last_peer.port
                        ),
                    );
                    coord.network.restore_reconnect_target(
                        last_peer.device_id,
                        last_peer.device_name,
                        last_peer.host,
                        last_peer.port,
                    );
                }
            }
        }
        Ok(coord)
    }

    pub fn set_ui_hwnd(&self, hwnd: HWND) {
        self.inner.lock().unwrap().ui_hwnd = hwnd as usize;
        self.clipboard.set_owner_hwnd(hwnd);
    }

    pub fn edge_drop_context(&self) -> Option<(ScreenEdge, Option<(i32, i32)>, String, bool)> {
        let st = self.inner.lock().unwrap();
        if let NetworkSessionState::Connected { ref remote_name, .. } = st.session_state {
            let (edge, cursor_pos) = match st.edge_drop_anchor {
                Some((e, x, y)) => (e, Some((x, y))),
                None => (st.edge_towards_peer, None),
            };
            let use_seamless_relay = st.seamless_drag_relay_enabled && st.connected_protocol_version >= 3;
            Some((edge, cursor_pos, remote_name.clone(), use_seamless_relay))
        } else {
            None
        }
    }

    pub fn copy_local_text_to_clipboard(&self, text: &str) {
        self.clipboard.apply_remote_text(text);
    }

    pub fn on_local_clipboard_changed(&self) {
        let (is_conn, clip_sync) = {
            let st = self.inner.lock().unwrap();
            (
                matches!(st.session_state, NetworkSessionState::Connected { .. }),
                st.clipboard_sync_enabled,
            )
        };
        if is_conn && clip_sync {
            self.push_clipboard_if_changed();
        }
    }

    pub fn shutdown(&self) {
        self.shutting_down.store(true, Ordering::SeqCst);
        crate::diagnostics::info("app", "MagicKVM Windows 服务停止");
        if let Some(logger) = crate::diagnostics::global() {
            logger.stop_sampler();
            logger.flush_sync();
        }
        snipaste::close_all_pinned_windows();
        self.drag_relay.shutdown();
        self.capture.stop();
        self.injector.end_remote_session();
        let _ = self.clipboard_tx.lock().unwrap().take();
        self.agent_client.disconnect();
        self.mdns.stop();
        self.network.disconnect();
    }

    fn enqueue_remote_clipboard(&self, payload: ClipboardPayload) {
        if self.shutting_down.load(Ordering::SeqCst) {
            return;
        }
        if let Some(ref tx) = *self.clipboard_tx.lock().unwrap() {
            let _ = tx.send(payload);
        }
    }

    pub fn snapshot(&self) -> UiSnapshot {
        let st = self.inner.lock().unwrap();
        UiSnapshot {
            local_device_name: self.local_device_name.clone(),
            local_ips: enumerate_local_ipv4(),
            listening_port: st.listening_port,
            discovered_peers: st.discovered_peers.clone(),
            trusted_peers: self.trusted_store.all_peers(),
            session_state: st.session_state.clone(),
            kvm_role: st.kvm_role.clone(),
            edge_towards_peer: st.edge_towards_peer,
            edge_drop_enabled: st.edge_drop_enabled,
            seamless_drag_relay_enabled: st.seamless_drag_relay_enabled,
            clipboard_sync_enabled: st.clipboard_sync_enabled,
            smart_modifier_mapping: st.smart_modifier_mapping,
            f1_screenshot_enabled: st.f1_screenshot_enabled,
            auto_pin_remote_screenshot: st.auto_pin_remote_screenshot,
            auto_save_screenshot: st.auto_save_screenshot,
            archive_incoming_screenshot: st.archive_incoming_screenshot,
            auto_reconnect_enabled: st.auto_reconnect_enabled,
            diagnostic_logging_enabled: st.diagnostic_logging_enabled,
            input_service_state: st.input_service_state,
            input_service_busy: st.input_service_busy,
            input_service_notice: st.input_service_notice.clone(),
            pinned_count: st.pinned_count,
            drop_dir: st.drop_dir.clone(),
            screenshot_save_dir: st.screenshot_save_dir.clone(),
            transfers: st.transfers.clone(),
            last_notice: st.last_notice.clone(),
        }
    }

    pub fn refresh_network_discovery(&self) {
        let port = self.inner.lock().unwrap().listening_port;
        self.mdns.set_listening_port(port, enumerate_local_ipv4());
        self.notify_ui();
    }

    pub fn connect_discovered(&self, index: usize) {
        let target = {
            let mut st = self.inner.lock().unwrap();
            let Some(peer) = st.discovered_peers.get(index).cloned() else {
                return;
            };
            st.did_initiate_conn = true;
            st.last_notice = None;
            st.pending_outgoing_endpoint = Some((peer.addr.ip().to_string(), peer.addr.port()));
            peer
        };
        self.network.connect_addr(target.addr, target.device_name);
    }

    pub fn connect_manual(&self, host: &str, port_str: &str) {
        let trimmed = host.trim();
        let (clean_host, parsed_port) = if let Some((h, p)) = trimmed.rsplit_once(':') {
            if let Ok(port_num) = p.trim().parse::<u16>() {
                (h.trim(), Some(port_num))
            } else {
                (trimmed, None)
            }
        } else {
            (trimmed, None)
        };
        if clean_host.is_empty() {
            return;
        }
        let port = parsed_port
            .or_else(|| port_str.trim().parse::<u16>().ok())
            .unwrap_or(DEFAULT_PORT);
        {
            let mut st = self.inner.lock().unwrap();
            st.did_initiate_conn = true;
            st.last_notice = None;
            st.pending_outgoing_endpoint = Some((clean_host.to_string(), port));
        }
        self.network.connect_host_port(clean_host, port);
    }

    pub fn disconnect(&self) {
        {
            let mut st = self.inner.lock().unwrap();
            st.did_initiate_conn = false;
            st.pending_outgoing_endpoint = None;
            if st.last_connected_peer.take().is_some() {
                save_settings_locked(&self.config_dir, &st);
            }
        }
        self.reset_kvm_and_transfers("连接已手动断开");
        self.network.disconnect();
    }

    pub fn respond_to_pairing(&self, accepted: bool) {
        self.network.respond_to_pairing(accepted);
    }

    pub fn remove_trusted_peer(&self, device_id: &str) {
        if let Err(e) = self.trusted_store.remove(device_id) {
            self.inner.lock().unwrap().last_notice = Some(format!("移除信任失败: {e}"));
        } else {
            let mut st = self.inner.lock().unwrap();
            if st
                .last_connected_peer
                .as_ref()
                .map(|p| p.device_id == device_id)
                .unwrap_or(false)
            {
                st.last_connected_peer = None;
                save_settings_locked(&self.config_dir, &st);
            }
        }
        self.notify_ui();
    }

    pub fn set_edge_towards_peer(&self, edge: ScreenEdge) {
        let should_send = {
            let mut st = self.inner.lock().unwrap();
            st.edge_towards_peer = edge;
            save_settings_locked(&self.config_dir, &st);
            matches!(st.session_state, NetworkSessionState::Connected { .. }) && !st.is_applying_remote_edge
        };
        self.capture.set_edge_towards_peer(edge);
        if should_send {
            self.network.send(WireMessage::PeerEdgeConfig {
                edge_towards_peer: edge,
            });
        }
        self.notify_ui();
    }

    pub fn set_edge_drop_enabled(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.edge_drop_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.capture.set_edge_drop_enabled(enabled);
        self.injector.set_edge_drop_enabled(enabled);
        if !enabled {
            self.update_edge_drop_anchor(None);
            self.post_force_hide_edge_overlay();
        }
        self.notify_ui();
    }

    pub fn set_seamless_drag_relay_enabled(&self, enabled: bool) {
        let active = {
            let mut st = self.inner.lock().unwrap();
            st.seamless_drag_relay_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
            enabled && st.connected_protocol_version >= 3
        };
        self.capture.set_seamless_drag_relay_active(active);
        self.injector.set_seamless_drag_relay_active(active);
        self.update_edge_drop_anchor(None);
        self.post_force_hide_edge_overlay();
        self.notify_ui();
    }

    pub fn set_clipboard_sync_enabled(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.clipboard_sync_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn set_smart_modifier_mapping(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.smart_modifier_mapping = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.injector.set_smart_modifier_mapping(enabled);
        self.notify_ui();
    }

    pub fn set_f1_screenshot_enabled(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.f1_screenshot_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn set_auto_pin_remote_screenshot(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.auto_pin_remote_screenshot = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn set_auto_save_screenshot(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.auto_save_screenshot = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn set_archive_incoming_screenshot(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.archive_incoming_screenshot = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn set_auto_reconnect_enabled(&self, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.auto_reconnect_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        self.network.set_auto_reconnect_enabled(enabled);
        self.notify_ui();
    }

    pub fn set_diagnostic_logging_enabled(self: &Arc<Self>, enabled: bool) {
        {
            let mut st = self.inner.lock().unwrap();
            st.diagnostic_logging_enabled = enabled;
            save_settings_locked(&self.config_dir, &st);
        }
        if enabled {
            let note = self.startup_diag_note("用户开启诊断日志");
            crate::diagnostics::set_enabled(
                true,
                60,
                Some(self.make_sampler_context_provider()),
                Some(&note),
            );
        } else {
            crate::diagnostics::set_enabled(false, 60, None, Some("用户关闭诊断日志"));
        }
        self.notify_ui();
    }

    pub fn logs_dir(&self) -> PathBuf {
        self.config_dir.join("logs")
    }

    pub fn install_or_update_input_service(self: &Arc<Self>, owner_hwnd: HWND) {
        self.trigger_elevated_service_action(owner_hwnd, true);
    }

    pub fn uninstall_input_service(self: &Arc<Self>, owner_hwnd: HWND) {
        self.agent_client.disconnect();
        self.trigger_elevated_service_action(owner_hwnd, false);
    }

    fn trigger_elevated_service_action(self: &Arc<Self>, owner_hwnd: HWND, install: bool) {
        let start_msg = if install {
            "正在请求管理员权限安装/更新系统级输入服务…"
        } else {
            "正在请求管理员权限停止并卸载系统级输入服务…"
        };
        {
            let mut st = self.inner.lock().unwrap();
            if st.input_service_busy {
                return;
            }
            st.input_service_busy = true;
            st.input_service_notice = Some((false, start_msg.into()));
            st.last_notice = Some(start_msg.into());
        }
        self.notify_ui();

        let handle = match service::start_elevated_service_action(owner_hwnd, install) {
            Ok(h) => h,
            Err(err) => {
                crate::diagnostics::warn("service", &err);
                {
                    let mut st = self.inner.lock().unwrap();
                    st.input_service_busy = false;
                    st.input_service_notice = Some((true, err.clone()));
                    st.last_notice = Some(err);
                }
                self.notify_ui();
                return;
            }
        };

        {
            let mut st = self.inner.lock().unwrap();
            st.input_service_notice = Some((false, "已获取管理员授权，正在配置并启动系统服务…".into()));
        }
        self.notify_ui();

        let coord = Arc::clone(self);
        let _ = std::thread::Builder::new()
            .name(if install { "magickvm-svc-install" } else { "magickvm-svc-uninstall" }.into())
            .spawn(move || {
                let res = service::wait_elevated_service_action(handle);
                coord.refresh_input_service_status(install);
                {
                    let mut st = coord.inner.lock().unwrap();
                    st.input_service_busy = false;
                    match res {
                        Ok(msg) => {
                            crate::diagnostics::info("service", &msg);
                            st.input_service_notice = Some((false, msg.clone()));
                            st.last_notice = Some(msg);
                        }
                        Err(err) => {
                            crate::diagnostics::warn("service", &err);
                            st.input_service_notice = Some((true, err.clone()));
                            st.last_notice = Some(err);
                        }
                    }
                }
                coord.notify_ui();
            });
    }

    pub fn refresh_input_service_status(&self, connect_if_running: bool) {
        let mut connect_err: Option<String> = None;
        if service::is_service_running() {
            if connect_if_running && !self.agent_client.is_connected() {
                if let Err(err) = self.agent_client.connect() {
                    crate::diagnostics::warn(
                        "service",
                        &format!("连接系统输入代理管道失败: {err}"),
                    );
                    connect_err = Some(err);
                }
            }
        } else {
            self.agent_client.disconnect();
        }
        let next_state = service::query_service_state(&self.agent_client);
        let outdated = self.agent_client.is_outdated();
        {
            let mut st = self.inner.lock().unwrap();
            st.input_service_state = next_state;
            if let Some(err) = connect_err {
                st.input_service_notice = Some((true, err));
            } else if outdated {
                let warn_msg = "检测到旧版系统输入服务仍在运行，请点击「更新 / 重装服务」升级至当前版本".to_string();
                st.input_service_notice = Some((true, warn_msg.clone()));
                st.last_notice = Some(warn_msg);
            } else if matches!(next_state, ServiceInstallState::RunningAndConnected) && !st.input_service_busy {
                st.input_service_notice = None;
            }
        }
        self.notify_ui();
    }

    pub fn export_diagnostic_logs(&self) -> Result<PathBuf, String> {
        let summary = self.build_runtime_summary();
        let res = if let Some(logger) = crate::diagnostics::global() {
            logger.export_diagnostic_zip(&default_downloads_dir(), &summary)
        } else {
            Err("诊断日志模块尚未初始化".into())
        };
        match &res {
            Ok(zip_path) => {
                let name = zip_path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("MagicKVM-diag.zip");
                self.inner.lock().unwrap().last_notice =
                    Some(format!("已导出诊断日志包至下载目录：{name}"));
                self.notify_ui();
            }
            Err(err) => {
                self.inner.lock().unwrap().last_notice = Some(format!("导出诊断日志失败：{err}"));
                self.notify_ui();
            }
        }
        res
    }

    fn startup_diag_note(&self, prefix: &str) -> String {
        let vb = self.display.virtual_bounds();
        let svc_state = service::query_service_state(&self.agent_client);
        format!(
            "{prefix}: ver={} virtual=({},{} {}x{}) service={svc_state:?}",
            env!("CARGO_PKG_VERSION"),
            vb.x.round() as i32,
            vb.y.round() as i32,
            vb.width.round() as i32,
            vb.height.round() as i32
        )
    }

    fn make_sampler_context_provider(self: &Arc<Self>) -> Arc<dyn Fn() -> String + Send + Sync> {
        let weak = Arc::downgrade(self);
        Arc::new(move || {
            let Some(coord) = weak.upgrade() else {
                return "role=released".into();
            };
            let st = coord.inner.lock().unwrap();
            let role = match &st.kvm_role {
                KvmRole::Idle => "idle",
                KvmRole::ControllingPeer(_) => "controlling",
                KvmRole::ControlledByPeer(_) => "controlled",
            };
            let session = match &st.session_state {
                NetworkSessionState::Idle => "idle",
                NetworkSessionState::Connecting { .. } => "connecting",
                NetworkSessionState::AwaitingPairing { .. } => "pairing",
                NetworkSessionState::Connected { .. } => "connected",
                NetworkSessionState::Error(_) => "error",
            };
            format!(
                "role={role} session={session} disc={} tx={} pins={} port={:?}",
                st.discovered_peers.len(),
                st.transfers.len(),
                st.pinned_count,
                st.listening_port
            )
        })
    }

    fn build_runtime_summary(&self) -> String {
        let pb = self.display.primary_bounds();
        let vb = self.display.virtual_bounds();
        let agent_stats = if self.agent_client.is_outdated() {
            "outdated-service".to_string()
        } else {
            self.agent_client
                .query_stats()
                .map(|s| s.format_summary())
                .unwrap_or_else(|| "disconnected".into())
        };
        let st = self.inner.lock().unwrap();
        let ips: Vec<String> = enumerate_local_ipv4().iter().map(|ip| ip.to_string()).collect();
        format!(
            "Version: {}\r\n\
             DeviceName: {}\r\n\
             ListeningPort: {:?}\r\n\
             LocalIPs: {}\r\n\
             SessionState: {:?}\r\n\
             KVMRole: {:?}\r\n\
             InputService: {:?}\r\n\
             InputAgentStats: {}\r\n\
             EdgeTowardsPeer: {:?}\r\n\
             PrimaryBounds: {},{} {}x{}\r\n\
             VirtualBounds: {},{} {}x{}\r\n\
             DiscoveredPeers: {}\r\n\
             Transfers: {}\r\n\
             PinnedWindows: {}",
            env!("CARGO_PKG_VERSION"),
            self.local_device_name,
            st.listening_port,
            ips.join(", "),
            st.session_state,
            st.kvm_role,
            st.input_service_state,
            agent_stats,
            st.edge_towards_peer,
            pb.x.round() as i32,
            pb.y.round() as i32,
            pb.width.round() as i32,
            pb.height.round() as i32,
            vb.x.round() as i32,
            vb.y.round() as i32,
            vb.width.round() as i32,
            vb.height.round() as i32,
            st.discovered_peers.len(),
            st.transfers.len(),
            st.pinned_count,
        )
    }

    pub fn set_screenshot_save_directory(&self, dir: PathBuf) {
        {
            let mut st = self.inner.lock().unwrap();
            st.screenshot_save_dir = dir;
            save_settings_locked(&self.config_dir, &st);
        }
        self.notify_ui();
    }

    pub fn reset_screenshot_directory(&self) {
        self.set_screenshot_save_directory(default_screenshots_dir());
    }

    pub fn reset_drop_directory(&self) {
        self.set_drop_directory(default_downloads_dir());
    }

    pub fn make_snip_callbacks(self: &Arc<Self>) -> snipaste::SnipCallbacks {
        let c_copy = Arc::clone(self);
        let c_color = Arc::clone(self);
        let c_share = Arc::clone(self);
        let c_save = Arc::clone(self);
        let c_pin = Arc::clone(self);
        let c_can = Arc::clone(self);
        snipaste::SnipCallbacks {
            on_copy_png: Arc::new(move |png| c_copy.handle_local_screenshot_copied(png)),
            on_copy_color: Arc::new(move |hex| c_color.handle_local_color_copied(hex)),
            on_share_png: Arc::new(move |png| c_share.handle_local_screenshot_shared(png)),
            on_save_png: Arc::new(move |png| c_save.handle_local_screenshot_saved(png)),
            on_pin_count_changed: Arc::new(move |cnt| {
                c_pin.inner.lock().unwrap().pinned_count = cnt;
                c_pin.notify_ui();
            }),
            can_share: Arc::new(move || {
                matches!(
                    c_can.inner.lock().unwrap().session_state,
                    NetworkSessionState::Connected { .. }
                )
            }),
        }
    }

    fn handle_local_screenshot_saved(&self, png_data: Vec<u8>) {
        let (auto_save, shot_dir, ui_hwnd) = {
            let st = self.inner.lock().unwrap();
            (st.auto_save_screenshot, st.screenshot_save_dir.clone(), st.ui_hwnd as HWND)
        };
        let _ = fs::create_dir_all(&shot_dir);
        if auto_save {
            let file_name = format!("MagicKVM-{}.png", &uuid::Uuid::new_v4().to_string()[..8]);
            let target = shot_dir.join(&file_name);
            if let Err(e) = fs::write(&target, &png_data) {
                self.inner.lock().unwrap().last_notice = Some(format!("自动保存截图失败: {e}"));
            } else {
                self.inner.lock().unwrap().last_notice = Some(format!("截图已自动保存：{}", target.display()));
            }
            self.notify_ui();
            return;
        }
        unsafe {
            if let Some(saved) = snipaste::save_png_dialog(ui_hwnd, &png_data, Some(&shot_dir)) {
                self.inner.lock().unwrap().last_notice = Some(format!("截图已保存：{}", saved.display()));
                self.notify_ui();
            }
        }
    }

    pub fn take_pending_remote_pins(&self) -> Vec<Vec<u8>> {
        let mut st = self.inner.lock().unwrap();
        std::mem::take(&mut st.pending_remote_pins)
    }

    fn handle_local_screenshot_copied(&self, png_data: Vec<u8>) {
        self.clipboard.apply_remote_image_png(&png_data);
        let (is_conn, clip_sync) = {
            let st = self.inner.lock().unwrap();
            (
                matches!(st.session_state, NetworkSessionState::Connected { .. }),
                st.clipboard_sync_enabled,
            )
        };
        if is_conn && clip_sync {
            self.network.send(WireMessage::ClipboardImagePNG(png_data));
            self.inner.lock().unwrap().last_notice =
                Some("已复制截图到本机与对端剪贴板（可直接粘贴）".into());
        } else {
            self.inner.lock().unwrap().last_notice = Some("已复制标注截图到剪贴板".into());
        }
        self.notify_ui();
    }

    fn handle_local_color_copied(&self, hex: String) {
        self.clipboard.apply_remote_text(&hex);
        let (is_conn, clip_sync) = {
            let st = self.inner.lock().unwrap();
            (
                matches!(st.session_state, NetworkSessionState::Connected { .. }),
                st.clipboard_sync_enabled,
            )
        };
        if is_conn && clip_sync {
            self.network.send(WireMessage::ClipboardText(hex.clone()));
            self.inner.lock().unwrap().last_notice = Some(format!("已复制色值 {hex} 到本机与对端剪贴板"));
        } else {
            self.inner.lock().unwrap().last_notice = Some(format!("已复制色值 {hex} 到剪贴板"));
        }
        self.notify_ui();
    }

    fn handle_local_screenshot_shared(&self, png_data: Vec<u8>) {
        self.clipboard.apply_remote_image_png(&png_data);
        let peer_name = {
            let st = self.inner.lock().unwrap();
            match &st.session_state {
                NetworkSessionState::Connected { remote_name, .. } => Some(remote_name.clone()),
                _ => None,
            }
        };
        if let Some(name) = peer_name {
            self.network.send(WireMessage::SharedScreenshot {
                png_data,
                auto_pin: true,
            });
            self.inner.lock().unwrap().last_notice =
                Some(format!("已将标注截图共享到 {name} 桌面并写入其剪贴板"));
        } else {
            self.inner.lock().unwrap().last_notice =
                Some("尚未连接对端设备，已先将截图复制到本机剪贴板".into());
        }
        self.notify_ui();
    }

    pub fn set_drop_directory(&self, dir: PathBuf) {
        {
            let mut st = self.inner.lock().unwrap();
            st.drop_dir = dir.clone();
            save_settings_locked(&self.config_dir, &st);
        }
        self.transfer.update_drop_dir(dir);
        self.notify_ui();
    }

    pub fn send_files(&self, paths: Vec<PathBuf>) {
        let is_connected = matches!(
            self.inner.lock().unwrap().session_state,
            NetworkSessionState::Connected { .. }
        );
        if !is_connected {
            self.inner.lock().unwrap().last_notice = Some("尚未连接对端设备，无法发送文件".into());
            self.notify_ui();
            return;
        }
        if let Err(e) = self.transfer.enqueue_send(&paths, TransferPurpose::DropZone) {
            self.inner.lock().unwrap().last_notice = Some(format!("发起传输失败: {e}"));
            self.notify_ui();
        }
    }

    pub fn handle_relay_drag_enter(&self, paths: Vec<PathBuf>, edge: ScreenEdge) {
        if paths.is_empty() {
            return;
        }
        self.update_edge_drop_anchor(None);
        self.post_force_hide_edge_overlay();
        // 注入 Esc 干净取消本机 OLE DoDragDrop 会话
        self.injector.inject_escape();

        let (is_connected, peer_name, prev_role) = {
            let st = self.inner.lock().unwrap();
            (
                matches!(st.session_state, NetworkSessionState::Connected { .. }),
                st.connected_peer_name.clone(),
                st.kvm_role.clone(),
            )
        };
        if !is_connected {
            return;
        }

        let mut pt = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
        unsafe {
            let _ = windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos(&mut pt);
        }
        let b = self.display.virtual_bounds();
        let norm = match edge {
            ScreenEdge::Left | ScreenEdge::Right => ((pt.y as f64 - b.min_y()) / b.height.max(1.0)).clamp(0.0, 1.0),
            ScreenEdge::Top | ScreenEdge::Bottom => ((pt.x as f64 - b.min_x()) / b.width.max(1.0)).clamp(0.0, 1.0),
        };

        match prev_role {
            KvmRole::ControlledByPeer(_) => {
                let is_multi = self.injector.is_multi_protocol();
                let parked = self.injector.end_remote_session();
                self.inner.lock().unwrap().kvm_role = KvmRole::Idle;
                if let Some((px, py)) = parked {
                    self.capture.hide_slave_cursor_until_local_move(px, py);
                }
                if is_multi {
                    self.network.send(WireMessage::LeaveRemoteEdge {
                        exit_edge: edge,
                        normalized_pos: norm,
                    });
                } else {
                    self.network.send(WireMessage::LeaveRemote {
                        normalized_pos: norm,
                    });
                }
            }
            _ => {
                self.capture.enter_remote_holding_left_button();
                self.inner.lock().unwrap().kvm_role = KvmRole::ControllingPeer(peer_name);
                self.network.send(WireMessage::EnterRemote {
                    return_edge: edge.opposite(),
                    normalized_pos: norm,
                });
            }
        }

        let batch_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let top_level_names: Vec<String> = paths
            .iter()
            .filter_map(|p| p.file_name().and_then(|s| s.to_str()).map(str::to_string))
            .collect();
        let total_bytes: u64 = paths
            .iter()
            .filter_map(|p| std::fs::metadata(p).ok().map(|m| m.len()))
            .sum();

        crate::diagnostics::info(
            "drag.relay",
            &format!("Windows 发起接力发送: id={} files={} bytes={total_bytes} edge={edge:?}", &batch_id[..8.min(batch_id.len())], top_level_names.len()),
        );
        self.network.send(WireMessage::DragRelayStart {
            batch_id: batch_id.clone(),
            top_level_names,
            total_bytes,
        });
        if let Err(e) = self
            .transfer
            .enqueue_send_with_id(&paths, TransferPurpose::DragRelay, Some(batch_id.clone()))
        {
            self.network.send(WireMessage::DragRelayCancel { batch_id });
            self.inner.lock().unwrap().last_notice = Some(format!("接力拖拽失败: {e}"));
        }
        self.notify_ui();
    }

    fn handle_drag_relay_files_ready(&self, paths: Vec<PathBuf>) {
        self.capture.set_dest_drag_relay_waiting(false);
        self.injector.set_drag_relay_receiving(false);
        let clip_enabled = self.inner.lock().unwrap().clipboard_sync_enabled;
        if clip_enabled {
            self.enqueue_remote_clipboard(ClipboardPayload::Files(paths.clone()));
        }
        let names: Vec<String> = paths
            .iter()
            .filter_map(|p| p.file_name().and_then(|s| s.to_str()).map(str::to_string))
            .collect();
        self.inner.lock().unwrap().last_notice = Some(format!(
            "已接收跨屏文件（可拖走浮卡或直接 Ctrl+V 粘贴）：{}",
            names.join("、")
        ));
        self.notify_ui();
    }

    fn handle_drag_relay_native_ended(&self, paths: Vec<PathBuf>) {
        self.capture.set_dest_drag_relay_waiting(false);
        let names: Vec<String> = paths
            .iter()
            .filter_map(|p| p.file_name().and_then(|s| s.to_str()).map(str::to_string))
            .collect();
        self.inner.lock().unwrap().last_notice = Some(format!(
            "已完成跨屏文件投递（同时已保留副本至接收目录）：{}",
            names.join("、")
        ));
        self.notify_ui();
    }

    pub fn sync_clipboard_now(&self) {
        let is_connected = matches!(
            self.inner.lock().unwrap().session_state,
            NetworkSessionState::Connected { .. }
        );
        if !is_connected {
            self.inner.lock().unwrap().last_notice = Some("尚未连接对端设备".into());
            self.notify_ui();
            return;
        }
        let sent = if let Some(payload) = self.clipboard.read_current_forced() {
            match payload {
                ClipboardPayload::Text(text) => {
                    self.network.send(WireMessage::ClipboardText(text));
                    true
                }
                ClipboardPayload::ImagePNG(png) => {
                    self.network.send(WireMessage::ClipboardImagePNG(png));
                    true
                }
                ClipboardPayload::Files(paths) => {
                    let _ = self.transfer.enqueue_send(&paths, TransferPurpose::ClipboardSync);
                    true
                }
            }
        } else {
            false
        };
        self.inner.lock().unwrap().last_notice = Some(if sent {
            "已立即同步当前剪贴板到对端设备".into()
        } else {
            "当前剪贴板无文本、图片或文件可同步".into()
        });
        self.notify_ui();
    }

    pub fn clear_completed_transfers(&self) {
        {
            let mut st = self.inner.lock().unwrap();
            st.transfers
                .retain(|r| r.status == TransferStatus::InProgress);
        }
        self.notify_ui();
    }

    pub fn force_return_local_control(&self, notice: Option<String>) {
        let prev_role = {
            let mut st = self.inner.lock().unwrap();
            let role = st.kvm_role.clone();
            st.kvm_role = KvmRole::Idle;
            if let Some(n) = notice {
                st.last_notice = Some(n);
            }
            role
        };
        match prev_role {
            KvmRole::ControllingPeer(_) => {
                self.capture.set_controlling_remote(false, None);
                self.network.send(WireMessage::LeaveRemote { normalized_pos: 0.5 });
            }
            KvmRole::ControlledByPeer(_) => {
                if let Some((px, py)) = self.injector.end_remote_session() {
                    self.capture.hide_slave_cursor_until_local_move(px, py);
                }
            }
            KvmRole::Idle => {}
        }
        self.push_clipboard_if_changed();
        self.notify_ui();
    }

    // MARK: - 内部回调处理

    fn handle_listening_port(&self, port: Option<u16>) {
        self.inner.lock().unwrap().listening_port = port;
        self.mdns.set_listening_port(port, enumerate_local_ipv4());
        self.notify_ui();
    }

    fn handle_discovered_peers(&self, peers: Vec<MdnsDiscoveredPeer>) {
        {
            let mut st = self.inner.lock().unwrap();
            if let Some(ref mut last) = st.last_connected_peer {
                if let Some(matched) = peers
                    .iter()
                    .find(|p| p.device_id.as_deref() == Some(last.device_id.as_str()))
                {
                    let next_host = Some(matched.addr.ip().to_string());
                    let next_port = Some(matched.addr.port());
                    if last.host != next_host
                        || last.port != next_port
                        || last.device_name != matched.device_name
                    {
                        last.host = next_host;
                        last.port = next_port;
                        last.device_name = matched.device_name.clone();
                        save_settings_locked(&self.config_dir, &st);
                    }
                }
            }
            st.discovered_peers = peers.clone();
        }
        for peer in &peers {
            self.network.refresh_reconnect_target_if_matching(
                peer.device_id.as_deref(),
                peer.addr,
                &peer.device_name,
            );
        }
        self.notify_ui();
    }

    fn handle_session_state(&self, state: NetworkSessionState) {
        let mut send_edge: Option<ScreenEdge> = None;
        let mut reset_reason: Option<String> = None;
        let mut connected_platform: Option<PeerPlatform> = None;
        let mut connected_flag = false;
        let mut seamless_relay_active: Option<bool> = None;

        {
            let mut st = self.inner.lock().unwrap();
            st.session_state = state.clone();
            match &state {
                NetworkSessionState::Connected {
                    remote_device_id,
                    remote_name,
                    remote_platform,
                    remote_protocol_version,
                    ..
                } => {
                    st.connected_peer_name = remote_name.clone();
                    st.connected_protocol_version = *remote_protocol_version;
                    st.last_notice = None;
                    connected_platform = Some(*remote_platform);
                    connected_flag = true;
                    seamless_relay_active = Some(st.seamless_drag_relay_enabled && *remote_protocol_version >= 3);
                    if st.did_initiate_conn {
                        send_edge = Some(st.edge_towards_peer);
                    }
                    st.did_initiate_conn = false;

                    let outgoing_ep = st.pending_outgoing_endpoint.take();
                    let mdns_ep = st
                        .discovered_peers
                        .iter()
                        .find(|p| p.device_id.as_deref() == Some(remote_device_id.as_str()))
                        .map(|p| (p.addr.ip().to_string(), p.addr.port()));
                    let prev_ep = st
                        .last_connected_peer
                        .as_ref()
                        .filter(|p| p.device_id == *remote_device_id)
                        .and_then(|p| p.host.clone().zip(p.port));
                    let (host, port) = match outgoing_ep.or(mdns_ep).or(prev_ep) {
                        Some((h, p)) => (Some(h), Some(p)),
                        None => (None, None),
                    };
                    let next_last = LastConnectedPeer {
                        device_id: remote_device_id.clone(),
                        device_name: remote_name.clone(),
                        host,
                        port,
                    };
                    if st.last_connected_peer.as_ref() != Some(&next_last) {
                        st.last_connected_peer = Some(next_last);
                        save_settings_locked(&self.config_dir, &st);
                    }
                }
                NetworkSessionState::Idle => {
                    st.did_initiate_conn = false;
                    st.connected_protocol_version = 2;
                    seamless_relay_active = Some(false);
                    reset_reason = Some("对端已断开连接".into());
                }
                NetworkSessionState::Error(msg) => {
                    st.did_initiate_conn = false;
                    st.connected_protocol_version = 2;
                    seamless_relay_active = Some(false);
                    reset_reason = Some(msg.clone());
                }
                _ => {}
            }
        }

        if let Some(plat) = connected_platform {
            self.injector.set_remote_platform(plat);
        }
        if let Some(relay_on) = seamless_relay_active {
            self.capture.set_seamless_drag_relay_active(relay_on);
            self.injector.set_seamless_drag_relay_active(relay_on);
        }
        if connected_flag {
            self.capture.set_connected(true);
            self.clipboard.mark_current_handled();
        }
        if let Some(edge) = send_edge {
            self.network.send(WireMessage::PeerEdgeConfig {
                edge_towards_peer: edge,
            });
        }
        if let Some(reason) = reset_reason {
            self.reset_kvm_and_transfers(&reason);
        }
        self.notify_ui();
    }

    fn handle_wire_message(&self, msg: WireMessage) {
        match msg {
            WireMessage::PeerEdgeConfig { edge_towards_peer } => {
                let opp = edge_towards_peer.opposite();
                {
                    let mut st = self.inner.lock().unwrap();
                    st.is_applying_remote_edge = true;
                    st.edge_towards_peer = opp;
                    save_settings_locked(&self.config_dir, &st);
                    st.is_applying_remote_edge = false;
                }
                self.capture.set_edge_towards_peer(opp);
                self.notify_ui();
            }
            WireMessage::EnterRemote {
                return_edge,
                normalized_pos,
            } => {
                self.capture.clear_slave_cursor_hide();
                self.capture.set_controlling_remote(false, None);
                self.capture.set_edge_towards_peer(return_edge);
                self.update_edge_drop_anchor(None);
                self.post_force_hide_edge_overlay();
                self.injector.begin_remote_session(return_edge, normalized_pos);
                {
                    let mut st = self.inner.lock().unwrap();
                    let name = st.connected_peer_name.clone();
                    st.edge_towards_peer = return_edge;
                    st.kvm_role = KvmRole::ControlledByPeer(name);
                }
                self.notify_ui();
            }
            WireMessage::EnterRemoteMulti {
                return_edge,
                exit_edges_mask,
                normalized_pos,
            } => {
                self.capture.clear_slave_cursor_hide();
                self.capture.set_controlling_remote(false, None);
                self.capture.set_edge_towards_peer(return_edge);
                self.update_edge_drop_anchor(None);
                self.post_force_hide_edge_overlay();
                self.injector
                    .begin_remote_session_multi(return_edge, exit_edges_mask, normalized_pos);
                {
                    let mut st = self.inner.lock().unwrap();
                    let name = st.connected_peer_name.clone();
                    st.edge_towards_peer = return_edge;
                    st.kvm_role = KvmRole::ControlledByPeer(name);
                }
                self.notify_ui();
            }
            WireMessage::LeaveRemote { normalized_pos } => {
                let (prev_role, edge) = {
                    let mut st = self.inner.lock().unwrap();
                    let prev = st.kvm_role.clone();
                    st.kvm_role = KvmRole::Idle;
                    (prev, st.edge_towards_peer)
                };
                match prev_role {
                    KvmRole::ControllingPeer(_) => {
                        let bounds = self.display.virtual_bounds();
                        let pt = entry_point(edge, normalized_pos, bounds, 12.0);
                        self.capture.set_controlling_remote(false, Some(pt));
                    }
                    KvmRole::ControlledByPeer(_) => {
                        if let Some((px, py)) = self.injector.end_remote_session() {
                            self.capture.hide_slave_cursor_until_local_move(px, py);
                        }
                    }
                    KvmRole::Idle => {}
                }
                self.notify_ui();
            }
            WireMessage::LeaveRemoteEdge {
                exit_edge: _,
                normalized_pos,
            } => {
                let (prev_role, edge) = {
                    let mut st = self.inner.lock().unwrap();
                    let prev = st.kvm_role.clone();
                    st.kvm_role = KvmRole::Idle;
                    (prev, st.edge_towards_peer)
                };
                match prev_role {
                    KvmRole::ControllingPeer(_) => {
                        let bounds = self.display.virtual_bounds();
                        let pt = entry_point(edge, normalized_pos, bounds, 12.0);
                        self.capture.set_controlling_remote(false, Some(pt));
                    }
                    KvmRole::ControlledByPeer(_) => {
                        if let Some((px, py)) = self.injector.end_remote_session() {
                            self.capture.hide_slave_cursor_until_local_move(px, py);
                        }
                    }
                    KvmRole::Idle => {}
                }
                self.notify_ui();
            }
            WireMessage::HidKey {
                key_code,
                is_down,
                is_repeat,
                flags,
            } => {
                let mut intercepted = false;
                let mut trigger_hwnd: HWND = std::ptr::null_mut();
                {
                    let mut st = self.inner.lock().unwrap();
                    if matches!(st.kvm_role, KvmRole::ControlledByPeer(_)) {
                        if !is_down && st.suppressed_remote_snip_kc == Some(key_code) {
                            st.suppressed_remote_snip_kc = None;
                            intercepted = true;
                        } else if is_down
                            && !is_repeat
                            && is_remote_screenshot_hotkey(key_code, flags, st.f1_screenshot_enabled)
                        {
                            st.suppressed_remote_snip_kc = Some(key_code);
                            trigger_hwnd = st.ui_hwnd as HWND;
                            intercepted = true;
                        }
                    }
                }
                if !trigger_hwnd.is_null() && !self.shutting_down.load(Ordering::SeqCst) {
                    unsafe {
                        let _ = PostMessageW(trigger_hwnd, WM_APP_TRIGGER_SNIP, 0, 0);
                    }
                }
                if !intercepted {
                    self.injector.handle(&msg);
                }
            }
            WireMessage::HidMouseMove { .. }
            | WireMessage::HidMouseButton { .. }
            | WireMessage::HidScroll { .. }
            | WireMessage::HidFlagsChanged { .. } => {
                self.injector.handle(&msg);
            }
            WireMessage::ClipboardText(text) => {
                if self.inner.lock().unwrap().clipboard_sync_enabled {
                    crate::diagnostics::record_clipboard_sync(text.len());
                    crate::diagnostics::info("clipboard", &format!("收到远端剪贴板文本: bytes={}", text.len()));
                    self.enqueue_remote_clipboard(ClipboardPayload::Text(text));
                }
            }
            WireMessage::ClipboardImagePNG(png_data) => {
                if self.inner.lock().unwrap().clipboard_sync_enabled {
                    crate::diagnostics::record_clipboard_sync(png_data.len());
                    crate::diagnostics::info("clipboard", &format!("收到远端剪贴板图片: bytes={}", png_data.len()));
                    self.enqueue_remote_clipboard(ClipboardPayload::ImagePNG(png_data));
                }
            }
            WireMessage::SharedScreenshot { png_data, auto_pin } => {
                self.enqueue_remote_clipboard(ClipboardPayload::ImagePNG(png_data.clone()));
                let (shot_dir, should_archive, should_pin, ui_hwnd) = {
                    let st = self.inner.lock().unwrap();
                    (
                        st.screenshot_save_dir.clone(),
                        st.archive_incoming_screenshot,
                        auto_pin && st.auto_pin_remote_screenshot,
                        st.ui_hwnd as HWND,
                    )
                };
                let mut notice = "收到对端共享截图，已写入系统剪贴板".to_string();
                if should_archive {
                    let _ = fs::create_dir_all(&shot_dir);
                    let file_name = format!(
                        "MagicKVM-{}.png",
                        &uuid::Uuid::new_v4().to_string()[..8]
                    );
                    if fs::write(shot_dir.join(&file_name), &png_data).is_ok() {
                        notice = format!(
                            "收到对端共享截图，已写入剪贴板并归档至 {file_name}"
                        );
                    }
                }
                {
                    let mut st = self.inner.lock().unwrap();
                    st.last_notice = Some(notice);
                    if should_pin {
                        st.pending_remote_pins.push(png_data);
                    }
                }
                if should_pin && !ui_hwnd.is_null() && !self.shutting_down.load(Ordering::SeqCst) {
                    unsafe {
                        let _ = PostMessageW(ui_hwnd, WM_APP_SHOW_REMOTE_PIN, 0, 0);
                    }
                }
                self.notify_ui();
            }
            WireMessage::TransferManifest(_)
            | WireMessage::TransferChunk { .. }
            | WireMessage::TransferItemFinish { .. }
            | WireMessage::TransferBatchComplete { .. }
            | WireMessage::TransferError { .. } => {
                self.transfer.handle_incoming_message(msg);
            }
            WireMessage::DragRelayStart {
                batch_id,
                top_level_names,
                total_bytes,
            } => {
                let is_controlled = matches!(self.inner.lock().unwrap().kvm_role, KvmRole::ControlledByPeer(_));
                let is_local_physical = !is_controlled;
                let (cx, cy) = if is_controlled {
                    self.injector.set_drag_relay_receiving(true);
                    self.injector.current_cursor_pos()
                } else {
                    self.capture.set_dest_drag_relay_waiting(true);
                    let mut pt = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
                    unsafe {
                        let _ = windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos(&mut pt);
                    }
                    (pt.x, pt.y)
                };
                crate::diagnostics::info(
                    "drag.relay",
                    &format!(
                        "Windows 收到接力起点: id={} files={} bytes={total_bytes} localHold={is_local_physical} pos=({cx},{cy})",
                        &batch_id[..8.min(batch_id.len())],
                        top_level_names.len()
                    ),
                );
                self.drag_relay.begin_receiving(
                    batch_id,
                    &top_level_names,
                    total_bytes,
                    cx,
                    cy,
                    is_local_physical,
                );
            }
            WireMessage::DragRelayCancel { batch_id } => {
                self.drag_relay.cancel(Some(&batch_id));
                self.injector.set_drag_relay_receiving(false);
                self.capture.set_dest_drag_relay_waiting(false);
            }
            WireMessage::HandshakeHello(_) | WireMessage::PairingDecision { .. } => {}
        }
    }

    fn handle_cross_to_remote(&self, normalized_offset: f64) {
        let (is_conn, return_edge, peer_name) = {
            let st = self.inner.lock().unwrap();
            (
                matches!(st.session_state, NetworkSessionState::Connected { .. }),
                st.edge_towards_peer.opposite(),
                st.connected_peer_name.clone(),
            )
        };
        if !is_conn {
            return;
        }
        self.capture.set_controlling_remote(true, None);
        self.inner.lock().unwrap().kvm_role = KvmRole::ControllingPeer(peer_name);
        crate::diagnostics::info("kvm.cross", &format!("主动切入对端: returnEdge={return_edge:?}"));
        self.network.send(WireMessage::EnterRemote {
            return_edge,
            normalized_pos: normalized_offset,
        });
        self.push_clipboard_if_changed();
        self.notify_ui();
    }

    fn handle_injector_return_edge(&self, normalized_offset: f64, parked: Option<(i32, i32)>) {
        self.inner.lock().unwrap().kvm_role = KvmRole::Idle;
        if let Some((px, py)) = parked {
            self.capture.hide_slave_cursor_until_local_move(px, py);
        }
        self.network.send(WireMessage::LeaveRemote {
            normalized_pos: normalized_offset,
        });
        self.push_clipboard_if_changed();
        self.notify_ui();
    }

    fn handle_injector_exit_edge(
        &self,
        exit_edge: ScreenEdge,
        normalized_offset: f64,
        parked: Option<(i32, i32)>,
    ) {
        self.inner.lock().unwrap().kvm_role = KvmRole::Idle;
        crate::diagnostics::info("kvm.cross", &format!("从机退回出口: exitEdge={exit_edge:?}"));
        if let Some((px, py)) = parked {
            self.capture.hide_slave_cursor_until_local_move(px, py);
        }
        self.network.send(WireMessage::LeaveRemoteEdge {
            exit_edge,
            normalized_pos: normalized_offset,
        });
        self.push_clipboard_if_changed();
        self.notify_ui();
    }

    fn push_clipboard_if_changed(&self) {
        if !self.inner.lock().unwrap().clipboard_sync_enabled {
            return;
        }
        if let Some(payload) = self.clipboard.read_changes_if_needed() {
            match payload {
                ClipboardPayload::Text(text) => {
                    let len = text.len();
                    crate::diagnostics::record_clipboard_sync(len);
                    crate::diagnostics::info("clipboard", &format!("发送剪贴板文本: bytes={len}"));
                    self.network.send(WireMessage::ClipboardText(text));
                }
                ClipboardPayload::ImagePNG(png) => {
                    let len = png.len();
                    crate::diagnostics::record_clipboard_sync(len);
                    crate::diagnostics::info("clipboard", &format!("发送剪贴板图片: bytes={len}"));
                    self.network.send(WireMessage::ClipboardImagePNG(png));
                }
                ClipboardPayload::Files(paths) => {
                    crate::diagnostics::info("clipboard", &format!("发送剪贴板文件: count={}", paths.len()));
                    let _ = self.transfer.enqueue_send(&paths, TransferPurpose::ClipboardSync);
                }
            }
        }
    }

    fn handle_transfer_progress(&self, rec: TransferProgressRecord) {
        if rec.direction == crate::transfer::TransferDirection::Receiving
            && rec.purpose == TransferPurpose::DragRelay
        {
            match &rec.status {
                TransferStatus::InProgress => {
                    self.drag_relay
                        .update_progress(&rec.id, rec.completed_bytes, rec.total_bytes);
                }
                TransferStatus::Completed => {
                    self.drag_relay
                        .complete_transfer(&rec.id, rec.saved_paths.clone());
                }
                TransferStatus::Failed(_) => {
                    self.drag_relay.fail_transfer(&rec.id);
                    self.injector.set_drag_relay_receiving(false);
                    self.capture.set_dest_drag_relay_waiting(false);
                }
            }
        }
        let mut status_note: Option<(bool, String)> = None;
        {
            let mut st = self.inner.lock().unwrap();
            let prev_status = st.transfers.iter().find(|r| r.id == rec.id).map(|r| r.status.clone());
            if prev_status.as_ref() != Some(&rec.status) {
                match &rec.status {
                    TransferStatus::Completed => {
                        status_note = Some((
                            false,
                            format!(
                                "文件传输完成: dir={:?} files={} bytes={}",
                                rec.direction,
                                rec.saved_paths.len(),
                                rec.total_bytes
                            ),
                        ));
                    }
                    TransferStatus::Failed(reason) => {
                        status_note = Some((
                            true,
                            format!(
                                "文件传输失败: dir={:?} bytes={} err={reason}",
                                rec.direction, rec.total_bytes
                            ),
                        ));
                    }
                    TransferStatus::InProgress => {}
                }
            }
            if let Some(existing) = st.transfers.iter_mut().find(|r| r.id == rec.id) {
                *existing = rec;
            } else {
                st.transfers.insert(0, rec);
            }
        }
        if let Some((is_err, msg)) = status_note {
            if is_err {
                crate::diagnostics::warn("transfer", &msg);
            } else {
                crate::diagnostics::info("transfer", &msg);
            }
        }
        self.notify_ui();
    }

    fn handle_receive_completed(&self, purpose: TransferPurpose, saved_paths: Vec<PathBuf>) {
        let clip_enabled = self.inner.lock().unwrap().clipboard_sync_enabled;
        match purpose {
            TransferPurpose::DropZone => {
                if clip_enabled {
                    self.enqueue_remote_clipboard(ClipboardPayload::Files(saved_paths.clone()));
                }
                let names: Vec<String> = saved_paths
                    .iter()
                    .filter_map(|p| p.file_name().and_then(|s| s.to_str()).map(str::to_string))
                    .collect();
                self.inner.lock().unwrap().last_notice = Some(format!(
                    "已接收并写入剪贴板（可直接 Ctrl+V 粘贴）：{}",
                    names.join("、")
                ));
            }
            TransferPurpose::ClipboardSync => {
                self.enqueue_remote_clipboard(ClipboardPayload::Files(saved_paths));
                self.inner.lock().unwrap().last_notice =
                    Some("已同步剪贴板文件（可直接 Ctrl+V 粘贴）".into());
            }
            TransferPurpose::DragRelay => {}
        }
        self.notify_ui();
    }

    fn reset_kvm_and_transfers(&self, reason: &str) {
        self.capture.set_connected(false);
        self.capture.set_dest_drag_relay_waiting(false);
        self.capture.clear_slave_cursor_hide();
        self.capture.set_controlling_remote(false, None);
        self.injector.set_drag_relay_receiving(false);
        let _ = self.injector.end_remote_session();
        self.drag_relay.cancel(None);
        self.update_edge_drop_anchor(None);
        self.post_force_hide_edge_overlay();
        self.inner.lock().unwrap().kvm_role = KvmRole::Idle;
        self.transfer.cancel_all_active(reason);
    }

    fn update_edge_drop_anchor(&self, anchor: Option<(ScreenEdge, i32, i32)>) {
        self.inner.lock().unwrap().edge_drop_anchor = anchor;
    }

    fn post_edge_overlay(&self, show: bool) {
        let hwnd = self.inner.lock().unwrap().ui_hwnd as HWND;
        if !hwnd.is_null() && !self.shutting_down.load(Ordering::SeqCst) {
            let msg = if show {
                WM_APP_EDGE_DROP_SHOW
            } else {
                WM_APP_EDGE_DROP_HIDE
            };
            unsafe {
                let _ = PostMessageW(hwnd, msg, 0, 0);
            }
        }
    }

    fn post_force_hide_edge_overlay(&self) {
        let hwnd = self.inner.lock().unwrap().ui_hwnd as HWND;
        if !hwnd.is_null() && !self.shutting_down.load(Ordering::SeqCst) {
            unsafe {
                let _ = PostMessageW(hwnd, WM_APP_EDGE_DROP_FORCE_HIDE, 0, 0);
            }
        }
    }

    fn notify_ui(&self) {
        let hwnd = self.inner.lock().unwrap().ui_hwnd as HWND;
        if !hwnd.is_null() && !self.shutting_down.load(Ordering::SeqCst) {
            unsafe {
                let _ = PostMessageW(hwnd, WM_APP_STATE_CHANGED, 0, 0);
            }
        }
    }
}

pub fn run_app() {
    // 在创建任何窗口或调用 OleInitialize 之前第一行锁定 Per-Monitor V2 DPI 感知
    display::init_per_monitor_dpi();
    gui::run_gui();
}

fn default_downloads_dir() -> PathBuf {
    if let Some(home) = std::env::var_os("USERPROFILE") {
        return PathBuf::from(home).join("Downloads");
    }
    std::env::temp_dir()
}

fn default_screenshots_dir() -> PathBuf {
    if let Some(home) = std::env::var_os("USERPROFILE") {
        return PathBuf::from(home).join("Pictures").join("MagicKVM");
    }
    std::env::temp_dir().join("MagicKVMScreenshots")
}

fn load_settings(dir: &PathBuf, default_downloads: &PathBuf, default_shots: &PathBuf) -> AppSettings {
    let file = dir.join("settings.json");
    if let Ok(raw) = fs::read_to_string(&file) {
        if let Ok(parsed) = serde_json::from_str::<AppSettings>(&raw) {
            return parsed;
        }
    }
    AppSettings {
        edge_towards_peer: ScreenEdge::Left,
        edge_drop_enabled: true,
        seamless_drag_relay_enabled: true,
        clipboard_sync_enabled: true,
        smart_modifier_mapping: true,
        f1_screenshot_enabled: false,
        auto_pin_remote_screenshot: true,
        auto_save_screenshot: false,
        archive_incoming_screenshot: true,
        auto_reconnect_enabled: true,
        diagnostic_logging_enabled: false,
        last_connected_peer: None,
        drop_dir: default_downloads.to_string_lossy().into_owned(),
        screenshot_save_dir: default_shots.to_string_lossy().into_owned(),
    }
}

fn save_settings_locked(dir: &PathBuf, st: &CoordinatorInner) {
    let settings = AppSettings {
        edge_towards_peer: st.edge_towards_peer,
        edge_drop_enabled: st.edge_drop_enabled,
        seamless_drag_relay_enabled: st.seamless_drag_relay_enabled,
        clipboard_sync_enabled: st.clipboard_sync_enabled,
        smart_modifier_mapping: st.smart_modifier_mapping,
        f1_screenshot_enabled: st.f1_screenshot_enabled,
        auto_pin_remote_screenshot: st.auto_pin_remote_screenshot,
        auto_save_screenshot: st.auto_save_screenshot,
        archive_incoming_screenshot: st.archive_incoming_screenshot,
        auto_reconnect_enabled: st.auto_reconnect_enabled,
        diagnostic_logging_enabled: st.diagnostic_logging_enabled,
        last_connected_peer: st.last_connected_peer.clone(),
        drop_dir: st.drop_dir.to_string_lossy().into_owned(),
        screenshot_save_dir: st.screenshot_save_dir.to_string_lossy().into_owned(),
    };
    if let Ok(json) = serde_json::to_string_pretty(&settings) {
        let _ = fs::write(dir.join("settings.json"), json);
    }
}

fn init_winsock() {
    unsafe {
        let mut data: WSADATA = std::mem::zeroed();
        let _ = WSAStartup(0x0202, &mut data);
    }
}

pub fn enumerate_local_ipv4() -> Vec<Ipv4Addr> {
    let mut candidates: Vec<(Ipv4Addr, u32)> = Vec::new();
    unsafe {
        let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
        let mut size = 16 * 1024u32;
        let mut buf = vec![0u8; size as usize];
        let ret = GetAdaptersAddresses(
            AF_INET as u32,
            flags,
            std::ptr::null_mut(),
            buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH,
            &mut size,
        );
        if ret == 111 {
            // ERROR_BUFFER_OVERFLOW
            buf.resize(size as usize, 0);
            if GetAdaptersAddresses(
                AF_INET as u32,
                flags,
                std::ptr::null_mut(),
                buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH,
                &mut size,
            ) != 0
            {
                return Vec::new();
            }
        } else if ret != 0 {
            return Vec::new();
        }

        let mut ptr = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
        while !ptr.is_null() {
            let adapter = &*ptr;
            // OperStatus == IfOperStatusUp (1)
            if adapter.OperStatus == 1 {
                let if_type = adapter.IfType;
                let mut ua = adapter.FirstUnicastAddress;
                while !ua.is_null() {
                    let addr = (*ua).Address.lpSockaddr;
                    if !addr.is_null() && (*addr).sa_family == AF_INET as u16 {
                        let sin = &*(addr as *const SOCKADDR_IN);
                        let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.S_un.S_addr));
                        candidates.push((ip, if_type));
                    }
                    ua = (*ua).Next;
                }
            }
            ptr = adapter.Next;
        }
    }
    filter_and_rank_local_ipv4(&candidates)
}

/// 过滤回环/链路本地/TUN 隧道及 Clash Fake-IP (198.18.0.0/15)，并优先排列物理网卡私网 LAN IP
pub fn filter_and_rank_local_ipv4(candidates: &[(Ipv4Addr, u32)]) -> Vec<Ipv4Addr> {
    const IF_TYPE_ETHERNET_CSMACD: u32 = 6;
    const IF_TYPE_SOFTWARE_LOOPBACK: u32 = 24;
    const IF_TYPE_IEEE80211: u32 = 71;
    const IF_TYPE_TUNNEL: u32 = 131;

    let mut tier0 = Vec::new(); // 物理有线/无线网卡的 RFC 1918 私网地址
    let mut tier1 = Vec::new(); // 其他物理有线/无线网卡地址
    let mut tier2 = Vec::new(); // 其他非隧道/非 Fake-IP 虚拟网卡地址

    for &(ip, if_type) in candidates {
        let oct = ip.octets();
        if ip.is_loopback()
            || ip.is_link_local()
            || ip.is_unspecified()
            || ip.is_multicast()
            || ip.is_broadcast()
            || (oct[0] == 198 && (oct[1] == 18 || oct[1] == 19))
            || if_type == IF_TYPE_SOFTWARE_LOOPBACK
            || if_type == IF_TYPE_TUNNEL
        {
            continue;
        }

        if tier0.contains(&ip) || tier1.contains(&ip) || tier2.contains(&ip) {
            continue;
        }

        let is_physical = if_type == IF_TYPE_ETHERNET_CSMACD || if_type == IF_TYPE_IEEE80211;
        let is_rfc1918 = oct[0] == 10
            || (oct[0] == 172 && (16..=31).contains(&oct[1]))
            || (oct[0] == 192 && oct[1] == 168);

        if is_physical && is_rfc1918 {
            tier0.push(ip);
        } else if is_physical {
            tier1.push(ip);
        } else {
            tier2.push(ip);
        }
    }

    tier0.extend(tier1);
    tier0.extend(tier2);
    tier0
}

fn is_remote_screenshot_hotkey(key_code: u16, flags: u64, f1_enabled: bool) -> bool {
    let has_ctrl = (flags & MAC_FLAG_CONTROL) != 0;
    let has_alt = (flags & MAC_FLAG_ALTERNATE) != 0;
    let has_cmd = (flags & MAC_FLAG_COMMAND) != 0;
    let has_shift = (flags & MAC_FLAG_SHIFT) != 0;
    if key_code == 0 && has_ctrl && has_alt && !has_cmd {
        return true;
    }
    if f1_enabled && key_code == 122 && !has_ctrl && !has_alt && !has_cmd && !has_shift {
        return true;
    }
    false
}

/// 安全调用 Win32 `DrawTextW`：
/// - 文本为空时直接跳过，避免 Rust 空 `Vec<u16>` 的悬垂指针（`0x2`）在 `cchText == 0` 时被 `USER32.dll!DrawTextW` 解引用导致 `0xC0000005` 崩溃；
/// - 末尾补 `\0` 终止符并传入不含 `\0` 的 UTF-16 长度。
pub(crate) unsafe fn draw_text_w_safe(
    hdc: windows_sys::Win32::Graphics::Gdi::HDC,
    text: &str,
    rect: &mut windows_sys::Win32::Foundation::RECT,
    format: u32,
) -> i32 {
    if text.is_empty() {
        return 0;
    }
    let mut wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let len = (wide.len() - 1) as i32;
    if len == 0 {
        return 0;
    }
    windows_sys::Win32::Graphics::Gdi::DrawTextW(hdc, wide.as_mut_ptr(), len, rect, format)
}

#[cfg(test)]
mod tests {
    use super::{draw_text_w_safe, filter_and_rank_local_ipv4};
    use std::net::Ipv4Addr;

    #[test]
    fn filters_clash_tun_fake_ip_and_prioritizes_physical_lan() {
        let candidates = vec![
            (Ipv4Addr::new(127, 0, 0, 1), 24),
            (Ipv4Addr::new(198, 18, 0, 1), 53),
            (Ipv4Addr::new(198, 19, 10, 1), 6),
            (Ipv4Addr::new(100, 64, 0, 5), 53),
            (Ipv4Addr::new(169, 254, 12, 34), 6),
            (Ipv4Addr::new(192, 168, 2, 250), 6),
            (Ipv4Addr::new(10, 0, 0, 8), 131),
        ];
        assert_eq!(
            filter_and_rank_local_ipv4(&candidates),
            vec![
                Ipv4Addr::new(192, 168, 2, 250),
                Ipv4Addr::new(100, 64, 0, 5),
            ]
        );
    }

    #[test]
    fn draw_text_w_safe_handles_empty_and_non_empty_text() {
        use windows_sys::Win32::Foundation::RECT;
        use windows_sys::Win32::Graphics::Gdi::{
            CreateCompatibleDC, DeleteDC, DT_END_ELLIPSIS, DT_LEFT, DT_NOPREFIX, DT_SINGLELINE,
            DT_VCENTER,
        };

        unsafe {
            let hdc = CreateCompatibleDC(std::ptr::null_mut());
            assert!(!hdc.is_null());

            let flags = DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS;
            let mut empty_rc = RECT {
                left: 0,
                top: 0,
                right: 200,
                bottom: 32,
            };
            assert_eq!(draw_text_w_safe(hdc, "", &mut empty_rc, flags), 0);

            let mut text_rc = RECT {
                left: 0,
                top: 0,
                right: 200,
                bottom: 32,
            };
            assert!(draw_text_w_safe(hdc, "MagicKVM 测试", &mut text_rc, flags) > 0);

            let _ = DeleteDC(hdc);
        }
    }
}
