use magic_kvm_core::crypto::{LocalIdentity, PeerPlatform, SessionCrypto, TrustedPeer, TrustedPeerStore};
use magic_kvm_core::keymap::{mac_keycode_to_win_vk, win_vk_to_mac_keycode, MAC_VK_COMMAND, MAC_VK_CONTROL, VK_CONTROL, VK_LCONTROL, VK_LWIN};
use magic_kvm_core::mdns::{build_ptr_query, build_service_announcement};
use magic_kvm_core::protocol::{
    check_edge_crossing, decode_wire_message, encode_wire_message, entry_point, FrameCodec, ScreenBounds, ScreenEdge,
    WireMessage,
};
use std::net::Ipv4Addr;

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
    assert_eq!(enc_leave.len(), 10);
    assert_eq!(decode_wire_message(&enc_leave).unwrap(), leave_edge);
}
