use magic_kvm_core::crypto::{LocalIdentity, PeerPlatform, TrustedPeer, TrustedPeerStore};
use magic_kvm_core::peer::{NetworkSessionState, PeerNetworkManager, PeerObserver};
use magic_kvm_core::protocol::{ScreenEdge, TransferPurpose, WireMessage};
use magic_kvm_core::transfer::{FileTransferEngine, TransferEventSink, TransferProgressRecord};
use serde::Deserialize;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Condvar, Mutex};

#[derive(Deserialize)]
struct HelperInfo {
    port: u16,
    #[serde(rename = "deviceID")]
    device_id: String,
    #[serde(rename = "publicKey")]
    public_key: String,
}

struct InteropState {
    connected: bool,
    error: Option<String>,
    received_ack_clipboard: bool,
    received_shared_screenshot: bool,
    received_enter_multi: bool,
    received_leave_edge: bool,
    received_files: Vec<PathBuf>,
    transfer_done: bool,
}

struct TestBridge {
    st: Mutex<InteropState>,
    cv: Condvar,
    transfer: Mutex<Option<Arc<FileTransferEngine>>>,
    network: Mutex<Option<Arc<PeerNetworkManager>>>,
}

impl PeerObserver for TestBridge {
    fn on_listening_port(&self, _port: Option<u16>) {}

    fn on_session_state(&self, state: NetworkSessionState) {
        let mut s = self.st.lock().unwrap();
        match state {
            NetworkSessionState::Connected {
                remote_platform, ..
            } => {
                assert_eq!(remote_platform, PeerPlatform::Macos);
                s.connected = true;
            }
            NetworkSessionState::Error(e) => {
                s.error = Some(e);
            }
            _ => {}
        }
        self.cv.notify_all();
    }

    fn on_message(&self, msg: WireMessage) {
        match msg {
            WireMessage::ClipboardText(text) if text == "ACK_FROM_SWIFT" => {
                let mut s = self.st.lock().unwrap();
                s.received_ack_clipboard = true;
                self.cv.notify_all();
            }
            WireMessage::SharedScreenshot { png_data, auto_pin }
                if auto_pin && png_data == vec![0x89, 0x50, 0x4E, 0x47, 0x11, 0x22, 0x33] =>
            {
                let mut s = self.st.lock().unwrap();
                s.received_shared_screenshot = true;
                self.cv.notify_all();
            }
            WireMessage::EnterRemoteMulti {
                return_edge: ScreenEdge::Right,
                exit_edges_mask,
                normalized_pos,
            } if exit_edges_mask == (ScreenEdge::Left.bit_mask() | ScreenEdge::Right.bit_mask())
                && (normalized_pos - 0.25).abs() < 0.001 =>
            {
                let mut s = self.st.lock().unwrap();
                s.received_enter_multi = true;
                self.cv.notify_all();
            }
            WireMessage::LeaveRemoteEdge {
                exit_edge: ScreenEdge::Right,
                normalized_pos,
            } if (normalized_pos - 0.75).abs() < 0.001 =>
            {
                let mut s = self.st.lock().unwrap();
                s.received_leave_edge = true;
                self.cv.notify_all();
            }
            WireMessage::TransferManifest(_)
            | WireMessage::TransferChunk { .. }
            | WireMessage::TransferItemFinish { .. }
            | WireMessage::TransferBatchComplete { .. }
            | WireMessage::TransferError { .. } => {
                if let Some(eng) = self.transfer.lock().unwrap().as_ref() {
                    eng.handle_incoming_message(msg);
                }
            }
            _ => {}
        }
    }
}

impl TransferEventSink for TestBridge {
    fn on_progress(&self, _record: TransferProgressRecord) {}

    fn on_receive_completed(&self, _purpose: TransferPurpose, saved_paths: Vec<PathBuf>) {
        let mut s = self.st.lock().unwrap();
        s.received_files = saved_paths;
        s.transfer_done = true;
        self.cv.notify_all();
    }

    fn notify_bulk_ready(&self) {
        if let Some(net) = self.network.lock().unwrap().as_ref() {
            net.notify_bulk_available();
        }
    }
}

#[test]
fn test_swift_and_rust_real_tcp_interop() {
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_path_buf();
    let helper_bin = repo_root.join(".build/debug/MagicKVMInteropHelper");
    if !helper_bin.exists() {
        let status = Command::new("swift")
            .args(["build", "--product", "MagicKVMInteropHelper"])
            .current_dir(&repo_root)
            .status()
            .expect("执行 swift build MagicKVMInteropHelper 失败");
        assert!(status.success());
    }

    let tmp = std::env::temp_dir().join(format!("magickvm-interop-{}", uuid::Uuid::new_v4()));
    let swift_state = tmp.join("swift_state");
    let swift_drop = tmp.join("swift_drop");
    let swift_reply_src = tmp.join("swift_reply_src");
    let rust_state = tmp.join("rust_state");
    let rust_drop = tmp.join("rust_drop");
    let rust_send_src = tmp.join("rust_send_src");

    fs::create_dir_all(&swift_state).unwrap();
    fs::create_dir_all(&swift_drop).unwrap();
    fs::create_dir_all(swift_reply_src.join("MacFolder/Sub")).unwrap();
    fs::create_dir_all(&rust_state).unwrap();
    fs::create_dir_all(&rust_drop).unwrap();
    fs::create_dir_all(rust_send_src.join("WinFolder/Nested")).unwrap();

    // Swift 回传数据
    fs::write(swift_reply_src.join("from_mac.txt"), b"Mac to Win OK!").unwrap();
    fs::write(swift_reply_src.join("MacFolder/Sub/data.bin"), vec![0x5Au8; 96 * 1024]).unwrap();

    // Rust 发送数据（180KB 随机样式数据 + 嵌套文件夹 + 0 字节文件）
    let big_data: Vec<u8> = (0..(180 * 1024)).map(|i| ((i * 19 + 7) & 0xFF) as u8).collect();
    let rust_big = rust_send_src.join("win_payload.bin");
    fs::write(&rust_big, &big_data).unwrap();
    let rust_dir = rust_send_src.join("WinFolder");
    fs::write(rust_dir.join("Nested/hello.txt"), b"Windows to Mac UTF8").unwrap();
    fs::write(rust_dir.join("empty.dat"), b"").unwrap();

    let rust_id = LocalIdentity::load_or_create(&rust_state, "Rust-Win-Test".into(), PeerPlatform::Windows).unwrap();
    let rust_store = Arc::new(TrustedPeerStore::new(&rust_state).unwrap());

    let mut child = Command::new(&helper_bin)
        .arg(&swift_state)
        .arg(&swift_drop)
        .arg(&swift_reply_src)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("启动 MagicKVMInteropHelper 失败");

    {
        let stdin = child.stdin.as_mut().unwrap();
        let reg_line = format!(
            "{{\"deviceID\":\"{}\",\"publicKey\":\"{}\"}}\n",
            rust_id.device_id,
            rust_id.identity_public_key_base64()
        );
        stdin.write_all(reg_line.as_bytes()).unwrap();
        stdin.flush().unwrap();
    }

    let mut stdout_reader = BufReader::new(child.stdout.take().unwrap());
    let mut first_line = String::new();
    stdout_reader.read_line(&mut first_line).unwrap();
    let info: HelperInfo = serde_json::from_str(first_line.trim()).expect("解析 HelperInfo 失败");

    rust_store
        .trust(TrustedPeer {
            device_id: info.device_id.clone(),
            device_name: "Swift-Mac-Helper".into(),
            identity_public_key_base64: info.public_key.clone(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();

    let bridge = Arc::new(TestBridge {
        st: Mutex::new(InteropState {
            connected: false,
            error: None,
            received_ack_clipboard: false,
            received_shared_screenshot: false,
            received_enter_multi: false,
            received_leave_edge: false,
            received_files: Vec::new(),
            transfer_done: false,
        }),
        cv: Condvar::new(),
        transfer: Mutex::new(None),
        network: Mutex::new(None),
    });

    let net = PeerNetworkManager::new(
        rust_id,
        rust_store,
        bridge.clone() as Arc<dyn PeerObserver>,
    );
    let eng = Arc::new(FileTransferEngine::new(
        rust_drop.clone(),
        tmp.join("cache"),
        bridge.clone() as Arc<dyn TransferEventSink>,
    ));
    let eng_prod = Arc::clone(&eng);
    net.set_bulk_producer(Arc::new(move || eng_prod.next_outgoing_message()));
    *bridge.transfer.lock().unwrap() = Some(Arc::clone(&eng));
    *bridge.network.lock().unwrap() = Some(Arc::clone(&net));

    net.connect_host_port("127.0.0.1", info.port);

    {
        let mut st = bridge.st.lock().unwrap();
        while !st.connected && st.error.is_none() {
            st = bridge.cv.wait(st).unwrap();
        }
        assert_eq!(st.error, None);
    }

    // 连续发送 500 个鼠标事件（测试合并）、文本剪贴板以及混合文件+文件夹
    for _ in 0..500 {
        net.send(WireMessage::HidMouseMove {
            dx: 1.0,
            dy: 2.0,
            button_mask: 0,
        });
    }
    net.send(WireMessage::ClipboardText("HELLO_FROM_RUST".into()));
    net.send(WireMessage::SharedScreenshot {
        png_data: vec![0x89, 0x50, 0x4E, 0x47, 0xAA, 0xBB, 0xCC],
        auto_pin: true,
    });
    net.send(WireMessage::EnterRemoteMulti {
        return_edge: ScreenEdge::Left,
        exit_edges_mask: ScreenEdge::Left.bit_mask() | ScreenEdge::Top.bit_mask(),
        normalized_pos: 0.5,
    });
    net.send(WireMessage::LeaveRemoteEdge {
        exit_edge: ScreenEdge::Top,
        normalized_pos: 0.35,
    });
    eng.enqueue_send(&[rust_big, rust_dir], TransferPurpose::DropZone)
        .unwrap();

    {
        let mut st = bridge.st.lock().unwrap();
        while (!st.received_ack_clipboard
            || !st.received_shared_screenshot
            || !st.received_enter_multi
            || !st.received_leave_edge
            || !st.transfer_done)
            && st.error.is_none()
        {
            st = bridge.cv.wait(st).unwrap();
        }
        assert_eq!(st.error, None);
    }

    // 验证 Swift 落盘的内容与 Rust 发送字节完全一致
    assert_eq!(fs::read(swift_drop.join("win_payload.bin")).unwrap(), big_data);
    assert_eq!(
        fs::read(swift_drop.join("WinFolder/Nested/hello.txt")).unwrap(),
        b"Windows to Mac UTF8"
    );
    assert_eq!(fs::read(swift_drop.join("WinFolder/empty.dat")).unwrap(), b"");

    // 验证 Rust 落盘的内容与 Swift 回传字节完全一致
    assert_eq!(fs::read(rust_drop.join("from_mac.txt")).unwrap(), b"Mac to Win OK!");
    assert_eq!(
        fs::read(rust_drop.join("MacFolder/Sub/data.bin")).unwrap(),
        vec![0x5Au8; 96 * 1024]
    );

    net.disconnect();
    let _ = child.wait();
    let _ = fs::remove_dir_all(tmp);
}
