//! Runs on the Mac you sit at. Usage: rd-client [host[:port] key]; without them it asks.

use anyhow::{bail, Context, Result};
use remote_desk::*;
use std::{
    ffi::{c_char, CStr, CString},
    net::SocketAddr,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::sync::mpsc;

type InputCb = extern "C" fn(*const u8);

extern "C" {
    fn rd_client_init(cb: InputCb);
    fn rd_client_ask(host: *mut c_char, host_cap: usize, token: *mut c_char, token_cap: usize) -> i32;
    fn rd_client_status(msg: *const c_char);
    fn rd_client_offline(msg: *const c_char);
    fn rd_client_online();
    fn rd_client_screen_width() -> u32;
    fn rd_client_build() -> u32;
    fn rd_client_progress(msg: *const c_char);
    fn rd_client_on_drop(cb: extern "C" fn(*const c_char));
    fn rd_client_on_paste(cb: extern "C" fn());
    fn rd_client_files_ready();
    fn rd_client_remote_files(copied: i32);
    fn rd_client_audio(d: *const u8, len: usize);
    fn rd_client_update(zip: *const u8, len: usize);
    fn rd_client_cursor(png: *const u8, len: usize, hx: f32, hy: f32, w: f32, h: f32);
    fn rd_client_max_pixels() -> u32;
    fn rd_client_screen_points(w: *mut u32, h: *mut u32);
    fn rd_client_wants_reconnect() -> i32;
    fn rd_client_set_size(w: u32, h: u32);
    fn rd_client_frame(data: *const u8, len: usize, key: i32, sps: *const u8, sps_len: usize, pps: *const u8, pps_len: usize);
    fn rd_client_run();
}

static INPUT: OnceLock<mpsc::UnboundedSender<[u8; EVENT_SIZE]>> = OnceLock::new();
static DROPPED: OnceLock<mpsc::UnboundedSender<String>> = OnceLock::new();
/// An empty path: the files copied on this Mac, asked for by a ⌘V in the window.
const PASTE: &str = "";

extern "C" fn on_paste() {
    if let Some(tx) = DROPPED.get() {
        let _ = tx.send(PASTE.into());
    }
}

extern "C" fn on_drop(zip: *const c_char) {
    let path = unsafe { CStr::from_ptr(zip) }.to_string_lossy().into_owned();
    if let Some(tx) = DROPPED.get() {
        let _ = tx.send(path);
    }
}

fn show_progress(s: &str) {
    let c = CString::new(s).unwrap_or_default();
    unsafe { rd_client_progress(c.as_ptr()) };
}

extern "C" fn on_input(ev: *const u8) {
    let mut e = [0u8; EVENT_SIZE];
    e.copy_from_slice(slice(ev, EVENT_SIZE));
    if let Some(tx) = INPUT.get() {
        let _ = tx.send(e);
    }
}

/// The message over the picture while there is no connection.
fn offline(s: &str) {
    let c = CString::new(s).unwrap_or_default();
    unsafe { rd_client_offline(c.as_ptr()) };
}

/// What went wrong, in words, from QUIC's and the OS's errors.
fn why(e: &anyhow::Error) -> String {
    let m = format!("{e:#}");
    if m.contains("no picture") {
        "он не смог показать экран: нет разрешения «Запись экрана» у rd-server или экрана нет".into()
    } else if m.contains("smaller picture") {
        "переключаюсь на разрешение, которое видеочип этого Mac декодирует сам".into()
    } else if m.contains("display changed") {
        "на нём сменилось разрешение экрана".into()
    } else if m.contains("timed out") || m.contains("не отвечает") {
        "сервер не отвечает: он выключен, Mac спит или пропал интернет".into()
    } else if m.contains("не найден") {
        "адрес не найден: проверьте Tailscale".into()
    } else if m.contains("unreachable") || m.contains("No route") || m.contains("Network is down") {
        "нет сети: проверьте интернет и Tailscale".into()
    } else if m.contains("closed") || m.contains("reset") {
        "сервер закрыл соединение".into()
    } else {
        m
    }
}

fn status(s: &str) {
    let c = CString::new(s).unwrap_or_default();
    unsafe { rd_client_status(c.as_ptr()) };
}

fn main() -> Result<()> {
    unsafe {
        rd_client_init(on_input);
        rd_client_on_drop(on_drop);
        rd_client_on_paste(on_paste);
    }
    on_progress(show_progress);
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (host, key) = if args.len() >= 2 {
        (args[0].clone(), args[1].clone())
    } else {
        let mut h = [0 as c_char; 256];
        let mut t = [0 as c_char; 256];
        if unsafe { rd_client_ask(h.as_mut_ptr(), h.len(), t.as_mut_ptr(), t.len()) } == 0 {
            return Ok(());
        }
        let s = |b: &[c_char]| unsafe { CStr::from_ptr(b.as_ptr()) }.to_string_lossy().into_owned();
        (s(&h), s(&t))
    };

    let (tx, rx) = mpsc::unbounded_channel();
    INPUT.set(tx).ok();
    let (tx, dropped) = mpsc::unbounded_channel();
    DROPPED.set(tx).ok();
    std::thread::spawn(move || {
        let rt = tokio::runtime::Runtime::new().expect("tokio");
        rt.block_on(keep_connected(host, keys(&key), rx, dropped));
    });
    unsafe { rd_client_run() };
    Ok(())
}

async fn keep_connected(host: String, keys: Keys, mut rx: mpsc::UnboundedReceiver<[u8; EVENT_SIZE]>, mut dropped: mpsc::UnboundedReceiver<String>) {
    let keys = Arc::new(keys);
    offline(&format!("Подключение к {host}…"));
    loop {
        status("Подключение…");
        let e = match session(&host, &keys, &mut rx, &mut dropped).await {
            Ok(()) => anyhow::anyhow!("closed"),
            Err(e) => e,
        };
        if format!("{e:#}").contains("неверный ключ") {
            status("Неверный ключ");
            offline("Неверный ключ.\nЗакройте Remote Desk, откройте снова и введите ключ, который показал сервер.");
            return;
        }
        if let Some(note) = [("smaller picture", "Переключаюсь на разрешение, которое видеочип декодирует сам…"),
                             ("sharpness changed", "Меняю чёткость…")]
            .iter()
            .find(|(k, _)| format!("{e:#}").contains(k))
            .map(|(_, v)| v)
        {
            offline(note);
            tokio::time::sleep(Duration::from_millis(300)).await;
            continue;
        }
        let reason = why(&e);
        status("Нет связи, переподключаюсь…");
        offline(&format!("Нет связи с {host}\n{reason}\n\nПереподключаюсь…"));
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

async fn resolve(host: &str) -> Result<SocketAddr> {
    let with_port = if host.parse::<std::net::Ipv6Addr>().is_ok() {
        format!("[{host}]:{DEFAULT_PORT}")
    } else if host.contains(':') {
        host.to_string()
    } else {
        format!("{host}:{DEFAULT_PORT}")
    };
    let mut addrs = tokio::net::lookup_host(&with_port).await.with_context(|| format!("не найден {host}"))?;
    addrs.next().with_context(|| format!("не найден {host}"))
}

async fn session(host: &str, keys: &Arc<Keys>, rx: &mut mpsc::UnboundedReceiver<[u8; EVENT_SIZE]>, dropped: &mut mpsc::UnboundedReceiver<String>) -> Result<()> {
    let addr = resolve(host).await?;
    let bind: SocketAddr = if addr.is_ipv4() { "0.0.0.0:0".parse()? } else { "[::]:0".parse()? };
    let mut endpoint = quinn::Endpoint::client(bind)?;
    endpoint.set_default_client_config(client_config(keys.clone())?);
    let conn = match tokio::time::timeout(Duration::from_secs(8), endpoint.connect(addr, SERVER_NAME)?).await {
        Err(_) => bail!("сервер не отвечает"),
        Ok(Err(e)) if e.to_string().contains("не тот сервер") => bail!("неверный ключ"),
        Ok(r) => r?,
    };

    let (mut send, mut recv) = conn.open_bi().await?;
    let mut hello = keys.auth.to_vec();
    let (mut pw, mut ph) = (0u32, 0u32);
    unsafe { rd_client_screen_points(&mut pw, &mut ph) };
    for n in [unsafe { rd_client_screen_width() }, pw, ph, unsafe { rd_client_max_pixels() }, unsafe { rd_client_build() }] {
        hello.extend_from_slice(&n.to_le_bytes());
    }
    send.write_all(&hello).await?;
    let mut ok = [0u8; 1];
    recv.read_exact(&mut ok).await.context("сервер закрыл соединение")?;
    match ok[0] {
        1 => {}
        0 => bail!("неверный ключ"),
        _ => bail!("no picture"),
    }
    let mut size = [0u8; 8];
    recv.read_exact(&mut size).await?;
    let w = u32::from_le_bytes(size[..4].try_into()?);
    let h = u32::from_le_bytes(size[4..].try_into()?);
    unsafe { rd_client_set_size(w, h) };
    let title = format!("{host}, {w}×{h}");
    status(&title);
    unsafe { rd_client_online() };

    while rx.try_recv().is_ok() {} // input from before this connection
    let input_task = async {
        while let Some(ev) = rx.recv().await {
            send.write_all(&ev).await?;
        }
        Ok::<_, anyhow::Error>(())
    };

    let mut video = conn.accept_uni().await?;
    let video_task = async {
        let mut buf = Vec::new();
        let (mut frames, mut bytes, mut since) = (0u32, 0usize, std::time::Instant::now());
        loop {
            let secs = since.elapsed().as_secs_f64();
            if secs >= 1.0 {
                let rtt = conn.rtt().as_millis();
                status(&format!("{title} · {:.0} к/с · {:.1} Мбит/с · {rtt} мс", frames as f64 / secs, bytes as f64 * 8.0 / secs / 1e6));
                (frames, bytes, since) = (0, 0, std::time::Instant::now());
            }
            let mut hdr = [0u8; 5];
            video.read_exact(&mut hdr).await?;
            let len = u32::from_le_bytes(hdr[1..].try_into()?) as usize;
            if len > 32 << 20 {
                bail!("слишком большой кадр");
            }
            buf.resize(len, 0);
            video.read_exact(&mut buf).await?;
            frames += 1;
            bytes += len + 5;
            if hdr[0] != 1 {
                continue;
            }
            if let Some(f) = parse_frame(&buf) {
                unsafe {
                    rd_client_frame(f.data.as_ptr(), f.data.len(), f.key as i32, f.sps.as_ptr(), f.sps.len(), f.pps.as_ptr(), f.pps.len())
                };
            }
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    // The first stream the server opens is the video; every later one is a copy from its
    // clipboard or the pointer's new shape.
    let clip_task = async {
        loop {
            let s = conn.accept_uni().await?;
            let conn = conn.clone();
            tokio::spawn(async move {
                let d = match take_stream(s, &conn).await {
                    Ok(Some(d)) => d,
                    Ok(None) => return,
                    Err(e) => {
                        eprintln!("{e:#}");
                        return;
                    }
                };
                if d.first() == Some(&6) {
                    unsafe { rd_client_files_ready() };
                } else if d.first() == Some(&7) {
                    unsafe { rd_client_remote_files(1) };
                } else if d.first() == Some(&4) && d.len() > 1 {
                    unsafe { rd_client_update(d[1..].as_ptr(), d.len() - 1) };
                } else if d.first() == Some(&3) && d.len() > 17 {
                    let f = |i: usize| f32::from_le_bytes(d[i..i + 4].try_into().unwrap());
                    unsafe { rd_client_cursor(d[17..].as_ptr(), d.len() - 17, f(1), f(5), f(9), f(13)) };
                } else {
                    unsafe { rd_client_remote_files(0) };
                    clip_set(&d).await;
                }
            });
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    // Plugging in, unplugging or the GPU refusing a size: start over at another size. On a timer,
    // since a still screen sends no frames to notice it by.
    let resize_task = async {
        let mut tick = tokio::time::interval(Duration::from_millis(250));
        loop {
            tick.tick().await;
            match unsafe { rd_client_wants_reconnect() } {
                0 => {}
                1 => bail!("smaller picture"),
                _ => bail!("sharpness changed"),
            }
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    let audio_task = async {
        loop {
            let d = conn.read_datagram().await?;
            unsafe { rd_client_audio(d.as_ptr(), d.len()) };
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    let drop_task = async {
        while let Some(zip) = dropped.recv().await {
            let conn = conn.clone();
            tokio::spawn(async move {
                let sent = if zip == PASTE { send_copied_files(&conn).await } else { send_files(&conn, &zip, FILES_DROPPED).await };
                if let Err(e) = sent {
                    eprintln!("Файлы: {e:#}");
                }
            });
        }
        Ok::<_, anyhow::Error>(())
    };

    tokio::select! {
        r = input_task => r,
        r = audio_task => r,
        r = drop_task => r,
        r = video_task => r,
        r = clip_task => r,
        r = resize_task => r,
        r = clip_out(&conn) => r,
    }
}

/// TLS that accepts only the server whose certificate carries the public key derived from the
/// connection key. The handshake signatures are checked as usual, so the server must also hold
/// the matching private key.
fn client_config(keys: Arc<Keys>) -> Result<quinn::ClientConfig> {
    use rustls::{
        client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
        pki_types::{CertificateDer, ServerName, UnixTime},
        DigitallySignedStruct, SignatureScheme,
    };

    #[derive(Debug)]
    struct Pinned {
        provider: Arc<rustls::crypto::CryptoProvider>,
        spki: Vec<u8>,
    }

    impl ServerCertVerifier for Pinned {
        fn verify_server_cert(&self, cert: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, rustls::Error> {
            if cert.as_ref().windows(self.spki.len()).any(|w| w == self.spki.as_slice()) {
                Ok(ServerCertVerified::assertion())
            } else {
                Err(rustls::Error::General("не тот сервер".into()))
            }
        }
        fn verify_tls12_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(m, c, d, &self.provider.signature_verification_algorithms)
        }
        fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(m, c, d, &self.provider.signature_verification_algorithms)
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            vec![SignatureScheme::ED25519]
        }
    }

    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let crypto = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(Pinned { provider, spki: keys.spki.clone() }))
        .with_no_client_auth();
    let mut cfg = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(crypto)?));
    cfg.transport_config(Arc::new(transport()));
    Ok(cfg)
}
