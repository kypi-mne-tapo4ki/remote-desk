//! What the server and the client share: the wire format and the QUIC setup.
//!
//! Wire format, after QUIC's own encryption:
//! - The client opens a bidirectional stream and sends its 32-byte proof (`keys`)
//!   and `u32 width wanted, u32 screen width, u32 screen height` (points, for a virtual display),
//!   `u32 most pixels` (what its GPU decodes; 0 for no limit), `u32 build` (0 when not an app).
//!   The server answers `u8 ok (1; 0 wrong key, 2 no picture), u32 width, u32 height`; then the
//!   client sends 32-byte input events (`native/rd.h`).
//! - The server opens a unidirectional stream of frames: `u8 1, u32 len, payload`, where payload is
//!   `u8 key, u16 sps_len, sps, u16 pps_len, pps, AVCC data`.
//! - Clipboard, both ways: one more unidirectional stream per copy, `u8 kind (1 text, 2 PNG), data`.
//! - A newer client, server to client, the same way: `u8 4`, the app zipped.
//! - Sound, server to client: QUIC datagrams (`AUDIO_FRAMES`).
//! - The pointer's shape, server to client, the same way: `u8 3, f32 hot x, hot y, width, height`
//!   (points), PNG.
//! - Files, both ways: `u8 5, u8 why (1 copied, 2 dropped), u64 size`, the files zipped by ditto.
//!   Copied ones only go when the other side pastes: `u8 7` says files were copied, the receiver
//!   of copied files answers `u8 6` once they are on its clipboard.

use std::{sync::Arc, time::Duration};

pub const DEFAULT_PORT: u16 = 7420;
pub const EVENT_SIZE: usize = 32;
pub const EV_RELEASE_ALL: u8 = 5;
pub const EV_KEYFRAME: u8 = 6;
pub const EV_AUDIO: u8 = 7;
pub const EV_FETCH_FILES: u8 = 8;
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
    fn rd_files_received(zip: *const std::ffi::c_char, why: i32);
    fn rd_clip_take_files() -> *mut std::ffi::c_char;
}

/// Zips the files copied on this Mac for the other one, which is pasting them.
pub async fn send_copied_files(conn: &quinn::Connection) -> anyhow::Result<()> {
    let zip = tokio::task::spawn_blocking(|| {
        let p = unsafe { rd_clip_take_files() };
        if p.is_null() {
            return None;
        }
        let s = unsafe { std::ffi::CStr::from_ptr(p) }.to_string_lossy().into_owned();
        unsafe { rd_clip_free(p as *mut u8) };
        Some(s)
    })
    .await?;
    match zip {
        Some(z) => send_files(conn, &z, FILES_COPIED).await,
        None => Ok(()),
    }
}

pub const FILES_COPIED: u8 = 1;
pub const FILES_DROPPED: u8 = 2;

static PROGRESS: std::sync::OnceLock<fn(&str)> = std::sync::OnceLock::new();

/// Where file transfers say how far they got (the client's title); nowhere by default.
pub fn on_progress(f: fn(&str)) {
    let _ = PROGRESS.set(f);
}

fn progress(what: &str, done: u64, size: u64) {
    if let Some(f) = PROGRESS.get() {
        if done >= size {
            f("");
        } else {
            f(&format!("{what}: {}%", done * 100 / size.max(1)));
        }
    }
}

/// Sends the zip at `zip` (made by `rd_clip_poll` or a drop) and deletes it. Behind the video:
/// a big copy mustn't freeze the picture.
pub async fn send_files(conn: &quinn::Connection, zip: &str, why: u8) -> anyhow::Result<()> {
    use tokio::io::AsyncReadExt;
    let r = async {
        let mut f = tokio::fs::File::open(zip).await?;
        let size = f.metadata().await?.len();
        let mut s = conn.open_uni().await?;
        s.set_priority(-10)?;
        s.write_all(&[5, why]).await?;
        s.write_all(&size.to_le_bytes()).await?;
        let mut buf = vec![0u8; 256 << 10];
        let (mut sent, mut shown) = (0u64, u64::MAX);
        loop {
            let n = f.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            s.write_all(&buf[..n]).await?;
            sent += n as u64;
            if sent * 100 / size.max(1) != shown {
                shown = sent * 100 / size.max(1);
                progress("Отправка файлов", sent, size);
            }
        }
        s.finish()?;
        Ok::<_, anyhow::Error>(())
    }
    .await;
    progress("", 1, 1);
    let _ = std::fs::remove_file(zip);
    r
}

async fn recv_files(mut s: quinn::RecvStream, conn: &quinn::Connection) -> anyhow::Result<()> {
    use tokio::io::AsyncWriteExt;
    let mut h = [0u8; 9];
    s.read_exact(&mut h).await?;
    let why = h[0];
    let size = u64::from_le_bytes(h[1..].try_into()?);
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_nanos();
    let path = std::env::temp_dir().join(format!("remote-desk-in-{nanos}.zip"));
    let r = async {
        let mut f = tokio::fs::File::create(&path).await?;
        let (mut got, mut shown) = (0u64, u64::MAX);
        while let Some(chunk) = s.read_chunk(1 << 20, true).await? {
            f.write_all(&chunk.bytes).await?;
            got += chunk.bytes.len() as u64;
            if got * 100 / size.max(1) != shown {
                shown = got * 100 / size.max(1);
                progress("Получение файлов", got, size);
            }
        }
        f.flush().await?;
        let c = std::ffi::CString::new(path.to_string_lossy().as_bytes())?;
        tokio::task::spawn_blocking(move || unsafe { rd_files_received(c.as_ptr(), why as i32) }).await?;
        if why == FILES_COPIED {
            // On the clipboard now: the paste waiting on the other side can go ahead.
            let mut s = conn.open_uni().await?;
            s.write_all(&[6]).await?;
            s.finish()?;
        }
        Ok::<_, anyhow::Error>(())
    }
    .await;
    progress("", 1, 1);
    let _ = std::fs::remove_file(&path);
    r
}

/// A stream the other Mac opened: files are taken care of here; anything else comes back whole
/// (`u8 kind, data`) for the caller.
pub async fn take_stream(mut s: quinn::RecvStream, conn: &quinn::Connection) -> anyhow::Result<Option<Vec<u8>>> {
    let mut kind = [0u8; 1];
    s.read_exact(&mut kind).await?;
    if kind[0] == 5 {
        recv_files(s, conn).await?;
        return Ok(None);
    }
    let mut d = kind.to_vec();
    d.extend(s.read_to_end(CLIP_MAX + 1).await?);
    Ok(Some(d))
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
        if let Some((5, _)) = &copied {
            // Files copied in the Finder: only the news goes now, the files when pasted.
            let mut s = conn.open_uni().await?;
            s.write_all(&[7]).await?;
            s.finish()?;
        } else if let Some((kind, data)) = copied {
            let mut s = conn.open_uni().await?;
            s.write_all(&[kind]).await?;
            s.write_all(&data).await?;
            s.finish()?;
        }
    }
}

/// Puts what the other Mac copied on this one's clipboard (or its files in Downloads).
pub async fn clip_in(s: quinn::RecvStream, conn: &quinn::Connection) -> anyhow::Result<()> {
    if let Some(d) = take_stream(s, conn).await? {
        clip_set(&d).await;
    }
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
