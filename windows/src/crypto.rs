use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Key, Nonce};
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use hkdf::Hkdf;
use rand::rngs::OsRng;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use x25519_dalek::{EphemeralSecret, PublicKey as X25519PublicKey};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PeerPlatform {
    Macos,
    Windows,
}

impl Default for PeerPlatform {
    fn default() -> Self {
        Self::Macos
    }
}

impl PeerPlatform {
    pub fn display_name(self) -> &'static str {
        match self {
            Self::Macos => "macOS",
            Self::Windows => "Windows",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandshakeHello {
    pub protocol_version: i32,
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub device_name: String,
    #[serde(default)]
    pub platform: PeerPlatform,
    pub identity_public_key_base64: String,
    pub ephemeral_public_key_base64: String,
    pub nonce_base64: String,
    pub signature_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustedPeer {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    pub device_name: String,
    pub identity_public_key_base64: String,
    #[serde(default)]
    pub added_at: f64,
    #[serde(default)]
    pub last_seen_at: f64,
}

#[derive(Clone)]
pub struct LocalIdentity {
    pub device_id: String,
    pub device_name: String,
    pub platform: PeerPlatform,
    pub signing_key: SigningKey,
}

impl LocalIdentity {
    pub fn identity_public_key_bytes(&self) -> [u8; 32] {
        self.signing_key.verifying_key().to_bytes()
    }

    pub fn identity_public_key_base64(&self) -> String {
        B64.encode(self.identity_public_key_bytes())
    }

    pub fn load_or_create(dir: &Path, device_name: String, platform: PeerPlatform) -> Result<Self, String> {
        #[derive(Serialize, Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct StoredIdentity {
            #[serde(rename = "deviceID")]
            device_id: String,
            private_key_base64: String,
        }

        fs::create_dir_all(dir).map_err(|e| format!("创建身份目录失败: {e}"))?;
        let file = dir.join("identity.json");
        if file.exists() {
            let content = fs::read_to_string(&file).map_err(|e| format!("读取身份文件失败: {e}"))?;
            let stored: StoredIdentity =
                serde_json::from_str(&content).map_err(|e| format!("解析身份文件失败: {e}"))?;
            let raw = B64
                .decode(stored.private_key_base64.as_bytes())
                .map_err(|_| "身份私钥 Base64 无效".to_string())?;
            let key_bytes: [u8; 32] = raw
                .try_into()
                .map_err(|_| "身份私钥长度不为 32 字节".to_string())?;
            let signing_key = SigningKey::from_bytes(&key_bytes);
            return Ok(Self {
                device_id: stored.device_id,
                device_name,
                platform,
                signing_key,
            });
        }

        let mut secret_bytes = [0u8; 32];
        OsRng.fill_bytes(&mut secret_bytes);
        let signing_key = SigningKey::from_bytes(&secret_bytes);
        let device_id = uuid::Uuid::new_v4().to_string().to_uppercase();
        let stored = StoredIdentity {
            device_id: device_id.clone(),
            private_key_base64: B64.encode(signing_key.to_bytes()),
        };
        let json = serde_json::to_string_pretty(&stored).map_err(|e| format!("序列化身份失败: {e}"))?;
        fs::write(&file, json).map_err(|e| format!("写入身份文件失败: {e}"))?;
        Ok(Self {
            device_id,
            device_name,
            platform,
            signing_key,
        })
    }
}

pub struct TrustedPeerStore {
    file: PathBuf,
    peers: Mutex<HashMap<String, TrustedPeer>>,
}

impl TrustedPeerStore {
    pub fn new(dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(dir).map_err(|e| format!("创建信任库目录失败: {e}"))?;
        let file = dir.join("trusted_peers.json");
        let mut map = HashMap::new();
        if file.exists() {
            let raw = fs::read_to_string(&file).map_err(|e| format!("读取信任库失败: {e}"))?;
            let list: Vec<TrustedPeer> =
                serde_json::from_str(&raw).map_err(|e| format!("解析信任库失败: {e}"))?;
            for p in list {
                map.insert(p.device_id.clone(), p);
            }
        }
        Ok(Self {
            file,
            peers: Mutex::new(map),
        })
    }

    pub fn all_peers(&self) -> Vec<TrustedPeer> {
        let guard = self.peers.lock().unwrap();
        let mut list: Vec<TrustedPeer> = guard.values().cloned().collect();
        list.sort_by(|a, b| a.device_name.cmp(&b.device_name));
        list
    }

    pub fn is_trusted(&self, device_id: &str, identity_pub_b64: &str) -> bool {
        let guard = self.peers.lock().unwrap();
        matches!(guard.get(device_id), Some(p) if p.identity_public_key_base64 == identity_pub_b64)
    }

    pub fn trust(&self, mut peer: TrustedPeer) -> Result<(), String> {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);
        let mut guard = self.peers.lock().unwrap();
        if let Some(old) = guard.get(&peer.device_id) {
            if old.identity_public_key_base64 == peer.identity_public_key_base64 {
                peer.added_at = old.added_at;
            }
        } else if peer.added_at == 0.0 {
            peer.added_at = now;
        }
        peer.last_seen_at = now;
        guard.insert(peer.device_id.clone(), peer);
        self.persist_locked(&guard)
    }

    pub fn remove(&self, device_id: &str) -> Result<(), String> {
        let mut guard = self.peers.lock().unwrap();
        guard.remove(device_id);
        self.persist_locked(&guard)
    }

    fn persist_locked(&self, map: &HashMap<String, TrustedPeer>) -> Result<(), String> {
        let mut list: Vec<&TrustedPeer> = map.values().collect();
        list.sort_by(|a, b| a.device_id.cmp(&b.device_id));
        let json = serde_json::to_string_pretty(&list).map_err(|e| format!("序列化信任库失败: {e}"))?;
        fs::write(&self.file, json).map_err(|e| format!("写入信任库失败: {e}"))?;
        Ok(())
    }
}

pub struct SessionCrypto {
    local_identity: LocalIdentity,
    ephemeral_secret: Option<EphemeralSecret>,
    ephemeral_pub_bytes: [u8; 32],
    local_nonce: [u8; 16],
    state: Mutex<CryptoState>,
}

struct CryptoState {
    cipher: Option<Aes256Gcm>,
    send_counter: u64,
    recv_counter: u64,
    send_dir_salt: u8,
    recv_dir_salt: u8,
    pairing_code: Option<String>,
    remote_hello: Option<HandshakeHello>,
}

impl SessionCrypto {
    pub fn new(local_identity: LocalIdentity) -> Self {
        let ephemeral_secret = EphemeralSecret::random_from_rng(OsRng);
        let ephemeral_pub_bytes = X25519PublicKey::from(&ephemeral_secret).to_bytes();
        let mut local_nonce = [0u8; 16];
        OsRng.fill_bytes(&mut local_nonce);

        Self {
            local_identity,
            ephemeral_secret: Some(ephemeral_secret),
            ephemeral_pub_bytes,
            local_nonce,
            state: Mutex::new(CryptoState {
                cipher: None,
                send_counter: 0,
                recv_counter: 0,
                send_dir_salt: 0,
                recv_dir_salt: 0,
                pairing_code: None,
                remote_hello: None,
            }),
        }
    }

    pub fn make_local_hello(&self) -> HandshakeHello {
        let transcript = Self::signing_transcript(
            &self.local_identity.device_id,
            &self.local_identity.identity_public_key_bytes(),
            &self.ephemeral_pub_bytes,
            &self.local_nonce,
        );
        let sig = self.local_identity.signing_key.sign(&transcript);
        HandshakeHello {
            protocol_version: 1,
            device_id: self.local_identity.device_id.clone(),
            device_name: self.local_identity.device_name.clone(),
            platform: self.local_identity.platform,
            identity_public_key_base64: self.local_identity.identity_public_key_base64(),
            ephemeral_public_key_base64: B64.encode(self.ephemeral_pub_bytes),
            nonce_base64: B64.encode(self.local_nonce),
            signature_base64: B64.encode(sig.to_bytes()),
        }
    }

    pub fn process_remote_hello(&mut self, hello: HandshakeHello) -> Result<String, String> {
        let remote_id_bytes: [u8; 32] = B64
            .decode(hello.identity_public_key_base64.as_bytes())
            .map_err(|_| "对端身份公钥 Base64 无效".to_string())?
            .try_into()
            .map_err(|_| "对端身份公钥长度无效".to_string())?;
        let remote_eph_bytes: [u8; 32] = B64
            .decode(hello.ephemeral_public_key_base64.as_bytes())
            .map_err(|_| "对端临时公钥 Base64 无效".to_string())?
            .try_into()
            .map_err(|_| "对端临时公钥长度无效".to_string())?;
        let remote_nonce = B64
            .decode(hello.nonce_base64.as_bytes())
            .map_err(|_| "对端 nonce Base64 无效".to_string())?;
        let sig_bytes: [u8; 64] = B64
            .decode(hello.signature_base64.as_bytes())
            .map_err(|_| "对端签名 Base64 无效".to_string())?
            .try_into()
            .map_err(|_| "对端签名长度无效".to_string())?;

        let verifying_key = VerifyingKey::from_bytes(&remote_id_bytes)
            .map_err(|_| "对端 Ed25519 公钥格式无效".to_string())?;
        let signature = Signature::from_bytes(&sig_bytes);
        let transcript = Self::signing_transcript(
            &hello.device_id,
            &remote_id_bytes,
            &remote_eph_bytes,
            &remote_nonce,
        );
        verifying_key
            .verify(&transcript, &signature)
            .map_err(|_| "对端身份签名校验失败".to_string())?;

        let secret = self
            .ephemeral_secret
            .take()
            .ok_or_else(|| "重复执行密钥协商".to_string())?;
        let shared = secret.diffie_hellman(&X25519PublicKey::from(remote_eph_bytes));

        let local_pub = self.local_identity.identity_public_key_bytes();
        let local_eph = self.ephemeral_pub_bytes;
        let local_is_smaller = local_pub.as_slice() < remote_id_bytes.as_slice()
            || (local_pub == remote_id_bytes && local_eph.as_slice() < remote_eph_bytes.as_slice());

        let mut sas_input = Vec::with_capacity(128);
        let mut hkdf_salt = Vec::with_capacity(16 + remote_nonce.len());
        if local_is_smaller {
            sas_input.extend_from_slice(&local_pub);
            sas_input.extend_from_slice(&local_eph);
            sas_input.extend_from_slice(&remote_id_bytes);
            sas_input.extend_from_slice(&remote_eph_bytes);
            hkdf_salt.extend_from_slice(&self.local_nonce);
            hkdf_salt.extend_from_slice(&remote_nonce);
        } else {
            sas_input.extend_from_slice(&remote_id_bytes);
            sas_input.extend_from_slice(&remote_eph_bytes);
            sas_input.extend_from_slice(&local_pub);
            sas_input.extend_from_slice(&local_eph);
            hkdf_salt.extend_from_slice(&remote_nonce);
            hkdf_salt.extend_from_slice(&self.local_nonce);
        }

        let hk = Hkdf::<Sha256>::new(Some(&hkdf_salt), shared.as_bytes());
        let mut okm = [0u8; 32];
        hk.expand(b"MagicKVM-Session-v1", &mut okm)
            .map_err(|_| "HKDF 派生会话密钥失败".to_string())?;
        let cipher = Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(&okm));

        let digest = Sha256::digest(&sas_input);
        let raw_num = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]);
        let code_int = raw_num % 1_000_000;
        let code = format!("{:03} {:03}", code_int / 1000, code_int % 1000);

        let mut st = self.state.lock().unwrap();
        st.cipher = Some(cipher);
        st.send_counter = 0;
        st.recv_counter = 0;
        st.send_dir_salt = if local_is_smaller { 0x01 } else { 0x02 };
        st.recv_dir_salt = if local_is_smaller { 0x02 } else { 0x01 };
        st.pairing_code = Some(code.clone());
        st.remote_hello = Some(hello);
        Ok(code)
    }

    pub fn encrypt(&self, plaintext: &[u8]) -> Result<Vec<u8>, String> {
        let mut st = self.state.lock().unwrap();
        let seq = st.send_counter;
        st.send_counter = st.send_counter.wrapping_add(1);
        let dir_salt = st.send_dir_salt;
        let nonce_bytes = Self::make_gcm_nonce(dir_salt, seq);
        let cipher = st
            .cipher
            .as_ref()
            .ok_or_else(|| "安全密钥协商尚未完成".to_string())?;
        let ciphertext = cipher
            .encrypt(Nonce::from_slice(&nonce_bytes), plaintext)
            .map_err(|_| "AES-GCM 加密失败".to_string())?;

        let mut out = Vec::with_capacity(8 + 12 + ciphertext.len());
        out.extend_from_slice(&seq.to_be_bytes());
        out.extend_from_slice(&nonce_bytes);
        out.extend_from_slice(&ciphertext);
        Ok(out)
    }

    pub fn decrypt(&self, packet: &[u8]) -> Result<Vec<u8>, String> {
        if packet.len() <= 8 + 12 + 16 {
            return Err("密文包长度不足".into());
        }
        let seq = u64::from_be_bytes(packet[0..8].try_into().unwrap());
        let packet_nonce = &packet[8..20];
        let ciphertext_and_tag = &packet[20..];

        let mut st = self.state.lock().unwrap();
        if st.cipher.is_none() {
            return Err("安全密钥协商尚未完成".into());
        }
        if seq != st.recv_counter {
            return Err(format!(
                "消息序号异常（期望 {}, 收到 {}）",
                st.recv_counter, seq
            ));
        }
        let expected_nonce = Self::make_gcm_nonce(st.recv_dir_salt, seq);
        if packet_nonce != expected_nonce.as_slice() {
            return Err("消息 Nonce 校验失败".into());
        }
        st.recv_counter = st.recv_counter.wrapping_add(1);
        let cipher = st.cipher.as_ref().unwrap();
        cipher
            .decrypt(Nonce::from_slice(packet_nonce), ciphertext_and_tag)
            .map_err(|_| "消息解密或认证标签校验失败".to_string())
    }

    fn make_gcm_nonce(direction: u8, sequence: u64) -> [u8; 12] {
        let mut data = [0u8; 12];
        data[0] = direction;
        data[1] = b'M';
        data[2] = b'K';
        data[3] = b'V';
        data[4..12].copy_from_slice(&sequence.to_be_bytes());
        data
    }

    fn signing_transcript(
        device_id: &str,
        identity_pub: &[u8],
        ephemeral_pub: &[u8],
        nonce: &[u8],
    ) -> Vec<u8> {
        let mut data = Vec::with_capacity(21 + device_id.len() + 64 + nonce.len());
        data.extend_from_slice(b"MagicKVM-Identity-v1:");
        data.extend_from_slice(device_id.as_bytes());
        data.extend_from_slice(identity_pub);
        data.extend_from_slice(ephemeral_pub);
        data.extend_from_slice(nonce);
        data
    }
}
