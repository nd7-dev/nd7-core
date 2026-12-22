//! Hybrid post-quantum (`X25519MLKEM768`) `rustls` [`CryptoProvider`].
//!
//! Combines `ring`'s battle-tested TLS 1.3 primitives (including `X25519`,
//! AES-GCM, ChaCha20-Poly1305, SHA-256/384, and Ed25519) with Cryspen's
//! formally verified, pure-Rust FIPS 203 `libcrux-ml-kem` (`ML-KEM-768`),
//! adding zero C dependencies or cross-compilation toolchains.
//!
//! Wire format follows `draft-ietf-tls-ecdhe-mlkem` (`NamedGroup::X25519MLKEM768`):
//! - Client key share: `MLKEM768_EK (1184 B) || X25519_PK (32 B)` = 1216 B
//! - Server key share: `MLKEM768_CT (1088 B) || X25519_PK (32 B)` = 1120 B
//! - Shared secret:    `MLKEM768_SS (32 B)   || X25519_SS (32 B)` = 64 B
//!
//! Implementing [`ActiveKeyExchange::hybrid_component`] advertises the `X25519`
//! share alongside `X25519MLKEM768` so classical-only peers fall back in 1-RTT
//! without a `HelloRetryRequest`.

use std::sync::{Arc, OnceLock};

use libcrux_ml_kem::{
    KEY_GENERATION_SEED_SIZE, SHARED_SECRET_SIZE,
    mlkem768::{self, MlKem768Ciphertext, MlKem768KeyPair, MlKem768PublicKey},
};
use rustls::{
    Error, NamedGroup, PeerMisbehaved, ProtocolVersion,
    crypto::{
        ActiveKeyExchange, CompletedKeyExchange, CryptoProvider, SharedSecret, SupportedKxGroup,
        ring as rustls_ring,
    },
    ffdhe_groups::FfdheGroup,
};

const INVALID_KEY_SHARE: Error = Error::PeerMisbehaved(PeerMisbehaved::InvalidKeyShare);

const X25519_SHARE_LEN: usize = 32;
const MLKEM768_ENCAP_KEY_LEN: usize = 1184;
const MLKEM768_CIPHERTEXT_LEN: usize = 1088;

/// Standalone FIPS 203 ML-KEM-768 key exchange group backed by `libcrux-ml-kem`.
static MLKEM768: &dyn SupportedKxGroup = &MlKem768KxGroup;

/// Standard hybrid `X25519MLKEM768` (`0x11ec`) TLS 1.3 key exchange group.
pub static X25519MLKEM768: &dyn SupportedKxGroup = &HybridKxGroup {
    classical: rustls_ring::kx_group::X25519,
    post_quantum: MLKEM768,
    name: NamedGroup::X25519MLKEM768,
    classical_share_len: X25519_SHARE_LEN,
    pq_client_share_len: MLKEM768_ENCAP_KEY_LEN,
    pq_server_share_len: MLKEM768_CIPHERTEXT_LEN,
};

/// Returns the shared process-wide `rustls` [`CryptoProvider`] that prefers
/// hybrid post-quantum [`X25519MLKEM768`] while retaining `ring`'s classical
/// key exchange groups (`X25519`, `SECP256R1`, `SECP384R1`) for fallback.
///
/// Cached behind a [`OnceLock`] so callers (including `ureq` connection pools)
/// share pointer identity without reallocating.
pub fn crypto_provider() -> Arc<CryptoProvider> {
    static PROVIDER: OnceLock<Arc<CryptoProvider>> = OnceLock::new();
    Arc::clone(PROVIDER.get_or_init(|| {
        let mut provider = rustls_ring::default_provider();
        let mut kx_groups = Vec::with_capacity(1 + provider.kx_groups.len());
        kx_groups.push(X25519MLKEM768);
        kx_groups.extend(provider.kx_groups);
        provider.kx_groups = kx_groups;
        Arc::new(provider)
    }))
}

fn fill_secure_random(out: &mut [u8]) -> Result<(), Error> {
    rustls_ring::default_provider()
        .secure_random
        .fill(out)
        .map_err(|_| Error::FailedToGetRandomBytes)
}

#[derive(Debug)]
struct MlKem768KxGroup;

struct ActiveMlKem768 {
    key_pair: MlKem768KeyPair,
}

impl SupportedKxGroup for MlKem768KxGroup {
    fn start(&self) -> Result<Box<dyn ActiveKeyExchange>, Error> {
        let mut randomness = [0u8; KEY_GENERATION_SEED_SIZE];
        fill_secure_random(&mut randomness)?;
        let key_pair = mlkem768::generate_key_pair(randomness);
        Ok(Box::new(ActiveMlKem768 { key_pair }))
    }

    fn start_and_complete(&self, client_share: &[u8]) -> Result<CompletedKeyExchange, Error> {
        let pk = MlKem768PublicKey::try_from(client_share).map_err(|_| INVALID_KEY_SHARE)?;
        if !mlkem768::validate_public_key(&pk) {
            return Err(INVALID_KEY_SHARE);
        }
        let mut randomness = [0u8; SHARED_SECRET_SIZE];
        fill_secure_random(&mut randomness)?;
        let (ct, ss) = mlkem768::encapsulate(&pk, randomness);
        Ok(CompletedKeyExchange {
            group: NamedGroup::MLKEM768,
            pub_key: ct.as_slice().to_vec(),
            secret: SharedSecret::from(ss.as_slice()),
        })
    }

    fn ffdhe_group(&self) -> Option<FfdheGroup<'static>> {
        None
    }

    fn name(&self) -> NamedGroup {
        NamedGroup::MLKEM768
    }

    fn usable_for_version(&self, version: ProtocolVersion) -> bool {
        version == ProtocolVersion::TLSv1_3
    }
}

impl ActiveKeyExchange for ActiveMlKem768 {
    fn complete(self: Box<Self>, peer_pub_key: &[u8]) -> Result<SharedSecret, Error> {
        let ct = MlKem768Ciphertext::try_from(peer_pub_key).map_err(|_| INVALID_KEY_SHARE)?;
        let ss = mlkem768::decapsulate(self.key_pair.private_key(), &ct);
        Ok(SharedSecret::from(ss.as_slice()))
    }

    fn pub_key(&self) -> &[u8] {
        self.key_pair.public_key().as_slice()
    }

    fn ffdhe_group(&self) -> Option<FfdheGroup<'static>> {
        None
    }

    fn group(&self) -> NamedGroup {
        NamedGroup::MLKEM768
    }
}

#[derive(Debug)]
struct HybridKxGroup {
    classical: &'static dyn SupportedKxGroup,
    post_quantum: &'static dyn SupportedKxGroup,
    name: NamedGroup,
    classical_share_len: usize,
    pq_client_share_len: usize,
    pq_server_share_len: usize,
}

impl HybridKxGroup {
    fn split_pq_first(share: &[u8], pq_len: usize, classical_len: usize) -> Option<(&[u8], &[u8])> {
        if share.len() != pq_len + classical_len {
            return None;
        }
        Some(share.split_at(pq_len))
    }
}

impl SupportedKxGroup for HybridKxGroup {
    fn start(&self) -> Result<Box<dyn ActiveKeyExchange>, Error> {
        let classical = self.classical.start()?;
        let post_quantum = self.post_quantum.start()?;

        let mut combined_pub_key =
            Vec::with_capacity(post_quantum.pub_key().len() + classical.pub_key().len());
        combined_pub_key.extend_from_slice(post_quantum.pub_key());
        combined_pub_key.extend_from_slice(classical.pub_key());

        Ok(Box::new(ActiveHybrid {
            classical,
            post_quantum,
            name: self.name,
            classical_share_len: self.classical_share_len,
            pq_server_share_len: self.pq_server_share_len,
            combined_pub_key,
        }))
    }

    fn start_and_complete(&self, client_share: &[u8]) -> Result<CompletedKeyExchange, Error> {
        let (pq_share, classical_share) = Self::split_pq_first(
            client_share,
            self.pq_client_share_len,
            self.classical_share_len,
        )
        .ok_or(INVALID_KEY_SHARE)?;

        let cl = self.classical.start_and_complete(classical_share)?;
        let pq = self.post_quantum.start_and_complete(pq_share)?;

        let mut combined_pub_key = Vec::with_capacity(pq.pub_key.len() + cl.pub_key.len());
        combined_pub_key.extend_from_slice(&pq.pub_key);
        combined_pub_key.extend_from_slice(&cl.pub_key);

        let mut combined_secret =
            Vec::with_capacity(pq.secret.secret_bytes().len() + cl.secret.secret_bytes().len());
        combined_secret.extend_from_slice(pq.secret.secret_bytes());
        combined_secret.extend_from_slice(cl.secret.secret_bytes());

        Ok(CompletedKeyExchange {
            group: self.name,
            pub_key: combined_pub_key,
            secret: SharedSecret::from(combined_secret),
        })
    }

    fn ffdhe_group(&self) -> Option<FfdheGroup<'static>> {
        None
    }

    fn name(&self) -> NamedGroup {
        self.name
    }

    fn usable_for_version(&self, version: ProtocolVersion) -> bool {
        version == ProtocolVersion::TLSv1_3
    }
}

struct ActiveHybrid {
    classical: Box<dyn ActiveKeyExchange>,
    post_quantum: Box<dyn ActiveKeyExchange>,
    name: NamedGroup,
    classical_share_len: usize,
    pq_server_share_len: usize,
    combined_pub_key: Vec<u8>,
}

impl ActiveKeyExchange for ActiveHybrid {
    fn complete(self: Box<Self>, peer_pub_key: &[u8]) -> Result<SharedSecret, Error> {
        let (pq_share, classical_share) = HybridKxGroup::split_pq_first(
            peer_pub_key,
            self.pq_server_share_len,
            self.classical_share_len,
        )
        .ok_or(INVALID_KEY_SHARE)?;

        let cl = self.classical.complete(classical_share)?;
        let pq = self.post_quantum.complete(pq_share)?;

        let mut combined_secret =
            Vec::with_capacity(pq.secret_bytes().len() + cl.secret_bytes().len());
        combined_secret.extend_from_slice(pq.secret_bytes());
        combined_secret.extend_from_slice(cl.secret_bytes());
        Ok(SharedSecret::from(combined_secret))
    }

    fn hybrid_component(&self) -> Option<(NamedGroup, &[u8])> {
        Some((self.classical.group(), self.classical.pub_key()))
    }

    fn complete_hybrid_component(
        self: Box<Self>,
        peer_pub_key: &[u8],
    ) -> Result<SharedSecret, Error> {
        self.classical.complete(peer_pub_key)
    }

    fn pub_key(&self) -> &[u8] {
        &self.combined_pub_key
    }

    fn ffdhe_group(&self) -> Option<FfdheGroup<'static>> {
        None
    }

    fn group(&self) -> NamedGroup {
        self.name
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::{
        ClientConfig, ClientConnection, RootCertStore, ServerConfig, ServerConnection,
        pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName},
    };

    fn test_server_cert() -> (CertificateDer<'static>, PrivateKeyDer<'static>) {
        let key_pair = rcgen::KeyPair::generate_for(&rcgen::PKCS_ED25519).unwrap();
        let mut params = rcgen::CertificateParams::new(vec!["localhost".to_owned()]).unwrap();
        params.distinguished_name = rcgen::DistinguishedName::new();
        let cert = params.self_signed(&key_pair).unwrap();
        (
            CertificateDer::from(cert.der().to_vec()),
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_pair.serialize_der())),
        )
    }

    fn run_in_memory_handshake(
        client_provider: Arc<CryptoProvider>,
        server_provider: Arc<CryptoProvider>,
    ) -> (NamedGroup, NamedGroup) {
        let (cert, key) = test_server_cert();
        let mut roots = RootCertStore::empty();
        roots.add(cert.clone()).unwrap();

        let server_cfg = Arc::new(
            ServerConfig::builder_with_provider(server_provider)
                .with_protocol_versions(&[&rustls::version::TLS13])
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(vec![cert], key)
                .unwrap(),
        );
        let client_cfg = Arc::new(
            ClientConfig::builder_with_provider(client_provider)
                .with_protocol_versions(&[&rustls::version::TLS13])
                .unwrap()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let mut client =
            ClientConnection::new(client_cfg, ServerName::try_from("localhost").unwrap()).unwrap();
        let mut server = ServerConnection::new(server_cfg).unwrap();

        let mut buf = Vec::new();
        while client.is_handshaking() || server.is_handshaking() {
            buf.clear();
            client.write_tls(&mut buf).unwrap();
            if !buf.is_empty() {
                server.read_tls(&mut &buf[..]).unwrap();
                server.process_new_packets().unwrap();
            }

            buf.clear();
            server.write_tls(&mut buf).unwrap();
            if !buf.is_empty() {
                client.read_tls(&mut &buf[..]).unwrap();
                client.process_new_packets().unwrap();
            }
        }

        let client_group = client.negotiated_key_exchange_group().unwrap().name();
        let server_group = server.negotiated_key_exchange_group().unwrap().name();
        (client_group, server_group)
    }

    #[test]
    fn provider_is_cached_and_prefers_x25519_mlkem768() {
        let a = crypto_provider();
        let b = crypto_provider();
        assert!(Arc::ptr_eq(&a, &b));
        assert_eq!(a.kx_groups[0].name(), NamedGroup::X25519MLKEM768);
        assert!(a.kx_groups.iter().any(|g| g.name() == NamedGroup::X25519));
    }

    #[test]
    fn x25519_mlkem768_roundtrip_and_share_sizes() {
        let client = X25519MLKEM768.start().unwrap();
        assert_eq!(client.group(), NamedGroup::X25519MLKEM768);
        assert_eq!(
            client.pub_key().len(),
            MLKEM768_ENCAP_KEY_LEN + X25519_SHARE_LEN
        );
        let (hybrid_group, hybrid_pk) = client.hybrid_component().unwrap();
        assert_eq!(hybrid_group, NamedGroup::X25519);
        assert_eq!(hybrid_pk.len(), X25519_SHARE_LEN);

        let server = X25519MLKEM768.start_and_complete(client.pub_key()).unwrap();
        assert_eq!(server.group, NamedGroup::X25519MLKEM768);
        assert_eq!(
            server.pub_key.len(),
            MLKEM768_CIPHERTEXT_LEN + X25519_SHARE_LEN
        );
        assert_eq!(server.secret.secret_bytes().len(), 64);

        let client_secret = client.complete(&server.pub_key).unwrap();
        assert_eq!(client_secret.secret_bytes(), server.secret.secret_bytes());
    }

    #[test]
    fn rejects_malformed_shares_and_invalid_mlkem_modulus() {
        // Truncated client share.
        assert!(X25519MLKEM768.start_and_complete(&[0u8; 32]).is_err());

        // Oversized client share.
        assert!(
            X25519MLKEM768
                .start_and_complete(&[0u8; MLKEM768_ENCAP_KEY_LEN + X25519_SHARE_LEN + 1])
                .is_err()
        );

        // FIPS 203 Section 7.2: 0xFF bytes encode polynomial coefficients 4095 >= q (3329).
        let mut bad_modulus = vec![0xFFu8; MLKEM768_ENCAP_KEY_LEN + X25519_SHARE_LEN];
        bad_modulus[MLKEM768_ENCAP_KEY_LEN..].copy_from_slice(&[7u8; X25519_SHARE_LEN]);
        assert!(X25519MLKEM768.start_and_complete(&bad_modulus).is_err());

        // Wrong server share length on client completion.
        let client = X25519MLKEM768.start().unwrap();
        assert!(client.complete(&[0u8; 64]).is_err());
    }

    #[test]
    fn rustls_handshake_negotiates_x25519_mlkem768() {
        let (cg, sg) = run_in_memory_handshake(crypto_provider(), crypto_provider());
        assert_eq!(cg, NamedGroup::X25519MLKEM768);
        assert_eq!(sg, NamedGroup::X25519MLKEM768);
    }

    #[test]
    fn rustls_pq_client_falls_back_to_x25519_against_classical_server() {
        let classical = Arc::new(rustls_ring::default_provider());
        let (cg, sg) = run_in_memory_handshake(crypto_provider(), classical);
        assert_eq!(cg, NamedGroup::X25519);
        assert_eq!(sg, NamedGroup::X25519);
    }

    #[test]
    fn rustls_classical_client_falls_back_to_x25519_against_pq_server() {
        let classical = Arc::new(rustls_ring::default_provider());
        let (cg, sg) = run_in_memory_handshake(classical, crypto_provider());
        assert_eq!(cg, NamedGroup::X25519);
        assert_eq!(sg, NamedGroup::X25519);
    }
}
