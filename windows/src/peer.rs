use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use crate::crypto::{HandshakeHello, LocalIdentity, PeerPlatform, SessionCrypto, TrustedPeer, TrustedPeerStore};
use crate::protocol::{decode_wire_message, encode_wire_message, FrameChannel, FrameCodec, WireMessage};

pub const DEFAULT_PORT: u16 = 52525;

const RECONNECT_BACKOFF_SECS: [u64; 4] = [2, 4, 8, 15];

/// 断线自动重连指数退避等待秒数（2s -> 4s -> 8s -> 15s）
pub fn reconnect_backoff_secs(attempt: usize) -> u64 {
    RECONNECT_BACKOFF_SECS[attempt.min(RECONNECT_BACKOFF_SECS.len() - 1)]
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkSessionState {
    Idle,
    Connecting { target_name: String },
    AwaitingPairing {
        remote_device_id: String,
        remote_name: String,
        remote_platform: PeerPlatform,
        remote_public_key: String,
        remote_protocol_version: i32,
        pairing_code: String,
        local_accepted: bool,
        remote_accepted: bool,
    },
    Connected {
        remote_device_id: String,
        remote_name: String,
        remote_platform: PeerPlatform,
        remote_public_key: String,
        remote_protocol_version: i32,
    },
    Error(String),
}

pub trait PeerObserver: Send + Sync {
    fn on_listening_port(&self, port: Option<u16>);
    fn on_session_state(&self, state: NetworkSessionState);
    fn on_message(&self, msg: WireMessage);
}

struct SendQueueState {
    high_priority: VecDeque<WireMessage>,
    closed: bool,
    handshake_completed: bool,
}

pub struct PeerConnection {
    stream: TcpStream,
    crypto: Mutex<SessionCrypto>,
    send_state: Mutex<SendQueueState>,
    send_cv: Condvar,
    bulk_producer: Arc<dyn Fn() -> Option<WireMessage> + Send + Sync>,
    closed: AtomicBool,
}

impl PeerConnection {
    pub fn start(
        stream: TcpStream,
        local_identity: LocalIdentity,
        trusted_store: Arc<TrustedPeerStore>,
        bulk_producer: Arc<dyn Fn() -> Option<WireMessage> + Send + Sync>,
        on_handshake: impl FnOnce(HandshakeHello, String, bool) + Send + 'static,
        on_message: impl Fn(WireMessage) + Send + Sync + 'static,
        on_closed: impl FnOnce(Option<String>) + Send + 'static,
    ) -> Result<Arc<Self>, String> {
        stream
            .set_nodelay(true)
            .map_err(|e| format!("设置 TCP_NODELAY 失败: {e}"))?;
        {
            let sock_ref = socket2::SockRef::from(&stream);
            let keepalive = socket2::TcpKeepalive::new()
                .with_time(Duration::from_secs(5))
                .with_interval(Duration::from_secs(2));
            let _ = sock_ref.set_tcp_keepalive(&keepalive);
        }
        let read_stream = stream
            .try_clone()
            .map_err(|e| format!("克隆 TCP 句柄失败: {e}"))?;

        let crypto = SessionCrypto::new(local_identity);
        let local_hello = crypto.make_local_hello();

        let conn = Arc::new(Self {
            stream,
            crypto: Mutex::new(crypto),
            send_state: Mutex::new(SendQueueState {
                high_priority: VecDeque::from([WireMessage::HandshakeHello(local_hello)]),
                closed: false,
                handshake_completed: false,
            }),
            send_cv: Condvar::new(),
            bulk_producer,
            closed: AtomicBool::new(false),
        });

        // 写线程：阻塞在 Condvar，合并高优 HID 位移并单次批量加密写
        let writer_conn = Arc::clone(&conn);
        thread::Builder::new()
            .name("magickvm-peer-writer".into())
            .spawn(move || {
                writer_conn.writer_loop();
            })
            .map_err(|e| format!("启动写线程失败: {e}"))?;

        // 读线程：阻塞在 TcpStream::read，拆包解密并回调上层
        let reader_conn = Arc::clone(&conn);
        thread::Builder::new()
            .name("magickvm-peer-reader".into())
            .spawn(move || {
                reader_conn.reader_loop(read_stream, trusted_store, on_handshake, on_message, on_closed);
            })
            .map_err(|e| format!("启动读线程失败: {e}"))?;

        Ok(conn)
    }

    pub fn send(&self, msg: WireMessage) {
        if matches!(msg, WireMessage::HidMouseMove { .. }) {
            crate::diagnostics::record_mouse_move_sent();
        }
        let mut st = self.send_state.lock().unwrap();
        if st.closed {
            return;
        }
        if let Some(last) = st.high_priority.back_mut() {
            match (last, &msg) {
                (
                    WireMessage::HidMouseMove {
                        dx: ldx,
                        dy: ldy,
                        button_mask: lmask,
                    },
                    WireMessage::HidMouseMove {
                        dx,
                        dy,
                        button_mask,
                    },
                ) if *lmask == *button_mask => {
                    crate::diagnostics::record_mouse_move_coalesced_sent();
                    *ldx += dx;
                    *ldy += dy;
                    self.send_cv.notify_one();
                    return;
                }
                (
                    WireMessage::HidScroll {
                        dx: ldx,
                        dy: ldy,
                        is_continuous: lcont,
                        flags: lflags,
                    },
                    WireMessage::HidScroll {
                        dx,
                        dy,
                        is_continuous,
                        flags,
                    },
                ) if *lcont == *is_continuous && *lflags == *flags => {
                    *ldx += dx;
                    *ldy += dy;
                    self.send_cv.notify_one();
                    return;
                }
                _ => {}
            }
        }
        st.high_priority.push_back(msg);
        self.send_cv.notify_one();
    }

    pub fn notify_bulk_available(&self) {
        self.send_cv.notify_one();
    }

    pub fn close(&self) {
        if self.closed.swap(true, Ordering::SeqCst) {
            return;
        }
        {
            let mut st = self.send_state.lock().unwrap();
            st.closed = true;
            st.high_priority.clear();
        }
        self.send_cv.notify_all();
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }

    fn writer_loop(&self) {
        let mut write_stream = match self.stream.try_clone() {
            Ok(s) => s,
            Err(_) => {
                self.close();
                return;
            }
        };

        let mut batch_bytes = Vec::with_capacity(64 * 1024);
        loop {
            let messages: Vec<WireMessage>;
            {
                let mut st = self.send_state.lock().unwrap();
                loop {
                    if st.closed {
                        return;
                    }
                    if !st.high_priority.is_empty() {
                        messages = st.high_priority.drain(..).collect();
                        break;
                    }
                    if st.handshake_completed {
                        // 释放锁再去拉取大文件块，防止死锁
                        drop(st);
                        if let Some(bulk_msg) = (self.bulk_producer)() {
                            messages = vec![bulk_msg];
                            break;
                        }
                        st = self.send_state.lock().unwrap();
                        if st.closed || !st.high_priority.is_empty() {
                            continue;
                        }
                    }
                    st = self.send_cv.wait(st).unwrap();
                }
            }

            batch_bytes.clear();
            for msg in messages {
                let encoded = match encode_wire_message(&msg) {
                    Ok(v) => v,
                    Err(_) => {
                        self.close();
                        return;
                    }
                };
                let ch = msg.channel();
                let payload = if ch == FrameChannel::Handshake {
                    encoded
                } else {
                    let crypto = self.crypto.lock().unwrap();
                    match crypto.encrypt(&encoded) {
                        Ok(c) => c,
                        Err(_) => {
                            self.close();
                            return;
                        }
                    }
                };
                match FrameCodec::pack(ch, &payload) {
                    Ok(frame) => batch_bytes.extend_from_slice(&frame),
                    Err(_) => {
                        self.close();
                        return;
                    }
                }
            }

            if !batch_bytes.is_empty() && write_stream.write_all(&batch_bytes).is_err() {
                self.close();
                return;
            }
        }
    }

    fn reader_loop(
        &self,
        mut read_stream: TcpStream,
        trusted_store: Arc<TrustedPeerStore>,
        on_handshake: impl FnOnce(HandshakeHello, String, bool),
        on_message: impl Fn(WireMessage),
        on_closed: impl FnOnce(Option<String>),
    ) {
        let mut codec = FrameCodec::new();
        let mut buf = vec![0u8; 256 * 1024];
        let mut handshake_cb = Some(on_handshake);
        let mut handshake_done = false;
        let mut exit_err: Option<String> = None;

        loop {
            match read_stream.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    let frames = match codec.append(&buf[..n]) {
                        Ok(f) => f,
                        Err(e) => {
                            exit_err = Some(format!("协议拆包失败: {e}"));
                            break;
                        }
                    };
                    crate::diagnostics::record_frame_batch(frames.len());
                    let mut batch_msgs: Vec<WireMessage> = Vec::with_capacity(frames.len());
                    for frame in frames {
                        if frame.channel == FrameChannel::Handshake {
                            if handshake_done {
                                exit_err = Some("收到重复明文握手帧".into());
                                break;
                            }
                            let msg = match decode_wire_message(&frame.payload) {
                                Ok(m) => m,
                                Err(e) => {
                                    exit_err = Some(format!("解析握手帧失败: {e}"));
                                    break;
                                }
                            };
                            let WireMessage::HandshakeHello(remote_hello) = msg else {
                                exit_err = Some("非法握手载荷".into());
                                break;
                            };
                            let code = {
                                let mut crypto = self.crypto.lock().unwrap();
                                match crypto.process_remote_hello(remote_hello.clone()) {
                                    Ok(c) => c,
                                    Err(e) => {
                                        exit_err = Some(format!("密钥协商失败: {e}"));
                                        break;
                                    }
                                }
                            };
                            handshake_done = true;
                            {
                                let mut st = self.send_state.lock().unwrap();
                                st.handshake_completed = true;
                            }
                            self.send_cv.notify_one();

                            let auto_trusted = trusted_store.is_trusted(
                                &remote_hello.device_id,
                                &remote_hello.identity_public_key_base64,
                            );
                            if let Some(cb) = handshake_cb.take() {
                                cb(remote_hello, code, auto_trusted);
                            }
                        } else {
                            if !handshake_done {
                                exit_err = Some("未完成握手即收到加密帧".into());
                                break;
                            }
                            let plaintext = {
                                let crypto = self.crypto.lock().unwrap();
                                match crypto.decrypt(&frame.payload) {
                                    Ok(p) => p,
                                    Err(e) => {
                                        exit_err = Some(format!("解密失败: {e}"));
                                        break;
                                    }
                                }
                            };
                            match decode_wire_message(&plaintext) {
                                Ok(msg) => push_coalescing_hid(&mut batch_msgs, msg),
                                Err(e) => {
                                    exit_err = Some(format!("消息解码失败: {e}"));
                                    break;
                                }
                            }
                        }
                    }
                    if exit_err.is_some() {
                        break;
                    }
                    for msg in batch_msgs {
                        on_message(msg);
                    }
                }
                Err(e) => {
                    if !self.closed.load(Ordering::SeqCst) {
                        exit_err = Some(format!("连接读取异常: {e}"));
                    }
                    break;
                }
            }
        }

        self.close();
        on_closed(exit_err);
    }
}

fn push_coalescing_hid(batch: &mut Vec<WireMessage>, msg: WireMessage) {
    if matches!(msg, WireMessage::HidMouseMove { .. }) {
        crate::diagnostics::record_mouse_move_recv();
    }
    if let Some(last) = batch.last_mut() {
        match (last, &msg) {
            (
                WireMessage::HidMouseMove {
                    dx: ldx,
                    dy: ldy,
                    button_mask: lm,
                },
                WireMessage::HidMouseMove {
                    dx,
                    dy,
                    button_mask: m,
                },
            ) if lm == m => {
                crate::diagnostics::record_mouse_move_coalesced_recv();
                *ldx += dx;
                *ldy += dy;
                return;
            }
            (
                WireMessage::HidScroll {
                    dx: ldx,
                    dy: ldy,
                    is_continuous: lc,
                    flags: lf,
                },
                WireMessage::HidScroll {
                    dx,
                    dy,
                    is_continuous: c,
                    flags: f,
                },
            ) if lc == c && lf == f => {
                *ldx += dx;
                *ldy += dy;
                return;
            }
            _ => {}
        }
    }
    batch.push(msg);
}

#[derive(Debug, Clone)]
enum OutgoingTarget {
    Addr(SocketAddr, String),
    HostPort(String, u16, String),
}

impl OutgoingTarget {
    fn display_name(&self) -> &str {
        match self {
            OutgoingTarget::Addr(_, name) => name,
            OutgoingTarget::HostPort(_, _, name) => name,
        }
    }

    fn dial(&self) -> std::io::Result<TcpStream> {
        match self {
            OutgoingTarget::Addr(addr, _) => TcpStream::connect(*addr),
            OutgoingTarget::HostPort(host, port, _) => TcpStream::connect((host.as_str(), *port)),
        }
    }
}

struct ManagerInner {
    active_conn: Option<Arc<PeerConnection>>,
    session_state: NetworkSessionState,
    bulk_producer: Option<Arc<dyn Fn() -> Option<WireMessage> + Send + Sync>>,
    listener_stop: Option<Arc<AtomicBool>>,
    listening_port: Option<u16>,
    last_outgoing_target: Option<OutgoingTarget>,
    last_connected_device_id: Option<String>,
    was_connected_once: bool,
    auto_reconnect_active: bool,
    reconnect_attempt: usize,
}

pub struct PeerNetworkManager {
    pub local_identity: LocalIdentity,
    pub trusted_store: Arc<TrustedPeerStore>,
    observer: Arc<dyn PeerObserver>,
    inner: Mutex<ManagerInner>,
    auto_reconnect_enabled: AtomicBool,
    reconnect_signal: Arc<(Mutex<(u64, u64)>, Condvar)>,
}

impl PeerNetworkManager {
    pub fn new(
        local_identity: LocalIdentity,
        trusted_store: Arc<TrustedPeerStore>,
        observer: Arc<dyn PeerObserver>,
    ) -> Arc<Self> {
        Arc::new(Self {
            local_identity,
            trusted_store,
            observer,
            inner: Mutex::new(ManagerInner {
                active_conn: None,
                session_state: NetworkSessionState::Idle,
                bulk_producer: None,
                listener_stop: None,
                listening_port: None,
                last_outgoing_target: None,
                last_connected_device_id: None,
                was_connected_once: false,
                auto_reconnect_active: false,
                reconnect_attempt: 0,
            }),
            auto_reconnect_enabled: AtomicBool::new(true),
            reconnect_signal: Arc::new((Mutex::new((0, 0)), Condvar::new())),
        })
    }

    pub fn set_auto_reconnect_enabled(&self, enabled: bool) {
        self.auto_reconnect_enabled.store(enabled, Ordering::SeqCst);
        if !enabled {
            let mut st = self.inner.lock().unwrap();
            st.auto_reconnect_active = false;
            st.reconnect_attempt = 0;
            self.bump_reconnect_generation();
        }
    }

    pub fn trigger_immediate_reconnect(&self) {
        if !self.auto_reconnect_enabled.load(Ordering::SeqCst) {
            return;
        }
        let is_reconnecting = {
            let st = self.inner.lock().unwrap();
            st.auto_reconnect_active && st.active_conn.is_none() && st.last_outgoing_target.is_some()
        };
        if is_reconnecting {
            let (lock, cv) = &*self.reconnect_signal;
            let mut sig = lock.lock().unwrap();
            sig.1 = sig.1.wrapping_add(1);
            cv.notify_all();
        }
    }

    pub fn restore_reconnect_target(
        self: &Arc<Self>,
        device_id: String,
        device_name: String,
        host: Option<String>,
        port: Option<u16>,
    ) {
        if !self.auto_reconnect_enabled.load(Ordering::SeqCst) {
            return;
        }
        let valid_target = match (host, port) {
            (Some(h), Some(p)) if !h.trim().is_empty() && p > 0 => {
                Some(OutgoingTarget::HostPort(h.trim().to_string(), p, device_name.clone()))
            }
            _ => None,
        };

        let mut spawn_info: Option<(u64, OutgoingTarget, NetworkSessionState)> = None;
        {
            let mut st = self.inner.lock().unwrap();
            if st.active_conn.is_some() {
                return;
            }
            st.last_connected_device_id = Some(device_id);
            st.was_connected_once = true;
            st.auto_reconnect_active = true;
            st.reconnect_attempt = 0;

            if let Some(target) = valid_target {
                st.last_outgoing_target = Some(target.clone());
                let my_gen = self.bump_reconnect_generation();
                let next_state = NetworkSessionState::Connecting {
                    target_name: format!("正在重连 {device_name}…"),
                };
                st.session_state = next_state.clone();
                spawn_info = Some((my_gen, target, next_state));
            } else {
                st.last_outgoing_target = None;
            }
        }

        if let Some((my_gen, target, next_state)) = spawn_info {
            self.observer.on_session_state(next_state);
            Self::spawn_reconnect_worker(Arc::clone(self), my_gen, target, 0, true);
        }
    }

    pub fn refresh_reconnect_target_if_matching(
        self: &Arc<Self>,
        device_id: Option<&str>,
        addr: SocketAddr,
        device_name: &str,
    ) {
        if !self.auto_reconnect_enabled.load(Ordering::SeqCst) {
            return;
        }
        enum MatchAction {
            None,
            WakeExisting,
            SpawnNew(u64, OutgoingTarget, NetworkSessionState),
        }

        let action = {
            let mut st = self.inner.lock().unwrap();
            if !st.auto_reconnect_active || st.active_conn.is_some() {
                MatchAction::None
            } else {
                let id_match = match (device_id, st.last_connected_device_id.as_deref()) {
                    (Some(a), Some(b)) => a == b,
                    _ => false,
                };
                if id_match {
                    let had_target = st.last_outgoing_target.is_some();
                    let target = OutgoingTarget::Addr(addr, device_name.to_string());
                    st.last_outgoing_target = Some(target.clone());
                    if had_target {
                        MatchAction::WakeExisting
                    } else {
                        st.reconnect_attempt = 0;
                        let my_gen = self.bump_reconnect_generation();
                        let next_state = NetworkSessionState::Connecting {
                            target_name: format!("正在重连 {device_name}…"),
                        };
                        st.session_state = next_state.clone();
                        MatchAction::SpawnNew(my_gen, target, next_state)
                    }
                } else {
                    MatchAction::None
                }
            }
        };

        match action {
            MatchAction::None => {}
            MatchAction::WakeExisting => {
                self.trigger_immediate_reconnect();
            }
            MatchAction::SpawnNew(my_gen, target, next_state) => {
                self.observer.on_session_state(next_state);
                Self::spawn_reconnect_worker(Arc::clone(self), my_gen, target, 0, true);
            }
        }
    }

    fn bump_reconnect_generation(&self) -> u64 {
        let (lock, cv) = &*self.reconnect_signal;
        let mut sig = lock.lock().unwrap();
        sig.0 = sig.0.wrapping_add(1);
        cv.notify_all();
        sig.0
    }

    pub fn set_bulk_producer(&self, producer: Arc<dyn Fn() -> Option<WireMessage> + Send + Sync>) {
        let mut st = self.inner.lock().unwrap();
        st.bulk_producer = Some(producer);
    }

    pub fn notify_bulk_available(&self) {
        let conn = {
            let st = self.inner.lock().unwrap();
            st.active_conn.clone()
        };
        if let Some(c) = conn {
            c.notify_bulk_available();
        }
    }

    pub fn start_listener(self: &Arc<Self>, preferred_port: u16) {
        let listener = TcpListener::bind(("0.0.0.0", preferred_port))
            .or_else(|_| TcpListener::bind(("0.0.0.0", 0)));
        match listener {
            Ok(l) => {
                let port = l.local_addr().map(|a| a.port()).ok();
                let stop_flag = Arc::new(AtomicBool::new(false));
                {
                    let mut st = self.inner.lock().unwrap();
                    st.listener_stop = Some(Arc::clone(&stop_flag));
                    st.listening_port = port;
                }
                self.observer.on_listening_port(port);
                let mgr = Arc::clone(self);
                let _ = thread::Builder::new()
                    .name("magickvm-tcp-accept".into())
                    .spawn(move || {
                        for incoming in l.incoming() {
                            if stop_flag.load(Ordering::SeqCst) {
                                break;
                            }
                            if let Ok(stream) = incoming {
                                let peer_label = stream
                                    .peer_addr()
                                    .map(|a| a.to_string())
                                    .unwrap_or_else(|_| "局域网来访设备".into());
                                mgr.attach_incoming_stream(stream, peer_label);
                            }
                        }
                    });
            }
            Err(e) => {
                self.set_state(NetworkSessionState::Error(format!("监听端口启动失败: {e}")));
                self.observer.on_listening_port(None);
            }
        }
    }

    pub fn connect_addr(self: &Arc<Self>, addr: SocketAddr, target_name: String) {
        let target = OutgoingTarget::Addr(addr, target_name.clone());
        {
            let mut st = self.inner.lock().unwrap();
            st.last_outgoing_target = Some(target.clone());
            st.was_connected_once = false;
            st.auto_reconnect_active = false;
            st.reconnect_attempt = 0;
        }
        let _ = self.bump_reconnect_generation();
        self.set_state(NetworkSessionState::Connecting {
            target_name: target_name.clone(),
        });
        let mgr = Arc::clone(self);
        let _ = thread::Builder::new()
            .name("magickvm-tcp-connect".into())
            .spawn(move || match target.dial() {
                Ok(stream) => mgr.attach_stream(stream, target_name),
                Err(e) => mgr.set_state(NetworkSessionState::Error(format!("连接失败: {e}"))),
            });
    }

    pub fn connect_host_port(self: &Arc<Self>, host: &str, port: u16) {
        let host = host.trim().to_string();
        if host.is_empty() {
            self.set_state(NetworkSessionState::Error("IP 地址不能为空".into()));
            return;
        }
        let target_name = format!("{host}:{port}");
        let target = OutgoingTarget::HostPort(host, port, target_name.clone());
        {
            let mut st = self.inner.lock().unwrap();
            st.last_outgoing_target = Some(target.clone());
            st.was_connected_once = false;
            st.auto_reconnect_active = false;
            st.reconnect_attempt = 0;
        }
        let _ = self.bump_reconnect_generation();
        self.set_state(NetworkSessionState::Connecting {
            target_name: target_name.clone(),
        });
        let mgr = Arc::clone(self);
        let _ = thread::Builder::new()
            .name("magickvm-tcp-connect".into())
            .spawn(move || match target.dial() {
                Ok(stream) => mgr.attach_stream(stream, target_name),
                Err(e) => mgr.set_state(NetworkSessionState::Error(format!("连接失败: {e}"))),
            });
    }

    pub fn disconnect(&self) {
        let old = {
            let mut st = self.inner.lock().unwrap();
            st.session_state = NetworkSessionState::Idle;
            st.last_outgoing_target = None;
            st.last_connected_device_id = None;
            st.was_connected_once = false;
            st.auto_reconnect_active = false;
            st.reconnect_attempt = 0;
            st.active_conn.take()
        };
        let _ = self.bump_reconnect_generation();
        if let Some(c) = old {
            c.close();
        }
        self.observer.on_session_state(NetworkSessionState::Idle);
    }

    pub fn respond_to_pairing(&self, accepted: bool) {
        enum Action {
            None,
            Reject { conn: Arc<PeerConnection>, remote_name: String },
            Accept { conn: Arc<PeerConnection>, next_state: NetworkSessionState },
            TrustAndConnect {
                conn: Arc<PeerConnection>,
                peer: TrustedPeer,
                platform: PeerPlatform,
                protocol_version: i32,
            },
        }

        let action = {
            let mut st = self.inner.lock().unwrap();
            let Some(conn) = st.active_conn.clone() else {
                return;
            };
            match st.session_state.clone() {
                NetworkSessionState::AwaitingPairing {
                    remote_device_id,
                    remote_name,
                    remote_platform,
                    remote_public_key,
                    remote_protocol_version,
                    pairing_code,
                    remote_accepted,
                    ..
                } => {
                    if !accepted {
                        st.active_conn = None;
                        st.last_outgoing_target = None;
                        st.was_connected_once = false;
                        st.auto_reconnect_active = false;
                        st.reconnect_attempt = 0;
                        let _ = self.bump_reconnect_generation();
                        Action::Reject { conn, remote_name }
                    } else if remote_accepted {
                        Action::TrustAndConnect {
                            conn,
                            peer: TrustedPeer {
                                device_id: remote_device_id,
                                device_name: remote_name,
                                identity_public_key_base64: remote_public_key,
                                added_at: 0.0,
                                last_seen_at: 0.0,
                            },
                            platform: remote_platform,
                            protocol_version: remote_protocol_version,
                        }
                    } else {
                        let next_state = NetworkSessionState::AwaitingPairing {
                            remote_device_id,
                            remote_name,
                            remote_platform,
                            remote_public_key,
                            remote_protocol_version,
                            pairing_code,
                            local_accepted: true,
                            remote_accepted: false,
                        };
                        st.session_state = next_state.clone();
                        Action::Accept { conn, next_state }
                    }
                }
                _ => Action::None,
            }
        };

        if matches!(action, Action::TrustAndConnect { .. }) {
            // Note: finalize_trust clears auto-reconnect state cleanly
        }
        match action {
            Action::None => {}
            Action::Reject { conn, remote_name } => {
                conn.send(WireMessage::PairingDecision { accepted: false });
                conn.close();
                self.set_state(NetworkSessionState::Error(format!("已拒绝与 {remote_name} 配对")));
            }
            Action::Accept { conn, next_state } => {
                conn.send(WireMessage::PairingDecision { accepted: true });
                self.observer.on_session_state(next_state);
            }
            Action::TrustAndConnect { conn, peer, platform, protocol_version } => {
                conn.send(WireMessage::PairingDecision { accepted: true });
                self.finalize_trust(peer, platform, protocol_version);
            }
        }
    }

    pub fn send(&self, msg: WireMessage) {
        let conn = {
            let st = self.inner.lock().unwrap();
            if matches!(st.session_state, NetworkSessionState::Connected { .. }) {
                st.active_conn.clone()
            } else {
                None
            }
        };
        if let Some(c) = conn {
            c.send(msg);
        }
    }

    fn attach_stream(self: &Arc<Self>, stream: TcpStream, target_name: String) {
        let bulk_producer = {
            let st = self.inner.lock().unwrap();
            st.bulk_producer
                .clone()
                .unwrap_or_else(|| Arc::new(|| None))
        };
        self.set_state(NetworkSessionState::Connecting { target_name });

        let mgr_hs = Arc::clone(self);
        let mgr_msg = Arc::clone(self);
        let mgr_close = Arc::clone(self);

        let conn_holder: Arc<Mutex<Option<Arc<PeerConnection>>>> = Arc::new(Mutex::new(None));
        let holder_hs = Arc::clone(&conn_holder);
        let holder_msg = Arc::clone(&conn_holder);
        let holder_close = Arc::clone(&conn_holder);

        let conn_res = PeerConnection::start(
            stream,
            self.local_identity.clone(),
            Arc::clone(&self.trusted_store),
            bulk_producer,
            move |remote_hello, pairing_code, auto_trusted| {
                let my_ptr = holder_hs.lock().unwrap().as_ref().map(|c| Arc::as_ptr(c) as usize);
                mgr_hs.on_handshake_done(my_ptr, remote_hello, pairing_code, auto_trusted);
            },
            move |msg| {
                let my_ptr = holder_msg.lock().unwrap().as_ref().map(|c| Arc::as_ptr(c) as usize);
                mgr_msg.on_peer_message(my_ptr, msg);
            },
            move |err| {
                let my_ptr = holder_close.lock().unwrap().as_ref().map(|c| Arc::as_ptr(c) as usize);
                mgr_close.on_peer_closed(my_ptr, err);
            },
        );

        match conn_res {
            Ok(conn) => {
                *conn_holder.lock().unwrap() = Some(Arc::clone(&conn));
                let old = {
                    let mut st = self.inner.lock().unwrap();
                    st.active_conn.replace(conn)
                };
                if let Some(old_conn) = old {
                    old_conn.close();
                }
            }
            Err(e) => {
                self.set_state(NetworkSessionState::Error(e));
            }
        }
    }

    fn attach_incoming_stream(self: &Arc<Self>, stream: TcpStream, peer_label: String) {
        let (has_active, bulk_producer) = {
            let mut st = self.inner.lock().unwrap();
            let active = st.active_conn.is_some();
            if !active {
                st.auto_reconnect_active = false;
                st.reconnect_attempt = 0;
            }
            (
                active,
                st.bulk_producer.clone().unwrap_or_else(|| Arc::new(|| None)),
            )
        };
        if !has_active {
            let _ = self.bump_reconnect_generation();
            self.attach_stream(stream, peer_label);
            return;
        }

        // 当前存在活跃（或尚未察觉断开的半开）连接时，允许候选连接先完成握手验证，
        // 若确认是同一已信任设备发起重连，再原子接管并关闭旧连接
        let mgr_hs = Arc::clone(self);
        let mgr_msg = Arc::clone(self);
        let mgr_close = Arc::clone(self);
        let conn_holder: Arc<Mutex<Option<Arc<PeerConnection>>>> = Arc::new(Mutex::new(None));
        let holder_hs = Arc::clone(&conn_holder);
        let holder_msg = Arc::clone(&conn_holder);
        let holder_close = Arc::clone(&conn_holder);

        if let Ok(cand_conn) = PeerConnection::start(
            stream,
            self.local_identity.clone(),
            Arc::clone(&self.trusted_store),
            bulk_producer,
            move |remote_hello, pairing_code, auto_trusted| {
                let cand = holder_hs.lock().unwrap().clone();
                if let Some(c) = cand {
                    mgr_hs.on_incoming_candidate_handshake(c, remote_hello, pairing_code, auto_trusted);
                }
            },
            move |msg| {
                let my_ptr = holder_msg.lock().unwrap().as_ref().map(|c| Arc::as_ptr(c) as usize);
                mgr_msg.on_peer_message(my_ptr, msg);
            },
            move |err| {
                let my_ptr = holder_close.lock().unwrap().as_ref().map(|c| Arc::as_ptr(c) as usize);
                mgr_close.on_peer_closed(my_ptr, err);
            },
        ) {
            *conn_holder.lock().unwrap() = Some(cand_conn);
        }
    }

    fn on_incoming_candidate_handshake(
        &self,
        cand_conn: Arc<PeerConnection>,
        hello: HandshakeHello,
        pairing_code: String,
        auto_trusted: bool,
    ) {
        enum Decision {
            Reject,
            Takeover {
                old_conn: Option<Arc<PeerConnection>>,
                send_accept: Option<Arc<PeerConnection>>,
                next_state: NetworkSessionState,
            },
        }

        let decision = {
            let mut st = self.inner.lock().unwrap();
            let current_remote_id = match &st.session_state {
                NetworkSessionState::AwaitingPairing { remote_device_id, .. }
                | NetworkSessionState::Connected { remote_device_id, .. } => Some(remote_device_id.as_str()),
                _ => None,
            };
            let same_trusted_peer = auto_trusted
                && (st.last_connected_device_id.as_deref() == Some(hello.device_id.as_str())
                    || current_remote_id == Some(hello.device_id.as_str()));

            if st.active_conn.is_none() || same_trusted_peer {
                let old_conn = st.active_conn.replace(Arc::clone(&cand_conn));
                let next_state = NetworkSessionState::AwaitingPairing {
                    remote_device_id: hello.device_id,
                    remote_name: hello.device_name,
                    remote_platform: hello.platform,
                    remote_public_key: hello.identity_public_key_base64,
                    remote_protocol_version: hello.protocol_version,
                    pairing_code,
                    local_accepted: auto_trusted,
                    remote_accepted: false,
                };
                st.session_state = next_state.clone();
                st.auto_reconnect_active = false;
                st.reconnect_attempt = 0;
                Decision::Takeover {
                    old_conn,
                    send_accept: if auto_trusted { Some(Arc::clone(&cand_conn)) } else { None },
                    next_state,
                }
            } else {
                Decision::Reject
            }
        };

        match decision {
            Decision::Reject => {
                cand_conn.close();
            }
            Decision::Takeover {
                old_conn,
                send_accept,
                next_state,
            } => {
                let _ = self.bump_reconnect_generation();
                if let Some(old) = old_conn {
                    old.close();
                }
                if let Some(c) = send_accept {
                    c.send(WireMessage::PairingDecision { accepted: true });
                }
                self.observer.on_session_state(next_state);
            }
        }
    }

    fn on_handshake_done(
        &self,
        conn_ptr: Option<usize>,
        hello: HandshakeHello,
        pairing_code: String,
        auto_trusted: bool,
    ) {
        let conn_to_send = {
            let mut st = self.inner.lock().unwrap();
            let active_ptr = st.active_conn.as_ref().map(|c| Arc::as_ptr(c) as usize);
            if conn_ptr != active_ptr {
                return;
            }
            let next = NetworkSessionState::AwaitingPairing {
                remote_device_id: hello.device_id,
                remote_name: hello.device_name,
                remote_platform: hello.platform,
                remote_public_key: hello.identity_public_key_base64,
                remote_protocol_version: hello.protocol_version,
                pairing_code,
                local_accepted: auto_trusted,
                remote_accepted: false,
            };
            st.session_state = next.clone();
            (if auto_trusted { st.active_conn.clone() } else { None }, next)
        };

        if let Some(c) = conn_to_send.0 {
            c.send(WireMessage::PairingDecision { accepted: true });
        }
        self.observer.on_session_state(conn_to_send.1);
    }

    fn on_peer_message(&self, conn_ptr: Option<usize>, msg: WireMessage) {
        if let WireMessage::PairingDecision { accepted } = msg {
            {
                let st = self.inner.lock().unwrap();
                let active_ptr = st.active_conn.as_ref().map(|c| Arc::as_ptr(c) as usize);
                if conn_ptr != active_ptr {
                    return;
                }
            }
            self.handle_remote_pairing_decision(accepted);
            return;
        }
        let is_connected = {
            let st = self.inner.lock().unwrap();
            let active_ptr = st.active_conn.as_ref().map(|c| Arc::as_ptr(c) as usize);
            conn_ptr == active_ptr && matches!(st.session_state, NetworkSessionState::Connected { .. })
        };
        if is_connected {
            self.observer.on_message(msg);
        }
    }

    fn handle_remote_pairing_decision(&self, accepted: bool) {
        enum Outcome {
            None,
            Rejected(Option<Arc<PeerConnection>>),
            State(NetworkSessionState),
            Finalize(TrustedPeer, PeerPlatform, i32),
        }

        let outcome = {
            let mut st = self.inner.lock().unwrap();
            match st.session_state.clone() {
                NetworkSessionState::AwaitingPairing {
                    remote_device_id,
                    remote_name,
                    remote_platform,
                    remote_public_key,
                    remote_protocol_version,
                    pairing_code,
                    local_accepted,
                    ..
                } => {
                    if !accepted {
                        let old = st.active_conn.take();
                        st.session_state = NetworkSessionState::Error("对端拒绝了配对请求".into());
                        st.last_outgoing_target = None;
                        st.was_connected_once = false;
                        st.auto_reconnect_active = false;
                        st.reconnect_attempt = 0;
                        let _ = self.bump_reconnect_generation();
                        Outcome::Rejected(old)
                    } else if local_accepted {
                        Outcome::Finalize(
                            TrustedPeer {
                                device_id: remote_device_id,
                                device_name: remote_name,
                                identity_public_key_base64: remote_public_key,
                                added_at: 0.0,
                                last_seen_at: 0.0,
                            },
                            remote_platform,
                            remote_protocol_version,
                        )
                    } else {
                        let next = NetworkSessionState::AwaitingPairing {
                            remote_device_id,
                            remote_name,
                            remote_platform,
                            remote_public_key,
                            remote_protocol_version,
                            pairing_code,
                            local_accepted: false,
                            remote_accepted: true,
                        };
                        st.session_state = next.clone();
                        Outcome::State(next)
                    }
                }
                _ => Outcome::None,
            }
        };

        match outcome {
            Outcome::None => {}
            Outcome::Rejected(old) => {
                if let Some(c) = old {
                    c.close();
                }
                self.observer
                    .on_session_state(NetworkSessionState::Error("对端拒绝了配对请求".into()));
            }
            Outcome::State(s) => self.observer.on_session_state(s),
            Outcome::Finalize(peer, platform, protocol_version) => {
                self.finalize_trust(peer, platform, protocol_version)
            }
        }
    }

    fn finalize_trust(&self, peer: TrustedPeer, platform: PeerPlatform, protocol_version: i32) {
        match self.trusted_store.trust(peer.clone()) {
            Ok(()) => {
                {
                    let mut st = self.inner.lock().unwrap();
                    st.was_connected_once = true;
                    st.auto_reconnect_active = false;
                    st.reconnect_attempt = 0;
                    st.last_connected_device_id = Some(peer.device_id.clone());
                }
                let _ = self.bump_reconnect_generation();
                let short_id: String = peer.device_id.chars().take(8).collect();
                crate::diagnostics::info(
                    "net.peer",
                    &format!("已连接设备: peer={}({short_id}) platform={} proto=v{protocol_version}", peer.device_name, platform.display_name()),
                );
                self.set_state(NetworkSessionState::Connected {
                    remote_device_id: peer.device_id,
                    remote_name: peer.device_name,
                    remote_platform: platform,
                    remote_public_key: peer.identity_public_key_base64,
                    remote_protocol_version: protocol_version,
                });
            }
            Err(e) => {
                let old = {
                    let mut st = self.inner.lock().unwrap();
                    st.active_conn.take()
                };
                if let Some(c) = old {
                    c.close();
                }
                self.set_state(NetworkSessionState::Error(format!("保存信任设备失败: {e}")));
            }
        }
    }

    fn on_peer_closed(self: &Arc<Self>, conn_ptr: Option<usize>, err: Option<String>) {
        let mut spawn_reconnect: Option<(u64, OutgoingTarget, usize)> = None;
        let next = {
            let mut st = self.inner.lock().unwrap();
            let active_ptr = st.active_conn.as_ref().map(|c| Arc::as_ptr(c) as usize);
            if conn_ptr != active_ptr {
                return;
            }
            st.active_conn = None;

            if self.auto_reconnect_enabled.load(Ordering::SeqCst)
                && st.was_connected_once
                && st.last_outgoing_target.is_some()
            {
                let target = st.last_outgoing_target.clone().unwrap();
                let attempt = st.reconnect_attempt;
                crate::diagnostics::warn(
                    "net.peer",
                    &format!(
                        "连接断开，准备自动重连: target={} attempt={} err={}",
                        target.display_name(),
                        attempt + 1,
                        err.as_deref().unwrap_or("none")
                    ),
                );
                st.reconnect_attempt = attempt.saturating_add(1);
                st.auto_reconnect_active = true;
                let my_gen = self.bump_reconnect_generation();
                let state = NetworkSessionState::Connecting {
                    target_name: format!("正在重连 {}…", target.display_name()),
                };
                st.session_state = state.clone();
                spawn_reconnect = Some((my_gen, target, attempt));
                Some(state)
            } else if let Some(err_msg) = err {
                st.session_state = NetworkSessionState::Error(err_msg.clone());
                Some(NetworkSessionState::Error(err_msg))
            } else if matches!(st.session_state, NetworkSessionState::Error(_)) {
                None
            } else {
                st.session_state = NetworkSessionState::Idle;
                Some(NetworkSessionState::Idle)
            }
        };

        if let Some(s) = next {
            self.observer.on_session_state(s);
        }

        if let Some((gen_id, target, initial_attempt)) = spawn_reconnect {
            Self::spawn_reconnect_worker(Arc::clone(self), gen_id, target, initial_attempt, false);
        }
    }

    fn spawn_reconnect_worker(
        mgr: Arc<Self>,
        expected_gen: u64,
        mut target: OutgoingTarget,
        mut attempt: usize,
        immediate_first_attempt: bool,
    ) {
        let _ = thread::Builder::new()
            .name("magickvm-auto-reconnect".into())
            .spawn(move || {
                let mut skip_wait = immediate_first_attempt;
                loop {
                    if !skip_wait {
                        let wait_secs = reconnect_backoff_secs(attempt);
                        let seen_wake = {
                            let (lock, _) = &*mgr.reconnect_signal;
                            lock.lock().unwrap().1
                        };

                        let mut aborted = false;
                        {
                            let (lock, cv) = &*mgr.reconnect_signal;
                            let mut sig = lock.lock().unwrap();
                            let res = cv
                                .wait_timeout_while(sig, Duration::from_secs(wait_secs), |s| {
                                    s.0 == expected_gen && s.1 == seen_wake
                                })
                                .unwrap();
                            sig = res.0;
                            if sig.0 != expected_gen {
                                aborted = true;
                            } else if sig.1 != seen_wake {
                                attempt = 0;
                            }
                        }

                        if aborted || !mgr.auto_reconnect_enabled.load(Ordering::SeqCst) {
                            return;
                        }
                    } else {
                        skip_wait = false;
                    }

                    {
                        let mut st = mgr.inner.lock().unwrap();
                        if !st.auto_reconnect_active
                            || st.active_conn.is_some()
                            || st.last_outgoing_target.is_none()
                        {
                            return;
                        }
                        if let Some(updated) = &st.last_outgoing_target {
                            target = updated.clone();
                        }
                        st.reconnect_attempt = attempt.saturating_add(1);
                    }

                    match target.dial() {
                        Ok(stream) => {
                            let still_valid = {
                                let st = mgr.inner.lock().unwrap();
                                let (lock, _) = &*mgr.reconnect_signal;
                                let sig = lock.lock().unwrap();
                                sig.0 == expected_gen
                                    && st.auto_reconnect_active
                                    && st.active_conn.is_none()
                                    && mgr.auto_reconnect_enabled.load(Ordering::SeqCst)
                            };
                            if still_valid {
                                let label = format!("正在重连 {}…", target.display_name());
                                mgr.attach_stream(stream, label);
                            }
                            return;
                        }
                        Err(_) => {
                            attempt = attempt.saturating_add(1);
                        }
                    }
                }
            });
    }

    fn set_state(&self, state: NetworkSessionState) {
        {
            let mut st = self.inner.lock().unwrap();
            st.session_state = state.clone();
        }
        self.observer.on_session_state(state);
    }
}
