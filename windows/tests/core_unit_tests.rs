use magic_kvm_core::crypto::{LocalIdentity, PeerPlatform, SessionCrypto, TrustedPeer, TrustedPeerStore};
use magic_kvm_core::keymap::{mac_keycode_to_win_vk, win_vk_to_mac_keycode, MAC_VK_COMMAND, MAC_VK_CONTROL, VK_CONTROL, VK_LCONTROL, VK_LWIN};
use magic_kvm_core::mdns::{build_ptr_query, build_service_announcement};
use magic_kvm_core::peer::{reconnect_backoff_secs, NetworkSessionState, PeerNetworkManager, PeerObserver};
use magic_kvm_core::protocol::{
    check_edge_crossing, decode_wire_message, encode_wire_message, entry_point, FrameCodec, ScreenBounds, ScreenEdge,
    WireMessage,
};
use std::net::Ipv4Addr;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

#[test]
fn test_rust_protocol_and_crypto_roundtrip() {
    let tmp = std::env::temp_dir().join(format!("magickvm-rust-test-{}", uuid::Uuid::new_v4()));
    let dir_a = tmp.join("a");
    let dir_b = tmp.join("b");
    let id_a = LocalIdentity::load_or_create(&dir_a, "Win-A".into(), PeerPlatform::Windows).unwrap();
    let id_b = LocalIdentity::load_or_create(&dir_b, "Mac-B".into(), PeerPlatform::Macos).unwrap();
    let store_a = TrustedPeerStore::new(&dir_a).unwrap();

    let mut ca = SessionCrypto::new(id_a.clone());
    let mut cb = SessionCrypto::new(id_b.clone());

    let hello_a = ca.make_local_hello();
    let hello_b = cb.make_local_hello();

    let code_a = ca.process_remote_hello(hello_b).unwrap();
    let code_b = cb.process_remote_hello(hello_a).unwrap();
    assert_eq!(code_a, code_b);

    store_a
        .trust(TrustedPeer {
            device_id: id_b.device_id.clone(),
            device_name: "Mac-B".into(),
            identity_public_key_base64: id_b.identity_public_key_base64(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();
    assert!(store_a.is_trusted(&id_b.device_id, &id_b.identity_public_key_base64()));

    let msg = WireMessage::HidMouseMove {
        dx: 15.5,
        dy: -9.25,
        button_mask: 1,
    };
    let raw = encode_wire_message(&msg).unwrap();
    let enc = ca.encrypt(&raw).unwrap();
    let dec = cb.decrypt(&enc).unwrap();
    assert_eq!(decode_wire_message(&dec).unwrap(), msg);

    let framed = FrameCodec::pack(msg.channel(), &enc).unwrap();
    let mut codec = FrameCodec::new();
    let mut parsed = codec.append(&framed[..5]).unwrap();
    assert!(parsed.is_empty());
    parsed = codec.append(&framed[5..]).unwrap();
    assert_eq!(parsed.len(), 1);

    let _ = std::fs::remove_dir_all(tmp);
}

#[test]
fn test_rust_keymap_and_geometry() {
    let bounds = ScreenBounds {
        x: 0.0,
        y: 0.0,
        width: 2560.0,
        height: 1440.0,
    };
    let norm = check_edge_crossing(2560.0, 720.0, 4.0, 0.0, bounds, ScreenEdge::Right, 1.0).unwrap();
    assert!((norm - 0.5).abs() < 0.001);
    let (ex, ey) = entry_point(ScreenEdge::Left, norm, bounds, 4.0);
    assert!((ex - 4.0).abs() < 0.01);
    assert!((ey - 720.0).abs() < 0.01);

    // Mac Command -> Win Ctrl (smart mapping on)
    assert_eq!(
        mac_keycode_to_win_vk(MAC_VK_COMMAND, PeerPlatform::Macos, true),
        Some((VK_LCONTROL, false))
    );
    // Mac Command -> Win LWIN (smart mapping off)
    assert_eq!(
        mac_keycode_to_win_vk(MAC_VK_COMMAND, PeerPlatform::Macos, false),
        Some((VK_LWIN, true))
    );
    assert_eq!(win_vk_to_mac_keycode(VK_CONTROL, false), Some(MAC_VK_CONTROL));

    // mDNS 报文构造无 panic 且包含服务名
    let q = build_ptr_query("_magickvm._tcp.local");
    assert!(q.len() > 20);
    let ann = build_service_announcement(0, "MyWinPC", "DEV123", PeerPlatform::Windows, 52525, Ipv4Addr::new(192, 168, 1, 50));
    assert!(ann.len() > 60);

    // SharedScreenshot 二进制编解码测试 (Tag 0x31)
    let shot = WireMessage::SharedScreenshot {
        png_data: vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 8, 7],
        auto_pin: true,
    };
    let enc = encode_wire_message(&shot).unwrap();
    assert_eq!(enc[0], 0x31);
    assert_eq!(decode_wire_message(&enc).unwrap(), shot);

    // 协议 v2 多端路由帧编解码测试 (Tag 0x32 / 0x33 & ScreenEdge bit_mask)
    let mask = ScreenEdge::Left.bit_mask() | ScreenEdge::Right.bit_mask() | ScreenEdge::Bottom.bit_mask();
    assert_eq!(mask, 0b1011);

    let enter_multi = WireMessage::EnterRemoteMulti {
        return_edge: ScreenEdge::Left,
        exit_edges_mask: mask,
        normalized_pos: 0.625,
    };
    let enc_enter = encode_wire_message(&enter_multi).unwrap();
    assert_eq!(enc_enter[0], 0x32);
    assert_eq!(enc_enter.len(), 11);
    assert_eq!(decode_wire_message(&enc_enter).unwrap(), enter_multi);

    let leave_edge = WireMessage::LeaveRemoteEdge {
        exit_edge: ScreenEdge::Right,
        normalized_pos: 0.25,
    };
    let enc_leave = encode_wire_message(&leave_edge).unwrap();
    assert_eq!(enc_leave[0], 0x33);
    assert_eq!(decode_wire_message(&enc_leave).unwrap(), leave_edge);
}

#[test]
fn test_rust_reconnect_backoff_and_auto_reconnect() {
    assert_eq!(reconnect_backoff_secs(0), 2);
    assert_eq!(reconnect_backoff_secs(1), 4);
    assert_eq!(reconnect_backoff_secs(2), 8);
    assert_eq!(reconnect_backoff_secs(3), 15);
    assert_eq!(reconnect_backoff_secs(9), 15);

    struct ObsState {
        listening_port: Option<u16>,
        connect_count: usize,
        is_idle: bool,
    }

    struct TestObs {
        st: Mutex<ObsState>,
        cv: Condvar,
    }

    impl PeerObserver for TestObs {
        fn on_listening_port(&self, port: Option<u16>) {
            self.st.lock().unwrap().listening_port = port;
            self.cv.notify_all();
        }

        fn on_session_state(&self, state: NetworkSessionState) {
            let mut st = self.st.lock().unwrap();
            match state {
                NetworkSessionState::Connected { .. } => {
                    st.connect_count += 1;
                    st.is_idle = false;
                }
                NetworkSessionState::Idle => {
                    st.is_idle = true;
                }
                _ => {
                    st.is_idle = false;
                }
            }
            self.cv.notify_all();
        }

        fn on_message(&self, _msg: WireMessage) {}
    }

    let tmp = std::env::temp_dir().join(format!("magickvm-reconn-test-{}", uuid::Uuid::new_v4()));
    let dir_srv = tmp.join("srv");
    let dir_cli = tmp.join("cli");
    let id_srv = LocalIdentity::load_or_create(&dir_srv, "Srv".into(), PeerPlatform::Windows).unwrap();
    let id_cli = LocalIdentity::load_or_create(&dir_cli, "Cli".into(), PeerPlatform::Windows).unwrap();
    let store_srv = Arc::new(TrustedPeerStore::new(&dir_srv).unwrap());
    let store_cli = Arc::new(TrustedPeerStore::new(&dir_cli).unwrap());

    store_srv
        .trust(TrustedPeer {
            device_id: id_cli.device_id.clone(),
            device_name: "Cli".into(),
            identity_public_key_base64: id_cli.identity_public_key_base64(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();
    store_cli
        .trust(TrustedPeer {
            device_id: id_srv.device_id.clone(),
            device_name: "Srv".into(),
            identity_public_key_base64: id_srv.identity_public_key_base64(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();

    let obs_srv = Arc::new(TestObs {
        st: Mutex::new(ObsState {
            listening_port: None,
            connect_count: 0,
            is_idle: true,
        }),
        cv: Condvar::new(),
    });
    let obs_cli = Arc::new(TestObs {
        st: Mutex::new(ObsState {
            listening_port: None,
            connect_count: 0,
            is_idle: true,
        }),
        cv: Condvar::new(),
    });

    let srv = PeerNetworkManager::new(id_srv, store_srv, obs_srv.clone());
    let cli = PeerNetworkManager::new(id_cli, store_cli, obs_cli.clone());
    srv.start_listener(0);

    let srv_port = {
        let mut st = obs_srv.st.lock().unwrap();
        while st.listening_port.is_none() {
            st = obs_srv.cv.wait(st).unwrap();
        }
        st.listening_port.unwrap()
    };

    cli.connect_host_port("127.0.0.1", srv_port);

    // 1. 等待首次建连成功
    {
        let mut st = obs_cli.st.lock().unwrap();
        let res = obs_cli
            .cv
            .wait_timeout_while(st, Duration::from_secs(4), |s| s.connect_count < 1)
            .unwrap();
        st = res.0;
        assert!(st.connect_count >= 1, "首次回环建连应成功");
    }

    // 等待服务端也进入 Connected 状态，再由服务端主动断掉模拟网络闪断
    {
        let mut st = obs_srv.st.lock().unwrap();
        let res = obs_srv
            .cv
            .wait_timeout_while(st, Duration::from_secs(4), |s| s.connect_count < 1)
            .unwrap();
        st = res.0;
        assert!(st.connect_count >= 1);
    }
    srv.disconnect();

    // 2. 等待客户端经过 2s 退避自动重连并二次成功建连
    {
        let mut st = obs_cli.st.lock().unwrap();
        let res = obs_cli
            .cv
            .wait_timeout_while(st, Duration::from_secs(6), |s| s.connect_count < 2)
            .unwrap();
        st = res.0;
        assert!(st.connect_count >= 2, "断线后客户端应在退避窗口内自动重连成功");
    }

    // 3. 手动断开不再自动重连，回到 Idle
    cli.disconnect();
    srv.disconnect();
    {
        let st = obs_cli.st.lock().unwrap();
        assert!(st.is_idle);
    }

    let _ = std::fs::remove_dir_all(tmp);
}

#[test]
fn test_clipboard_deduplicator_text_and_reencoded_png() {
    use magic_kvm_core::clipboard_dedup::ClipboardDeduplicator;

    let mut dedup = ClipboardDeduplicator::new();

    // 1. 文本双向去重
    assert!(dedup.should_accept_and_mark_text("Hello Win+V"));
    assert!(!dedup.mark_sent_text("Hello Win+V"));
    assert!(!dedup.should_accept_and_mark_text("Hello Win+V"));
    assert!(dedup.mark_sent_text("Local Edited"));
    assert!(!dedup.should_accept_and_mark_text("Local Edited"));

    // 2. 相同 RGBA 像素经过不同 zlib 压缩级别重新编码为不同 PNG 字节流，仍必须命中同一摘要
    let rgba: Vec<u8> = [
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 255, 255,
    ]
    .to_vec();
    let mut png_fast = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut png_fast, 2, 2);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_compression(png::Compression::Fast);
        enc.write_header().unwrap().write_image_data(&rgba).unwrap();
    }
    let mut png_best = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut png_best, 2, 2);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.set_compression(png::Compression::Best);
        enc.write_header().unwrap().write_image_data(&rgba).unwrap();
    }
    assert_ne!(png_fast, png_best, "不同压缩等级应产生不同原始 PNG 字节流");

    assert!(dedup.should_accept_and_mark_png(&png_fast));
    assert!(!dedup.mark_sent_png(&png_best));

    // 强制手动重推仅刷新发送标记，不影响工作流
    dedup.force_mark_png(&png_best);
    assert!(!dedup.should_accept_and_mark_png(&png_fast));
}

#[test]
fn test_pixel_canvas_rendering_and_bounds_safety() {
    use magic_kvm_core::canvas_ui::{BrandEmblemMode, PixelCanvas};

    let mut canvas = PixelCanvas::new(160, 120);
    canvas.clear(0x161922);

    // 验证清屏颜色（BGRA: B=0x22, G=0x19, R=0x16, A=0xFF）
    assert_eq!(&canvas.bgra[0..4], &[0x22, 0x19, 0x16, 0xFF]);

    let baseline = canvas.bgra.clone();

    // 1. 圆角渐变填充与描边
    canvas.fill_rrect_vgrad(8.0, 8.0, 64.0, 40.0, 10.0, 0x2F84F6, 0x1A52B8, 1.0);
    canvas.stroke_rrect(8.0, 8.0, 64.0, 40.0, 10.0, 1.5, 0xFFFFFF, 0.5);
    assert_ne!(canvas.bgra, baseline, "绘制圆角卡片后像素应发生变化");

    // 2. 品牌徽章（各种模式）
    for mode in [
        BrandEmblemMode::Disconnected,
        BrandEmblemMode::Connecting,
        BrandEmblemMode::Connected,
        BrandEmblemMode::ControllingPeer,
        BrandEmblemMode::ControlledByPeer,
        BrandEmblemMode::Error,
    ] {
        canvas.draw_brand_hero_emblem(12.0, 56.0, 44.0, 0x34D399, mode);
    }

    // 3. Studio Display 插画（本机/macOS/Windows/离线）与胶囊开关
    canvas.draw_studio_display(112.0, 16.0, 56.0, false, true, true, 1.0);
    canvas.draw_studio_display(112.0, 68.0, 56.0, true, true, false, 1.0);
    canvas.draw_toggle_switch(76.0, 90.0, 1.0, true, false);
    canvas.draw_toggle_switch(118.0, 90.0, 1.0, false, true);

    // 4. 越界坐标裁剪不应 panic，且所有像素保持不透明
    canvas.fill_rrect(-20.0, -15.0, 30.0, 25.0, 6.0, 0xFF0000, 0.8);
    canvas.fill_circle(200.0, 150.0, 40.0, 0x00FF00, 0.5);
    canvas.fill_radial_glow(-5.0, 125.0, 30.0, 0x0000FF, 0.6);

    assert_eq!(canvas.bgra.len(), 160 * 120 * 4);
    assert!(canvas.bgra.chunks_exact(4).all(|px| px[3] == 255));
}

#[test]
fn test_diagnostics_switch_rotation_daily_cleanup_and_zip_export() {
    use magic_kvm_core::diagnostics::{cleanup_expired_logs, crc32_ieee, current_local_date_str, DiagnosticLogger, LogLevel};
    use std::fs;
    use std::sync::Arc;
    use std::time::Duration;

    let root = std::env::temp_dir().join(format!("magickvm-win-diag-{}", uuid::Uuid::new_v4()));
    let log_dir = root.join("logs");
    let out_dir = root.join("export");
    fs::create_dir_all(&log_dir).unwrap();

    // 设 retention = 1s 便于单元测试精准验证跨日清理语义
    let logger = DiagnosticLogger::with_config(log_dir.clone(), 1200, 3, 1, false);

    // 1. 默认关闭不写文件、不计数
    logger.log(LogLevel::Info, "test", "ignored_while_disabled");
    logger.record_hid_inject_us(25_000);
    logger.flush_sync();
    assert!(logger.list_log_files().is_empty());
    assert_eq!(logger.snapshot_metrics(false).inject_count, 0);

    // 2. 开启后写入并验证大小轮转
    logger.set_enabled(true, 60, None, Some("测试开启日志"));
    let big = "X".repeat(350);
    for i in 0..10 {
        logger.log(LogLevel::Info, "bench", &format!("row-{i}-{big}"));
    }
    logger.record_hid_inject_us(400);
    logger.record_hid_inject_us(25_000);
    logger.flush_sync();

    let files = logger.list_log_files();
    assert!(!files.is_empty());
    assert!(files.len() <= 3, "单日分片总数应限制在 max_segments_per_day 以内");

    let snap = logger.snapshot_metrics(true);
    assert_eq!(snap.inject_count, 2);
    assert_eq!(snap.max_inject_us, 25_000);
    assert_eq!(snap.slow_inject_count, 1);
    assert_eq!(logger.snapshot_metrics(false).inject_count, 0);

    // 3. 验证每日自动清理：旧日期文件超 retention 后被删，当天日志文件与非日志文件完好保留
    let old_file = log_dir.join("magickvm-2020-01-01.log");
    let keep_file = log_dir.join("notes.txt");
    fs::write(&old_file, b"old-log").unwrap();
    fs::write(&keep_file, b"keep-me").unwrap();
    std::thread::sleep(Duration::from_millis(1200));
    let today = current_local_date_str();
    cleanup_expired_logs(&log_dir, &today, 1);
    assert!(!old_file.exists(), "过期历史日志应被自动删除");
    assert!(keep_file.exists(), "非 MagicKVM 日志文件不应被删除");
    assert!(!logger.list_log_files().is_empty(), "当天日志不应被清理");

    // 4. 导出纯 Rust ZIP 诊断包并校验魔数与条目
    let zip_path = logger.export_diagnostic_zip(&out_dir, "unit-test-summary").unwrap();
    let zip_bytes = fs::read(&zip_path).unwrap();
    assert_eq!(&zip_bytes[0..4], &[0x50, 0x4B, 0x03, 0x04]);
    let has_eocd = zip_bytes.windows(4).any(|w| w == [0x50, 0x4B, 0x05, 0x06]);
    assert!(has_eocd, "ZIP 应包含 End of Central Directory 记录");
    assert!(
        zip_bytes.windows(b"environment_snapshot.txt".len()).any(|w| w == b"environment_snapshot.txt"),
        "ZIP 应包含环境快照文件"
    );
    assert_eq!(crc32_ieee(b"123456789"), 0xCBF4_3926, "IEEE CRC-32 标准测试向量应匹配");

    // 5. 关闭开关后不再写入新日志
    logger.set_enabled(false, 60, None, Some("测试关闭日志"));
    let sizes_before: Vec<u64> = logger
        .list_log_files()
        .iter()
        .map(|p| fs::metadata(p).unwrap().len())
        .collect();
    logger.log(LogLevel::Info, "bench", "should_not_write_after_close");
    logger.record_hid_inject_us(999);
    logger.flush_sync();
    let sizes_after: Vec<u64> = logger
        .list_log_files()
        .iter()
        .map(|p| fs::metadata(p).unwrap().len())
        .collect();
    assert_eq!(sizes_before, sizes_after);
    assert_eq!(logger.snapshot_metrics(false).inject_count, 0);

    // 验证空闭包采样器启动与停止无 panic
    let ctx: Arc<dyn Fn() -> String + Send + Sync> = Arc::new(|| "role=idle".into());
    logger.set_enabled(true, 1, Some(ctx), Some("采样启停测试"));
    logger.set_enabled(false, 1, None, Some("采样停止"));

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn input_ipc_frame_roundtrip_and_validation() {
    use magic_kvm_core::input_ipc::{
        pipe_name_for_session, ready_event_name_for_session, stop_event_name_for_session,
        InputIpcFrame, IPC_FRAME_SIZE, IPC_MAGIC, PONG_FLAG_SECURE_DESKTOP,
        PONG_FLAG_SUPPORTS_STATS, PONG_FLAG_SYSTEM, STATS_FLAG_DESK_OPEN_OK,
        STATS_FLAG_DESK_SET_OK, STATS_FLAG_IS_DEFAULT, STATS_FLAG_UIACCESS_OK,
        STATS_FLAG_WINSTA0_OK,
    };

    let frames = [
        InputIpcFrame::MouseAbs {
            ax: -1200,
            ay: 65535,
            action_flag: 0x0001 | 0x0002,
        },
        InputIpcFrame::MouseWheel {
            wheel_flag: 0x0800,
            amount: (-120i32) as u32,
        },
        InputIpcFrame::Key {
            vk: 0x2E,
            extended: true,
            is_down: true,
        },
        InputIpcFrame::Key {
            vk: 0x41,
            extended: false,
            is_down: false,
        },
        InputIpcFrame::Ping { seq: 42 },
        InputIpcFrame::Pong {
            status_flags: PONG_FLAG_SYSTEM | PONG_FLAG_SECURE_DESKTOP | PONG_FLAG_SUPPORTS_STATS,
            session_id: 2,
            seq: 42,
        },
        InputIpcFrame::QueryStats { seq: 7 },
        InputIpcFrame::Stats {
            send_ok: 1024,
            send_fail: 3,
            last_err_pack: (5u32 << 16) | 170,
            flags_and_recv: (999u32 << 16)
                | STATS_FLAG_WINSTA0_OK
                | STATS_FLAG_DESK_OPEN_OK
                | STATS_FLAG_DESK_SET_OK
                | STATS_FLAG_IS_DEFAULT
                | STATS_FLAG_UIACCESS_OK,
        },
    ];

    for frame in frames {
        let encoded = frame.encode();
        assert_eq!(encoded.len(), IPC_FRAME_SIZE);
        let decoded = InputIpcFrame::decode(&encoded).expect("valid frame must decode");
        assert_eq!(decoded, frame);
    }

    // 校验错误长度
    assert!(InputIpcFrame::decode(&[0u8; 23]).is_err());
    assert!(InputIpcFrame::decode(&[0u8; 25]).is_err());

    // 校验非法 magic
    let mut bad_magic = InputIpcFrame::Ping { seq: 1 }.encode();
    bad_magic[0] ^= 0xFF;
    assert_eq!(
        u32::from_le_bytes([bad_magic[0], bad_magic[1], bad_magic[2], bad_magic[3]]) != IPC_MAGIC,
        true
    );
    assert!(InputIpcFrame::decode(&bad_magic).is_err());

    // 校验非法版本
    let mut bad_ver = InputIpcFrame::Ping { seq: 1 }.encode();
    bad_ver[4] = 99;
    assert!(InputIpcFrame::decode(&bad_ver).is_err());

    // 校验非法 opcode
    let mut bad_op = InputIpcFrame::Ping { seq: 1 }.encode();
    bad_op[5] = 250;
    assert!(InputIpcFrame::decode(&bad_op).is_err());

    // 校验非法布尔值
    let mut bad_bool = InputIpcFrame::Key {
        vk: 0x41,
        extended: false,
        is_down: true,
    }
    .encode();
    bad_bool[8] = 2;
    assert!(InputIpcFrame::decode(&bad_bool).is_err());

    // 校验命名空间与会话格式
    assert_eq!(
        pipe_name_for_session(1),
        r"\\.\pipe\MagicKVM_InputAgent_S1"
    );
    assert_eq!(
        stop_event_name_for_session(3),
        r"Global\MagicKVM_InputAgent_Stop_S3"
    );
    assert_eq!(
        ready_event_name_for_session(3),
        r"Global\MagicKVM_InputAgent_Ready_S3"
    );
}

#[test]
fn test_snip_toolbar_icons_rendering_and_bounds() {
    use magic_kvm_core::canvas_ui::{PixelCanvas, SnipIcon};

    let all_icons = [
        SnipIcon::Rect,
        SnipIcon::Ellipse,
        SnipIcon::Arrow,
        SnipIcon::Line,
        SnipIcon::Pen,
        SnipIcon::Highlighter,
        SnipIcon::Mosaic,
        SnipIcon::Text,
        SnipIcon::Eraser,
        SnipIcon::Undo,
        SnipIcon::Redo,
        SnipIcon::Cancel,
        SnipIcon::Pin,
        SnipIcon::Share,
        SnipIcon::Save,
        SnipIcon::Copy,
    ];

    for icon in all_icons {
        let mut c = PixelCanvas::new(36, 36);
        c.clear(0x26292F);
        c.draw_snip_icon(icon, 18.0, 18.0, 17.0, 0xF5F7FC, 1.0);
        let changed = c
            .bgra
            .chunks_exact(4)
            .filter(|px| px[0] != 0x2F || px[1] != 0x29 || px[2] != 0x26)
            .count();
        assert!(changed > 8, "SnipIcon {:?} 应渲染出清晰可见的非背景像素", icon);

        // 越界中心点与极端尺寸保护（不得 panic）
        c.draw_snip_icon(icon, -5.0, 40.0, 20.0, 0xFFFFFF, 0.8);
    }

    // 校验 subrect 拷贝与回写边界安全
    let mut big = vec![0x20u8; 64 * 48 * 4];
    let mut sub = PixelCanvas::from_subrect_bgra(&big, 64, 48, -4, -4, 24, 24);
    sub.fill_rrect(2.0, 2.0, 20.0, 20.0, 4.0, 0x0F6BE0, 0.95);
    sub.blit_to_bgra(&mut big, 64, 48, -4, -4);

    // 若设置环境变量，则导出完整 1x + 2x 主工具栏与二级栏视觉预览 PNG
    if let Ok(out_path) = std::env::var("MAGICKVM_EXPORT_TOOLBAR_PREVIEW") {
        let w = 980i32;
        let h = 280i32;
        let mut sheet = PixelCanvas::new(w, h);
        sheet.clear(0x161922);

        let draw_bar = |canvas: &mut PixelCanvas, ox: f32, oy: f32, s: f32| {
            let btn_sz = 28.0 * s;
            let gap = 3.0 * s;
            let pad_x = 7.0 * s;
            let pad_y = 5.0 * s;
            let sep_slot = 11.0 * s;
            let main_w = pad_x * 2.0 + 15.0 * btn_sz + 12.0 * gap + 2.0 * sep_slot;
            let main_h = pad_y * 2.0 + btn_sz;

            canvas.fill_rrect(ox, oy, main_w, main_h, 8.0 * s, 0x26292F, 0.96);
            canvas.stroke_rrect(ox, oy, main_w, main_h, 8.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.24);

            let mut cx = ox + pad_x;
            let cy = oy + pad_y + btn_sz * 0.5;
            let top = oy + pad_y;

            let tools = [
                SnipIcon::Rect,
                SnipIcon::Ellipse,
                SnipIcon::Arrow,
                SnipIcon::Pen,
                SnipIcon::Highlighter,
                SnipIcon::Mosaic,
                SnipIcon::Text,
                SnipIcon::Eraser,
            ];
            for (i, icon) in tools.iter().enumerate() {
                if i == 2 {
                    // 激活态示例
                    canvas.fill_rrect(cx, top, btn_sz, btn_sz, 6.0 * s, 0x0F6BE0, 0.95);
                } else if i == 4 {
                    // 悬停态示例
                    canvas.fill_rrect(cx, top, btn_sz, btn_sz, 6.0 * s, 0xFFFFFF, 0.16);
                }
                canvas.draw_snip_icon(*icon, cx + btn_sz * 0.5, cy, btn_sz * 0.59, 0xF5F7FC, 1.0);
                cx += btn_sz + if i + 1 < tools.len() { gap } else { 0.0 };
            }

            canvas.draw_line_aa(cx + sep_slot * 0.5, top + 5.0 * s, cx + sep_slot * 0.5, top + btn_sz - 5.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.22);
            cx += sep_slot;

            // Undo (禁用态) & Redo (正常态)
            canvas.draw_snip_icon(SnipIcon::Undo, cx + btn_sz * 0.5, cy, btn_sz * 0.59, 0x9EA6B3, 0.45);
            cx += btn_sz + gap;
            canvas.draw_snip_icon(SnipIcon::Redo, cx + btn_sz * 0.5, cy, btn_sz * 0.59, 0xF5F7FC, 1.0);
            cx += btn_sz;

            canvas.draw_line_aa(cx + sep_slot * 0.5, top + 5.0 * s, cx + sep_slot * 0.5, top + btn_sz - 5.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.22);
            cx += sep_slot;

            let actions = [SnipIcon::Cancel, SnipIcon::Pin, SnipIcon::Share, SnipIcon::Save, SnipIcon::Copy];
            for (i, icon) in actions.iter().enumerate() {
                let is_copy = *icon == SnipIcon::Copy;
                if is_copy {
                    canvas.fill_rrect(cx, top, btn_sz, btn_sz, 6.0 * s, 0x2080F7, 0.24);
                }
                let rgb = if is_copy { 0x5CBDFF } else { 0xF5F7FC };
                canvas.draw_snip_icon(*icon, cx + btn_sz * 0.5, cy, btn_sz * 0.59, rgb, 1.0);
                cx += btn_sz + if i + 1 < actions.len() { gap } else { 0.0 };
            }

            // 二级属性栏（含 箭头/直线 + 线宽点 + 颜色圆点）
            let sy = oy + main_h + 6.0 * s;
            let sec_btn = 24.0 * s;
            let sec_h = pad_y * 2.0 + sec_btn;
            let swatch_sz = 18.0 * s;
            let swatch_gap = 5.0 * s;
            let sec_w = pad_x * 2.0 + (sec_btn * 2.0 + gap + sep_slot) + (3.0 * sec_btn + 2.0 * gap) + sep_slot + (8.0 * swatch_sz + 7.0 * swatch_gap);
            canvas.fill_rrect(ox, sy, sec_w, sec_h, 8.0 * s, 0x26292F, 0.96);
            canvas.stroke_rrect(ox, sy, sec_w, sec_h, 8.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.24);

            let mut scx = ox + pad_x;
            let stop = sy + pad_y;
            let scy = stop + sec_btn * 0.5;
            canvas.fill_rrect(scx, stop, sec_btn, sec_btn, 6.0 * s, 0x0F6BE0, 0.95);
            canvas.draw_snip_icon(SnipIcon::Arrow, scx + sec_btn * 0.5, scy, sec_btn * 0.59, 0xFFFFFF, 1.0);
            scx += sec_btn + gap;
            canvas.draw_snip_icon(SnipIcon::Line, scx + sec_btn * 0.5, scy, sec_btn * 0.59, 0xF5F7FC, 1.0);
            scx += sec_btn;
            canvas.draw_line_aa(scx + sep_slot * 0.5, stop + 4.0 * s, scx + sep_slot * 0.5, stop + sec_btn - 4.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.22);
            scx += sep_slot;

            for (idx, r) in [1.8 * s, 2.8 * s, 4.0 * s].iter().enumerate() {
                if idx == 1 {
                    canvas.fill_rrect(scx, stop, sec_btn, sec_btn, 6.0 * s, 0x0F6BE0, 0.95);
                }
                canvas.fill_circle(scx + sec_btn * 0.5, scy, *r, 0xFFFFFF, 1.0);
                scx += sec_btn + if idx < 2 { gap } else { 0.0 };
            }
            canvas.draw_line_aa(scx + sep_slot * 0.5, stop + 4.0 * s, scx + sep_slot * 0.5, stop + sec_btn - 4.0 * s, (1.0 * s).max(1.0), 0xFFFFFF, 0.22);
            scx += sep_slot;

            let colors = [0xF53D3D_u32, 0xFA9424, 0xFAD629, 0x2ED16B, 0x1CC8EB, 0x2080F7, 0x9356F7, 0xFAFAFA];
            for (idx, col) in colors.iter().enumerate() {
                let rad = swatch_sz * 0.5 - 1.5 * s;
                canvas.fill_circle(scx + swatch_sz * 0.5, scy, rad, *col, 1.0);
                if idx == 0 {
                    canvas.stroke_circle(scx + swatch_sz * 0.5, scy, rad, (1.8 * s).max(1.5), 0xFFFFFF, 0.98);
                } else {
                    canvas.stroke_circle(scx + swatch_sz * 0.5, scy, rad, (1.0 * s).max(1.0), 0xFFFFFF, 0.32);
                }
                scx += swatch_sz + swatch_gap;
            }
        };

        // 上方：1x 预览；下方：2x HiDPI 预览
        draw_bar(&mut sheet, 20.0, 18.0, 1.0);
        draw_bar(&mut sheet, 20.0, 112.0, 1.85);

        let mut rgba = Vec::with_capacity(sheet.bgra.len());
        for px in sheet.bgra.chunks_exact(4) {
            rgba.extend_from_slice(&[px[2], px[1], px[0], px[3]]);
        }
        let file = std::fs::File::create(out_path).unwrap();
        let mut enc = png::Encoder::new(file, w as u32, h as u32);
        enc.set_color(png::ColorType::Rgba);
        enc.set_depth(png::BitDepth::Eight);
        enc.write_header().unwrap().write_image_data(&rgba).unwrap();
    }
}

#[test]
fn test_restore_reconnect_target_cold_start_and_mdns_discovery() {
    use magic_kvm_core::crypto::{LocalIdentity, PeerPlatform, TrustedPeer, TrustedPeerStore};
    use magic_kvm_core::peer::{NetworkSessionState, PeerNetworkManager, PeerObserver};
    use magic_kvm_core::protocol::WireMessage;
    use std::net::SocketAddr;
    use std::sync::{Arc, Condvar, Mutex};
    use std::time::Duration;

    struct ObsState {
        listening_port: Option<u16>,
        connect_count: usize,
        is_idle: bool,
    }
    struct TestObs {
        st: Mutex<ObsState>,
        cv: Condvar,
    }
    impl PeerObserver for TestObs {
        fn on_listening_port(&self, port: Option<u16>) {
            self.st.lock().unwrap().listening_port = port;
            self.cv.notify_all();
        }
        fn on_session_state(&self, state: NetworkSessionState) {
            let mut st = self.st.lock().unwrap();
            match state {
                NetworkSessionState::Connected { .. } => {
                    st.connect_count += 1;
                    st.is_idle = false;
                }
                NetworkSessionState::Idle => {
                    st.is_idle = true;
                }
                _ => {
                    st.is_idle = false;
                }
            }
            self.cv.notify_all();
        }
        fn on_message(&self, _msg: WireMessage) {}
    }

    let tmp = std::env::temp_dir().join(format!("magickvm-restore-reconn-{}", uuid::Uuid::new_v4()));
    let dir_srv = tmp.join("srv");
    let dir_cli = tmp.join("cli");
    let id_srv = LocalIdentity::load_or_create(&dir_srv, "Srv".into(), PeerPlatform::Macos).unwrap();
    let id_cli = LocalIdentity::load_or_create(&dir_cli, "Cli".into(), PeerPlatform::Windows).unwrap();
    let store_srv = Arc::new(TrustedPeerStore::new(&dir_srv).unwrap());
    let store_cli = Arc::new(TrustedPeerStore::new(&dir_cli).unwrap());
    store_srv
        .trust(TrustedPeer {
            device_id: id_cli.device_id.clone(),
            device_name: "Cli".into(),
            identity_public_key_base64: id_cli.identity_public_key_base64(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();
    store_cli
        .trust(TrustedPeer {
            device_id: id_srv.device_id.clone(),
            device_name: "Srv".into(),
            identity_public_key_base64: id_srv.identity_public_key_base64(),
            added_at: 0.0,
            last_seen_at: 0.0,
        })
        .unwrap();

    let mk_obs = || {
        Arc::new(TestObs {
            st: Mutex::new(ObsState {
                listening_port: None,
                connect_count: 0,
                is_idle: true,
            }),
            cv: Condvar::new(),
        })
    };

    let obs_srv = mk_obs();
    let srv = PeerNetworkManager::new(id_srv.clone(), store_srv.clone(), obs_srv.clone());
    srv.start_listener(0);
    let srv_port = {
        let mut st = obs_srv.st.lock().unwrap();
        while st.listening_port.is_none() {
            st = obs_srv.cv.wait(st).unwrap();
        }
        st.listening_port.unwrap()
    };

    // 场景 1：已知 host:port 冷启动秒连
    {
        let obs_cli = mk_obs();
        let cli = PeerNetworkManager::new(id_cli.clone(), store_cli.clone(), obs_cli.clone());
        cli.restore_reconnect_target(
            id_srv.device_id.clone(),
            "Srv".into(),
            Some("127.0.0.1".into()),
            Some(srv_port),
        );
        {
            let st = obs_cli.st.lock().unwrap();
            let res = obs_cli
                .cv
                .wait_timeout_while(st, Duration::from_secs(4), |s| s.connect_count < 1)
                .unwrap();
            assert!(res.0.connect_count >= 1, "已知 host:port 时冷启动应立即自动回连成功");
        }
        cli.disconnect();
        srv.disconnect();
    }

    // 场景 2：仅已知 device_id（暂无 host:port），先保持 Idle，待 mDNS 发现后立即直连
    {
        let obs_cli = mk_obs();
        let cli = PeerNetworkManager::new(id_cli.clone(), store_cli.clone(), obs_cli.clone());
        cli.restore_reconnect_target(id_srv.device_id.clone(), "Srv".into(), None, None);
        {
            let st = obs_cli.st.lock().unwrap();
            assert!(st.is_idle && st.connect_count == 0, "无地址前应保持 Idle 不产生假连接");
        }
        let addr: SocketAddr = format!("127.0.0.1:{srv_port}").parse().unwrap();
        cli.refresh_reconnect_target_if_matching(Some(&id_srv.device_id), addr, "Srv");
        {
            let st = obs_cli.st.lock().unwrap();
            let res = obs_cli
                .cv
                .wait_timeout_while(st, Duration::from_secs(4), |s| s.connect_count < 1)
                .unwrap();
            assert!(res.0.connect_count >= 1, "mDNS 发现匹配设备后应立即自动回连成功");
        }
        cli.disconnect();
        srv.disconnect();
    }

    // 场景 3：关闭 auto_reconnect_enabled 时不自动回连
    {
        let obs_cli = mk_obs();
        let cli = PeerNetworkManager::new(id_cli.clone(), store_cli.clone(), obs_cli.clone());
        cli.set_auto_reconnect_enabled(false);
        cli.restore_reconnect_target(
            id_srv.device_id.clone(),
            "Srv".into(),
            Some("127.0.0.1".into()),
            Some(srv_port),
        );
        std::thread::sleep(Duration::from_millis(120));
        let st = obs_cli.st.lock().unwrap();
        assert_eq!(st.connect_count, 0);
        assert!(st.is_idle);
    }

    // 场景 4：入站连接到达时取消后台等待中的重连并正常接管 Connected
    {
        let obs_cli = mk_obs();
        let cli = PeerNetworkManager::new(id_cli, store_cli, obs_cli.clone());
        cli.start_listener(0);
        let cli_port = {
            let mut st = obs_cli.st.lock().unwrap();
            while st.listening_port.is_none() {
                st = obs_cli.cv.wait(st).unwrap();
            }
            st.listening_port.unwrap()
        };
        // 指向一个不可达端口让后台进入退避等待
        cli.restore_reconnect_target(
            id_srv.device_id.clone(),
            "Srv".into(),
            Some("127.0.0.1".into()),
            Some(1),
        );
        // 对端主动连入 cli
        srv.connect_host_port("127.0.0.1", cli_port);
        {
            let st = obs_cli.st.lock().unwrap();
            let res = obs_cli
                .cv
                .wait_timeout_while(st, Duration::from_secs(4), |s| s.connect_count < 1)
                .unwrap();
            assert!(res.0.connect_count >= 1, "入站连接到达应正常接管并进入 Connected");
        }
        cli.disconnect();
        srv.disconnect();
    }

    let _ = std::fs::remove_dir_all(tmp);
}



