//! Runs on the Mac being controlled. Usage: rd-server [--port N] [--max-width PX] [--fps N]
//! [--mbps N] [--new-key]

use anyhow::{bail, Context, Result};
use remote_desk::*;
use std::{
    net::SocketAddr,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering::Relaxed},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::sync::mpsc;

type FrameCb = extern "C" fn(*const u8, usize, i32, *const u8, usize, *const u8, usize);

extern "C" {
    fn rd_server_check() -> i32;
    fn rd_server_main_loop();
    fn rd_server_start(max_width: u32, max_pixels: u32, fps: u32, bitrate: u32, vw: u32, vh: u32, cb: FrameCb, w: *mut u32, h: *mut u32) -> i32;
    fn rd_server_stop();
    fn rd_server_keyframe();
    fn rd_server_changed() -> i32;
    fn rd_server_set_audio(cb: extern "C" fn(*const i16, usize));
    fn rd_server_cursor(png: *mut *mut u8, len: *mut usize, hx: *mut f32, hy: *mut f32, w: *mut f32, h: *mut f32) -> i32;
    fn rd_server_set_bitrate(bps: u32);
    fn rd_server_set_fps(fps: u32);
    fn rd_server_set_colors(level: i32);
    fn rd_server_inject(ev: *const u8);
}

static FRAMES: Mutex<Option<mpsc::Sender<Vec<u8>>>> = Mutex::new(None);
// After a dropped frame, the client can't decode until the next keyframe.
static NEED_KEY: AtomicBool = AtomicBool::new(true);
static AUDIO: Mutex<Option<mpsc::UnboundedSender<Vec<u8>>>> = Mutex::new(None);
static AUDIO_ON: AtomicBool = AtomicBool::new(true);
static AUDIO_SEQ: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
static AUDIO_PENDING: Mutex<Vec<i16>> = Mutex::new(Vec::new());

/// Cuts the sound into datagram-sized pieces; silent ones aren't sent.
extern "C" fn on_audio(pcm: *const i16, frames: usize) {
    if !AUDIO_ON.load(Relaxed) || pcm.is_null() {
        return;
    }
    let guard = AUDIO.lock().unwrap();
    let Some(tx) = guard.as_ref() else { return };
    let mut pending = AUDIO_PENDING.lock().unwrap();
    pending.extend_from_slice(unsafe { std::slice::from_raw_parts(pcm, frames * 2) });
    let piece = AUDIO_FRAMES * 2;
    while pending.len() >= piece {
        let samples: Vec<i16> = pending.drain(..piece).collect();
        let seq = AUDIO_SEQ.fetch_add(1, Relaxed);
        if samples.iter().all(|s| s.unsigned_abs() < 4) {
            continue;
        }
        let mut m = Vec::with_capacity(4 + piece * 2);
        m.extend_from_slice(&seq.to_le_bytes());
        for s in samples {
            m.extend_from_slice(&s.to_le_bytes());
        }
        let _ = tx.send(m);
    }
}
static DROPS: AtomicU64 = AtomicU64::new(0);

extern "C" fn on_frame(data: *const u8, len: usize, key: i32, sps: *const u8, sps_len: usize, pps: *const u8, pps_len: usize) {
    let key = key != 0;
    if NEED_KEY.load(Relaxed) && !key {
        return;
    }
    let guard = FRAMES.lock().unwrap();
    let Some(tx) = guard.as_ref() else { return };
    let msg = frame_message(slice(data, len), key, slice(sps, sps_len), slice(pps, pps_len));
    match tx.try_send(msg) {
        Ok(()) => {
            if key {
                NEED_KEY.store(false, Relaxed);
            }
        }
        Err(_) => {
            NEED_KEY.store(true, Relaxed);
            DROPS.fetch_add(1, Relaxed);
            unsafe { rd_server_keyframe() };
        }
    }
}

#[derive(Clone)]
struct Opts {
    port: u16,
    max_width: u32,
    fps: u32,
    max_bitrate: u32,
    new_key: bool,
}

fn parse_args() -> Result<Opts> {
    let mut o = Opts { port: DEFAULT_PORT, max_width: 2560, fps: 60, max_bitrate: 20_000_000, new_key: false };
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut num = |name: &str| -> Result<u32> {
            args.next().with_context(|| format!("{name}: нужно число"))?.parse().with_context(|| format!("{name}: нужно число"))
        };
        match a.as_str() {
            "--port" => o.port = num("--port")? as u16,
            "--max-width" => o.max_width = num("--max-width")?,
            "--fps" => o.fps = num("--fps")?.clamp(10, 120),
            "--mbps" => o.max_bitrate = num("--mbps")?.clamp(1, 200) * 1_000_000,
            "--new-key" => o.new_key = true,
            _ => bail!("Неизвестный параметр {a}. Есть: --port, --max-width, --fps, --mbps, --new-key"),
        }
    }
    Ok(o)
}

fn token_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join("Library/Application Support/remote-desk/key")
}

fn load_or_create_token(new: bool) -> Result<String> {
    let path = token_path();
    if !new {
        if let Ok(t) = std::fs::read_to_string(&path) {
            let t = t.trim().to_string();
            if !t.is_empty() {
                return Ok(t);
            }
        }
    }
    let mut bytes = [0u8; 12];
    use std::io::Read;
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    let t: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    std::fs::create_dir_all(path.parent().unwrap())?;
    std::fs::write(&path, &t)?;
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
    Ok(t)
}

fn main() -> Result<()> {
    let opts = parse_args()?;
    let token = load_or_create_token(opts.new_key)?;
    let perms = unsafe { rd_server_check() };
    if perms & 1 == 0 {
        eprintln!("Нужно разрешение «Запись экрана»: Системные настройки → Конфиденциальность и безопасность.");
    }
    if perms & 2 == 0 {
        eprintln!("Нужно разрешение «Универсальный доступ» (для мыши и клавиш): там же.");
    }
    println!("Remote Desk: порт UDP {}, ключ {}", opts.port, pretty_key(&token));

    unsafe { rd_server_set_audio(on_audio) };
    let rt = tokio::runtime::Runtime::new()?;
    std::thread::spawn(move || {
        if let Err(e) = rt.block_on(run(opts, token)) {
            eprintln!("Ошибка: {e:#}");
            std::process::exit(1);
        }
    });
    // ScreenCaptureKit and the event system want a main run loop.
    unsafe { rd_server_main_loop() };
    Ok(())
}

async fn run(opts: Opts, token: String) -> Result<()> {
    // The certificate's key comes from the connection key, so clients can tell it's us.
    let keys = keys(&token);
    let pair = rcgen::KeyPair::try_from(keys.pkcs8.as_slice())?;
    let cert = rcgen::CertificateParams::new(vec![SERVER_NAME.into()])?.self_signed(&pair)?;
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(keys.pkcs8.clone());
    let mut cfg = quinn::ServerConfig::with_single_cert(vec![cert.der().clone()], key.into())?;
    cfg.transport_config(Arc::new(transport()));
    let endpoint = quinn::Endpoint::server(cfg, SocketAddr::from(([0u16; 8], opts.port)))
        .context("не удалось открыть порт")?;

    while let Some(incoming) = endpoint.accept().await {
        let conn = match incoming.await {
            Ok(c) => c,
            Err(e) => {
                eprintln!("Не удалось подключиться: {e}");
                continue;
            }
        };
        let who = conn.remote_address();
        println!("Подключение: {who}");
        match serve(conn, &keys.auth, &opts).await {
            Ok(()) => println!("Отключено: {who}"),
            Err(e) => println!("Отключено: {who} ({e:#})"),
        }
    }
    Ok(())
}

/// Stops the capture and lets go of every key and button, however the session ends.
struct Session;

impl Drop for Session {
    fn drop(&mut self) {
        *FRAMES.lock().unwrap() = None;
        *AUDIO.lock().unwrap() = None;
        let mut ev = [0u8; EVENT_SIZE];
        ev[0] = EV_RELEASE_ALL;
        unsafe {
            rd_server_inject(ev.as_ptr());
            rd_server_stop();
        }
    }
}

/// The client build.sh made last, if it's newer than `build` (0: a client run outside its app).
fn newer_client(build: u32) -> Option<Vec<u8>> {
    let dist = std::env::current_exe().ok()?.parent()?.join("dist");
    let latest: u32 = std::fs::read_to_string(dist.join("version")).ok()?.trim().parse().ok()?;
    if build == 0 || latest <= build {
        return None;
    }
    std::fs::read(dist.join("RemoteDesk.zip")).ok()
}

async fn serve(conn: quinn::Connection, auth: &[u8; 32], o: &Opts) -> Result<()> {
    let (mut send, mut recv) = conn.accept_bi().await?;
    let mut given = [0u8; 32];
    recv.read_exact(&mut given).await?;
    if given.iter().zip(auth).fold(0, |d, (a, b)| d | (a ^ b)) != 0 {
        send.write_all(&[0]).await?;
        let _ = send.finish();
        tokio::time::sleep(Duration::from_secs(1)).await;
        bail!("неверный ключ");
    }

    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(3);
    *FRAMES.lock().unwrap() = Some(tx);
    NEED_KEY.store(true, Relaxed);
    let _session = Session;

    let mut bitrate = o.max_bitrate / 2;
    // The client says how wide a picture is worth sending (wider only costs it decoding), and its
    // screen's size in points, for the display made when this Mac has no monitor.
    let mut sizes = [0u8; 20];
    recv.read_exact(&mut sizes).await?;
    let num = |i: usize| u32::from_le_bytes(sizes[i..i + 4].try_into().unwrap());
    let (want, vw, vh, max_pixels, build) = (num(0), num(4), num(8), num(12), num(16));
    let max_width = if want >= 640 { o.max_width.min(want) } else { o.max_width };
    let fps = o.fps;
    let (w, h, rc) = tokio::task::spawn_blocking(move || {
        let (mut w, mut h) = (0u32, 0u32);
        let rc = unsafe { rd_server_start(max_width, max_pixels, fps, bitrate, vw, vh, on_frame, &mut w, &mut h) };
        (w, h, rc)
    })
    .await?;
    if rc != 0 {
        send.write_all(&[2]).await?;
        let _ = send.finish();
        tokio::time::sleep(Duration::from_millis(500)).await;
        bail!(if rc == -1 { "нет разрешения «Запись экрана»".to_string() } else { format!("захват экрана не запустился ({rc})") });
    }
    let mut hello = vec![1u8];
    hello.extend_from_slice(&w.to_le_bytes());
    hello.extend_from_slice(&h.to_le_bytes());
    send.write_all(&hello).await?;
    println!("Экран {w}×{h}, {fps} к/с");

    let mut video = conn.open_uni().await?;
    video.set_priority(10)?;
    let video_task = async {
        while let Some(m) = rx.recv().await {
            video.write_all(&m).await?;
        }
        Ok::<_, anyhow::Error>(())
    };

    let input_task = async {
        let mut ev = [0u8; EVENT_SIZE];
        loop {
            recv.read_exact(&mut ev).await?;
            match ev[0] {
                EV_KEYFRAME => unsafe { rd_server_keyframe() },
                EV_AUDIO => AUDIO_ON.store(ev[2] != 0, Relaxed),
                EV_FETCH_FILES => {
                    let conn = conn.clone();
                    tokio::spawn(async move {
                        if let Err(e) = send_copied_files(&conn).await {
                            eprintln!("Файлы: {e:#}");
                        }
                    });
                }
                _ => unsafe { rd_server_inject(ev.as_ptr()) },
            }
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    // A slow link costs smoothness and colors before sharpness. When frames are dropped, one step
    // down: fewer frames per second (each keeps its bits, so letters stay readable), then fewer
    // colors (flat areas cost next to nothing, edges stay); the bitrate only at the bottom.
    // While nothing is dropped, one step back up every 3 seconds.
    const STEPS: [(u32, i32); 8] = [(60, 0), (30, 0), (20, 0), (15, 0), (15, 1), (10, 1), (10, 2), (5, 2)];
    let apply = |i: usize| unsafe {
        rd_server_set_fps(STEPS[i].0.min(fps));
        rd_server_set_colors(STEPS[i].1);
    };
    let rate_task = async {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        let mut clean = 0;
        let mut last = DROPS.load(Relaxed);
        let mut step = STEPS.iter().position(|&(f, _)| f <= fps).unwrap_or(0);
        apply(step);
        loop {
            tick.tick().await;
            if unsafe { rd_server_changed() } != 0 {
                return;
            }
            let d = DROPS.load(Relaxed);
            let (old_rate, old_step) = (bitrate, step);
            if d != last {
                clean = 0;
                if step + 1 < STEPS.len() {
                    step += 1;
                } else {
                    bitrate = (bitrate as f64 * 0.7) as u32;
                }
            } else {
                clean += 1;
                if clean >= 3 {
                    clean = 0;
                    if step > 0 {
                        step -= 1;
                    } else {
                        bitrate = (bitrate as f64 * 1.15) as u32;
                    }
                }
            }
            bitrate = bitrate.clamp(1_500_000, o.max_bitrate);
            if bitrate != old_rate {
                unsafe { rd_server_set_bitrate(bitrate) };
            }
            if step != old_step {
                apply(step);
            }
            last = d;
        }
    };

    let clip_task = async {
        loop {
            let s = conn.accept_uni().await?;
            let conn = conn.clone();
            tokio::spawn(async move {
                if let Err(e) = clip_in(s, &conn).await {
                    eprintln!("Буфер обмена: {e:#}");
                }
            });
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    // A client older than the one build.sh left next to us gets the new one.
    if let Some(zip) = newer_client(build) {
        let conn = conn.clone();
        tokio::spawn(async move {
            let send = async {
                let mut s = conn.open_uni().await?;
                s.write_all(&[4]).await?;
                s.write_all(&zip).await?;
                s.finish()?;
                Ok::<_, anyhow::Error>(())
            };
            match send.await {
                Ok(()) => println!("Клиент {build} обновлён"),
                Err(e) => eprintln!("Обновление клиента: {e:#}"),
            }
        });
    }

    let (audio_tx, mut audio_rx) = mpsc::unbounded_channel::<Vec<u8>>();
    AUDIO_PENDING.lock().unwrap().clear();
    AUDIO_ON.store(true, Relaxed);
    *AUDIO.lock().unwrap() = Some(audio_tx);
    let audio_task = async {
        while let Some(m) = audio_rx.recv().await {
            // A full send buffer means a slow link: drop the sound rather than delay it.
            let _ = conn.send_datagram(m.into());
        }
        Ok::<_, anyhow::Error>(())
    };

    // The pointer is drawn on the client; its shape comes from here.
    let cursor_task = async {
        let mut tick = tokio::time::interval(Duration::from_millis(50));
        loop {
            tick.tick().await;
            let shape = tokio::task::spawn_blocking(|| {
                let (mut p, mut n) = (std::ptr::null_mut(), 0usize);
                let mut v = [0f32; 4];
                let [hx, hy, w, h] = &mut v;
                if unsafe { rd_server_cursor(&mut p, &mut n, hx, hy, w, h) } == 0 {
                    return None;
                }
                let mut m = vec![3u8];
                for f in v {
                    m.extend_from_slice(&f.to_le_bytes());
                }
                m.extend_from_slice(slice(p, n));
                unsafe { rd_clip_free(p) };
                Some(m)
            })
            .await?;
            if let Some(m) = shape {
                let mut s = conn.open_uni().await?;
                s.write_all(&m).await?;
                s.finish()?;
            }
        }
        #[allow(unreachable_code)]
        Ok::<_, anyhow::Error>(())
    };

    tokio::select! {
        r = video_task => r,
        r = cursor_task => r,
        r = audio_task => r,
        r = input_task => r,
        r = clip_task => r,
        r = clip_out(&conn) => r,
        _ = rate_task => {
            // The display's mode changed: close, and the client comes back at the new size.
            conn.close(1u32.into(), b"display changed");
            bail!("разрешение экрана изменилось")
        }
        e = conn.closed() => Err(e.into()),
    }
}
