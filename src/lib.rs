//! What the server and the client share: the wire format and the QUIC setup.
//!
//! Wire format, after QUIC's own encryption:
//! - The client opens a bidirectional stream and sends its 32-byte proof (`keys`)
//!   and `u32 width wanted, u32 screen width, u32 screen height` (points, for a virtual display),
//!   `u32 most pixels` (what its GPU decodes; 0 for no limit), `u32 build` (0 when not an app).
//! - A newer client, server to client, the same way: `u8 4`, the app zipped. The server answers
//!   `u8 ok (1; 0 wrong key, 2 no picture), u32 width, u32 height`; then the client sends 32-byte input events (`native/rd.h`).
//! - The server opens a unidirectional stream of frames: `u8 1, u32 len, payload`, where payload is
//!   `u8 key, u16 sps_len, sps, u16 pps_len, pps, AVCC data`.
//! - Clipboard, both ways: one more unidirectional stream per copy, `u8 kind (1 text, 2 PNG), data`.
//! - The pointer's shape, server to client, the same way: `u8 3, f32 hot x, hot y, width, height`
//!   (points), PNG.

use std::{sync::Arc, time::Duration};

pub const DEFAULT_PORT: u16 = 7420;
pub const EVENT_SIZE: usize = 32;
pub const EV_RELEASE_ALL: u8 = 5;
pub const EV_KEYFRAME: u8 = 6;
pub const EV_AUDIO: u8 = 7;
/// Sound travels as QUIC datagrams, `u32 sequence` and 5 ms of 48 kHz 16-bit stereo: a lost one
/// is a 5 ms gap, never a delay for the ones after it.
pub const AUDIO_FRAMES: usize = 240;
pub const SERVER_NAME: &str = "remote-desk";

pub fn transport() -> quinn::TransportConfig {
    let mut t = quinn::TransportConfig::default();
    // A lost link shows within 5 seconds (a server that just quits sends nothing).
    t.max_idle_timeout(Some(Duration::from_secs(5).try_into().unwrap()));
    t.keep_alive_interval(Some(Duration::from_secs(1)));
    // A small send buffer: when the link is slow, frames are dropped at the source instead of
    // queuing up and making the picture late.
    t.send_window(384 * 1024);
    t.congestion_controller_factory(Arc::new(quinn::congestion::BbrConfig::default()));
    t
}

/// The frame message the server sends.
pub fn frame_message(data: &[u8], key: bool, sps: &[u8], pps: &[u8]) -> Vec<u8> {
    let payload = 1 + 2 + sps.len() + 2 + pps.len() + data.len();
    let mut m = Vec::with_capacity(5 + payload);
    m.push(1);
    m.extend_from_slice(&(payload as u32).to_le_bytes());
    m.push(key as u8);
    m.extend_from_slice(&(sps.len() as u16).to_le_bytes());
    m.extend_from_slice(sps);
    m.extend_from_slice(&(pps.len() as u16).to_le_bytes());
    m.extend_from_slice(pps);
    m.extend_from_slice(data);
    m
}

pub struct Frame<'a> {
    pub key: bool,
    pub sps: &'a [u8],
    pub pps: &'a [u8],
    pub data: &'a [u8],
}

pub fn parse_frame(p: &[u8]) -> Option<Frame<'_>> {
    let key = *p.first()? != 0;
    let (sps, rest) = take16(&p[1..])?;
    let (pps, data) = take16(rest)?;
    Some(Frame { key, sps, pps, data })
}

fn take16(p: &[u8]) -> Option<(&[u8], &[u8])> {
    let n = u16::from_le_bytes([*p.first()?, *p.get(1)?]) as usize;
    let rest = &p[2..];
    (rest.len() >= n).then(|| rest.split_at(n))
}

extern "C" {
    fn rd_clip_poll(data: *mut *mut u8, len: *mut usize, kind: *mut i32) -> i32;
    pub fn rd_clip_free(data: *mut u8);
    fn rd_clip_set(data: *const u8, len: usize, kind: i32);
}

const CLIP_MAX: usize = 32 << 20;

/// Sends this Mac's clipboard whenever it changes.
pub async fn clip_out(conn: &quinn::Connection) -> anyhow::Result<()> {
    let mut tick = tokio::time::interval(Duration::from_millis(500));
    loop {
        tick.tick().await;
        let copied = tokio::task::spawn_blocking(|| {
            let (mut p, mut n, mut kind) = (std::ptr::null_mut(), 0usize, 0i32);
            if unsafe { rd_clip_poll(&mut p, &mut n, &mut kind) } == 0 {
                return None;
            }
            let data = slice(p, n).to_vec();
            unsafe { rd_clip_free(p) };
            Some((kind as u8, data))
        })
        .await?;
        if let Some((kind, data)) = copied {
            let mut s = conn.open_uni().await?;
            s.write_all(&[kind]).await?;
            s.write_all(&data).await?;
            s.finish()?;
        }
    }
}

/// Puts what the other Mac copied on this one's clipboard.
pub async fn clip_in(mut s: quinn::RecvStream) -> anyhow::Result<()> {
    let d = s.read_to_end(CLIP_MAX + 1).await?;
    clip_set(&d).await;
    Ok(())
}

/// The same, for a copy already read: `u8 kind, data`.
pub async fn clip_set(d: &[u8]) {
    if d.len() > 1 && (d[0] == 1 || d[0] == 2) {
        let d = d.to_vec();
        let _ = tokio::task::spawn_blocking(move || unsafe { rd_clip_set(d[1..].as_ptr(), d.len() - 1, d[0] as i32) }).await;
    }
}

pub fn slice<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if p.is_null() || n == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(p, n) }
    }
}

/// Everything both sides derive from the connection key the server prints: the server's
/// Ed25519 key (so the client can check it talks to the real server), and the proof the
/// client sends (so only someone with the key gets in). The key itself never goes on the wire.
pub struct Keys {
    pub pkcs8: Vec<u8>,
    pub spki: Vec<u8>,
    pub auth: [u8; 32],
}

pub fn normalize_key(s: &str) -> String {
    s.chars().filter(|c| c.is_ascii_hexdigit()).collect::<String>().to_ascii_lowercase()
}

pub fn keys(secret: &str) -> Keys {
    use ring::{digest, signature::KeyPair};
    let secret = normalize_key(secret);
    let hash = |label: &str| {
        let mut ctx = digest::Context::new(&digest::SHA256);
        ctx.update(label.as_bytes());
        ctx.update(secret.as_bytes());
        let mut out = [0u8; 32];
        out.copy_from_slice(ctx.finish().as_ref());
        out
    };
    let seed = hash("remote-desk server key v1:");
    let pair = ring::signature::Ed25519KeyPair::from_seed_unchecked(&seed).expect("ed25519 seed");
    // PKCS#8 v1 and SubjectPublicKeyInfo for Ed25519 (RFC 8410).
    let mut pkcs8 = hex("302e020100300506032b657004220420");
    pkcs8.extend_from_slice(&seed);
    let mut spki = hex("302a300506032b6570032100");
    spki.extend_from_slice(pair.public_key().as_ref());
    Keys { pkcs8, spki, auth: hash("remote-desk client proof v1:") }
}

fn hex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}

/// Readable form of a key: groups of four.
pub fn pretty_key(k: &str) -> String {
    k.as_bytes().chunks(4).map(|c| std::str::from_utf8(c).unwrap()).collect::<Vec<_>>().join("-")
}
