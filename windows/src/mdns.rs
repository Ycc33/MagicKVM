use socket2::{Domain, Protocol, SockRef, Socket, Type};
use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use crate::crypto::PeerPlatform;

const MDNS_ADDR: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const MDNS_PORT: u16 = 5353;
const SERVICE_TYPE: &str = "_magickvm._tcp.local";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MdnsDiscoveredPeer {
    pub id: String,
    pub device_name: String,
    pub device_id: Option<String>,
    pub platform: PeerPlatform,
    pub addr: SocketAddr,
}

/// 纯事件驱动 mDNS（224.0.0.251:5353）发现与服务应答，零定时器/零轮询
pub struct MdnsService {
    socket: Option<UdpSocket>,
    stop: Arc<AtomicBool>,
    local_device_id: String,
    local_device_name: String,
    local_platform: PeerPlatform,
    local_port: Arc<Mutex<Option<u16>>>,
    local_ips: Arc<Mutex<Vec<Ipv4Addr>>>,
    peers: Arc<Mutex<HashMap<String, MdnsDiscoveredPeer>>>,
    send_lock: Mutex<()>,
}

impl MdnsService {
    pub fn start(
        local_device_id: String,
        local_device_name: String,
        local_platform: PeerPlatform,
        local_ips: Vec<Ipv4Addr>,
        on_peers_changed: impl Fn(Vec<MdnsDiscoveredPeer>) + Send + Sync + 'static,
    ) -> Arc<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let local_port = Arc::new(Mutex::new(None));
        let ips_arc = Arc::new(Mutex::new(local_ips.clone()));
        let peers_arc = Arc::new(Mutex::new(HashMap::new()));

        let udp = create_mdns_socket(&local_ips);
        let svc = Arc::new(Self {
            socket: udp.as_ref().and_then(|s| s.try_clone().ok()),
            stop: Arc::clone(&stop),
            local_device_id,
            local_device_name,
            local_platform,
            local_port,
            local_ips: ips_arc,
            peers: peers_arc,
            send_lock: Mutex::new(()),
        });

        if let Some(recv_sock) = udp {
            let svc_clone = Arc::clone(&svc);
            let cb = Arc::new(on_peers_changed);
            let _ = thread::Builder::new()
                .name("magickvm-mdns-recv".into())
                .spawn(move || {
                    let mut buf = [0u8; 4096];
                    loop {
                        if svc_clone.stop.load(Ordering::SeqCst) {
                            break;
                        }
                        match recv_sock.recv_from(&mut buf) {
                            Ok((n, src)) => {
                                svc_clone.handle_packet(&buf[..n], src, &*cb);
                            }
                            Err(_) => break,
                        }
                    }
                });
        }

        svc
    }

    pub fn set_listening_port(&self, port: Option<u16>, ips: Vec<Ipv4Addr>) {
        if let Some(sock) = &self.socket {
            let sock_ref = SockRef::from(sock);
            for &ip in &ips {
                let _ = sock_ref.join_multicast_v4(&MDNS_ADDR, &ip);
            }
        }
        *self.local_port.lock().unwrap() = port;
        *self.local_ips.lock().unwrap() = ips;
        if port.is_some() {
            self.announce_service();
            self.send_browse_query();
        }
    }

    fn send_multicast_per_interface(&self, build_pkt: impl Fn(Ipv4Addr) -> Option<Vec<u8>>) {
        let Some(sock) = &self.socket else { return };
        let ips = self.local_ips.lock().unwrap().clone();
        let dest = SocketAddrV4::new(MDNS_ADDR, MDNS_PORT);
        let _guard = self.send_lock.lock().unwrap();
        let sock_ref = SockRef::from(sock);

        if ips.is_empty() {
            let _ = sock_ref.set_multicast_if_v4(&Ipv4Addr::UNSPECIFIED);
            if let Some(pkt) = build_pkt(Ipv4Addr::UNSPECIFIED) {
                let _ = sock.send_to(&pkt, dest);
            }
            return;
        }

        for ip in ips {
            let _ = sock_ref.set_multicast_if_v4(&ip);
            if let Some(pkt) = build_pkt(ip) {
                let _ = sock.send_to(&pkt, dest);
            }
        }
    }

    pub fn send_browse_query(&self) {
        let pkt = build_ptr_query(SERVICE_TYPE);
        self.send_multicast_per_interface(|_| Some(pkt.clone()));
    }

    pub fn announce_service(&self) {
        let Some(port) = *self.local_port.lock().unwrap() else {
            return;
        };
        self.send_multicast_per_interface(|ip| {
            if ip.is_unspecified() {
                return None;
            }
            Some(build_service_announcement(
                0,
                &self.local_device_name,
                &self.local_device_id,
                self.local_platform,
                port,
                ip,
            ))
        });
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }

    fn handle_packet(
        &self,
        pkt: &[u8],
        src: SocketAddr,
        on_peers_changed: &impl Fn(Vec<MdnsDiscoveredPeer>),
    ) {
        if pkt.len() < 12 {
            return;
        }
        let id = u16::from_be_bytes([pkt[0], pkt[1]]);
        let flags = u16::from_be_bytes([pkt[2], pkt[3]]);
        let qdcount = u16::from_be_bytes([pkt[4], pkt[5]]) as usize;
        let ancount = u16::from_be_bytes([pkt[6], pkt[7]]) as usize;
        let nscount = u16::from_be_bytes([pkt[8], pkt[9]]) as usize;
        let arcount = u16::from_be_bytes([pkt[10], pkt[11]]) as usize;

        let is_response = (flags & 0x8000) != 0;
        let mut off = 12usize;

        if !is_response {
            // 检查是否在查询 _magickvm._tcp.local
            for _ in 0..qdcount {
                let Some((qname, next)) = read_dns_name(pkt, off) else {
                    return;
                };
                if next + 4 > pkt.len() {
                    return;
                }
                let qtype = u16::from_be_bytes([pkt[next], pkt[next + 1]]);
                off = next + 4;
                if qname.eq_ignore_ascii_case(SERVICE_TYPE) && (qtype == 12 || qtype == 255) {
                    if let Some(port) = *self.local_port.lock().unwrap() {
                        self.send_multicast_per_interface(|ip| {
                            if ip.is_unspecified() {
                                return None;
                            }
                            Some(build_service_announcement(
                                id,
                                &self.local_device_name,
                                &self.local_device_id,
                                self.local_platform,
                                port,
                                ip,
                            ))
                        });
                    }
                    break;
                }
            }
            return;
        }

        // 跳过 questions
        for _ in 0..qdcount {
            let Some((_, next)) = read_dns_name(pkt, off) else {
                return;
            };
            if next + 4 > pkt.len() {
                return;
            }
            off = next + 4;
        }

        let total_rr = ancount + nscount + arcount;
        let mut ptr_instances: Vec<String> = Vec::new();
        let mut srv_map: HashMap<String, (u16, String)> = HashMap::new();
        let mut txt_map: HashMap<String, HashMap<String, String>> = HashMap::new();
        let mut a_map: HashMap<String, Ipv4Addr> = HashMap::new();

        for _ in 0..total_rr {
            let Some((name, next)) = read_dns_name(pkt, off) else {
                break;
            };
            if next + 10 > pkt.len() {
                break;
            }
            let rtype = u16::from_be_bytes([pkt[next], pkt[next + 1]]);
            let rdlen = u16::from_be_bytes([pkt[next + 8], pkt[next + 9]]) as usize;
            let rdata_start = next + 10;
            if rdata_start + rdlen > pkt.len() {
                break;
            }
            let rdata_end = rdata_start + rdlen;

            match rtype {
                12 => {
                    // PTR
                    if name.eq_ignore_ascii_case(SERVICE_TYPE) {
                        if let Some((target, _)) = read_dns_name(pkt, rdata_start) {
                            ptr_instances.push(target);
                        }
                    }
                }
                33 => {
                    // SRV
                    if rdlen >= 6 {
                        let port = u16::from_be_bytes([pkt[rdata_start + 4], pkt[rdata_start + 5]]);
                        if let Some((host, _)) = read_dns_name(pkt, rdata_start + 6) {
                            srv_map.insert(name.to_lowercase(), (port, host.to_lowercase()));
                        }
                    }
                }
                16 => {
                    // TXT
                    let kv = parse_txt_records(&pkt[rdata_start..rdata_end]);
                    txt_map.insert(name.to_lowercase(), kv);
                }
                1 => {
                    // A
                    if rdlen == 4 {
                        let ip = Ipv4Addr::new(
                            pkt[rdata_start],
                            pkt[rdata_start + 1],
                            pkt[rdata_start + 2],
                            pkt[rdata_start + 3],
                        );
                        a_map.insert(name.to_lowercase(), ip);
                    }
                }
                _ => {}
            }
            off = rdata_end;
        }

        let mut changed = false;
        let mut peers = self.peers.lock().unwrap();
        for inst in ptr_instances {
            let key = inst.to_lowercase();
            let Some(&(port, ref host)) = srv_map.get(&key) else {
                continue;
            };
            let txt = txt_map.get(&key);
            let dev_id = txt.and_then(|m| m.get("deviceid").cloned());
            if dev_id.as_deref() == Some(self.local_device_id.as_str()) {
                continue;
            }
            let platform = match txt.and_then(|m| m.get("platform").map(|s| s.as_str())) {
                Some("windows") => PeerPlatform::Windows,
                _ => PeerPlatform::Macos,
            };
            let ip = a_map.get(host).copied().unwrap_or_else(|| match src.ip() {
                std::net::IpAddr::V4(v4) => v4,
                std::net::IpAddr::V6(_) => Ipv4Addr::UNSPECIFIED,
            });
            if ip.is_unspecified() {
                continue;
            }

            let display_name = inst
                .strip_suffix(&format!(".{SERVICE_TYPE}"))
                .or_else(|| inst.split('.').next())
                .unwrap_or(&inst)
                .to_string();
            let peer_id = dev_id.clone().unwrap_or_else(|| format!("{ip}:{port}"));
            let discovered = MdnsDiscoveredPeer {
                id: peer_id.clone(),
                device_name: display_name,
                device_id: dev_id,
                platform,
                addr: SocketAddr::V4(SocketAddrV4::new(ip, port)),
            };
            if peers.get(&peer_id) != Some(&discovered) {
                peers.insert(peer_id, discovered);
                changed = true;
            }
        }

        if changed {
            let mut list: Vec<MdnsDiscoveredPeer> = peers.values().cloned().collect();
            list.sort_by(|a, b| a.device_name.cmp(&b.device_name));
            drop(peers);
            on_peers_changed(list);
        }
    }
}

fn create_mdns_socket(local_ips: &[Ipv4Addr]) -> Option<UdpSocket> {
    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP)).ok()?;
    let _ = sock.set_reuse_address(true);
    let _ = sock.set_multicast_loop_v4(false);
    let bind_addr = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, MDNS_PORT);
    if sock.bind(&bind_addr.into()).is_err() {
        // 端口被占时绑定临时端口，至少保证可以发出查询与收单播应答
        let fallback = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0);
        sock.bind(&fallback.into()).ok()?;
    }
    for &ip in local_ips {
        let _ = sock.join_multicast_v4(&MDNS_ADDR, &ip);
    }
    if local_ips.is_empty() {
        let _ = sock.join_multicast_v4(&MDNS_ADDR, &Ipv4Addr::UNSPECIFIED);
    }
    Some(sock.into())
}

fn encode_dns_name(name: &str, out: &mut Vec<u8>) {
    for label in name.trim_end_matches('.').split('.') {
        let bytes = label.as_bytes();
        let len = bytes.len().min(63);
        out.push(len as u8);
        out.extend_from_slice(&bytes[..len]);
    }
    out.push(0);
}

fn read_dns_name(pkt: &[u8], mut off: usize) -> Option<(String, usize)> {
    let mut labels = Vec::new();
    let mut jumped = false;
    let mut end_off = off;
    let mut hops = 0;

    loop {
        if off >= pkt.len() || hops > 32 {
            return None;
        }
        let len = pkt[off];
        if (len & 0xC0) == 0xC0 {
            if off + 1 >= pkt.len() {
                return None;
            }
            let ptr = (((len & 0x3F) as usize) << 8) | (pkt[off + 1] as usize);
            if !jumped {
                end_off = off + 2;
                jumped = true;
            }
            off = ptr;
            hops += 1;
            continue;
        }
        if len == 0 {
            if !jumped {
                end_off = off + 1;
            }
            break;
        }
        let start = off + 1;
        let end = start + len as usize;
        if end > pkt.len() {
            return None;
        }
        labels.push(String::from_utf8_lossy(&pkt[start..end]).to_string());
        off = end;
    }

    Some((labels.join("."), end_off))
}

fn parse_txt_records(data: &[u8]) -> HashMap<String, String> {
    let mut map = HashMap::new();
    let mut off = 0;
    while off < data.len() {
        let len = data[off] as usize;
        off += 1;
        if off + len > data.len() {
            break;
        }
        let entry = String::from_utf8_lossy(&data[off..off + len]);
        if let Some((k, v)) = entry.split_once('=') {
            map.insert(k.to_lowercase(), v.to_string());
        }
        off += len;
    }
    map
}

pub fn build_ptr_query(service_type: &str) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(64);
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ID
    pkt.extend_from_slice(&0u16.to_be_bytes()); // Standard query
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT = 1
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    encode_dns_name(service_type, &mut pkt);
    pkt.extend_from_slice(&12u16.to_be_bytes()); // PTR
    pkt.extend_from_slice(&1u16.to_be_bytes()); // IN
    pkt
}

pub fn build_service_announcement(
    id: u16,
    device_name: &str,
    device_id: &str,
    platform: PeerPlatform,
    port: u16,
    ip: Ipv4Addr,
) -> Vec<u8> {
    let safe_instance: String = device_name
        .chars()
        .map(|c| if c == '.' { '-' } else { c })
        .take(40)
        .collect();
    let instance_fqdn = format!("{safe_instance}.{SERVICE_TYPE}");
    let host_fqdn = format!("{safe_instance}-kvm.local");

    let mut pkt = Vec::with_capacity(256);
    pkt.extend_from_slice(&id.to_be_bytes());
    pkt.extend_from_slice(&0x8400u16.to_be_bytes()); // Response + Authoritative
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&4u16.to_be_bytes()); // 4 answers: PTR + SRV + TXT + A
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());

    // 1. PTR
    encode_dns_name(SERVICE_TYPE, &mut pkt);
    pkt.extend_from_slice(&12u16.to_be_bytes());
    pkt.extend_from_slice(&1u16.to_be_bytes());
    pkt.extend_from_slice(&120u32.to_be_bytes());
    let mut ptr_rdata = Vec::new();
    encode_dns_name(&instance_fqdn, &mut ptr_rdata);
    pkt.extend_from_slice(&(ptr_rdata.len() as u16).to_be_bytes());
    pkt.extend_from_slice(&ptr_rdata);

    // 2. SRV
    encode_dns_name(&instance_fqdn, &mut pkt);
    pkt.extend_from_slice(&33u16.to_be_bytes());
    pkt.extend_from_slice(&0x8001u16.to_be_bytes());
    pkt.extend_from_slice(&120u32.to_be_bytes());
    let mut srv_rdata = Vec::new();
    srv_rdata.extend_from_slice(&0u16.to_be_bytes()); // priority
    srv_rdata.extend_from_slice(&0u16.to_be_bytes()); // weight
    srv_rdata.extend_from_slice(&port.to_be_bytes());
    encode_dns_name(&host_fqdn, &mut srv_rdata);
    pkt.extend_from_slice(&(srv_rdata.len() as u16).to_be_bytes());
    pkt.extend_from_slice(&srv_rdata);

    // 3. TXT
    encode_dns_name(&instance_fqdn, &mut pkt);
    pkt.extend_from_slice(&16u16.to_be_bytes());
    pkt.extend_from_slice(&0x8001u16.to_be_bytes());
    pkt.extend_from_slice(&120u32.to_be_bytes());
    let txt1 = format!("deviceID={device_id}");
    let txt2 = format!("platform={}", match platform { PeerPlatform::Macos => "macos", PeerPlatform::Windows => "windows" });
    let mut txt_rdata = Vec::new();
    txt_rdata.push(txt1.len() as u8);
    txt_rdata.extend_from_slice(txt1.as_bytes());
    txt_rdata.push(txt2.len() as u8);
    txt_rdata.extend_from_slice(txt2.as_bytes());
    pkt.extend_from_slice(&(txt_rdata.len() as u16).to_be_bytes());
    pkt.extend_from_slice(&txt_rdata);

    // 4. A
    encode_dns_name(&host_fqdn, &mut pkt);
    pkt.extend_from_slice(&1u16.to_be_bytes());
    pkt.extend_from_slice(&0x8001u16.to_be_bytes());
    pkt.extend_from_slice(&120u32.to_be_bytes());
    pkt.extend_from_slice(&4u16.to_be_bytes());
    pkt.extend_from_slice(&ip.octets());

    pkt
}
