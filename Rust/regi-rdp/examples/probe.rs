// SPDX-License-Identifier: AGPL-3.0-or-later
//! Headless check of the C interface against a live host: connects with a .rdp file, prints
//! state changes and token requests, and saves the desktop as a BMP once it has settled.
//!
//! Usage: probe <file.rdp> <windows-username> <token-cache.json> <out.bmp>
//! Asks for the Windows password on the terminal. The refresh token comes from an IronRDP
//! token-cache file (as avd-feed writes it); rotated ones stay in memory.
//! Logs: IRONRDP_LOG=info,ironrdp_client=debug
use std::ffi::{CStr, CString, c_char, c_void};
use std::io::Write as _;
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicI32, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context as _, bail};
use regi_rdp::*;

struct Probe {
    refresh_token: Mutex<String>,
    state: AtomicI32,
    frame: Mutex<Option<(Vec<u8>, u32, u32)>>,
}

unsafe extern "C" {
    fn strdup(s: *const c_char) -> *mut c_char;
}

fn probe(ctx: *mut c_void) -> &'static Probe {
    // SAFETY: ctx is the leaked Probe from main.
    unsafe { &*ctx.cast::<Probe>() }
}

fn opt(p: *const c_char) -> Option<String> {
    // SAFETY: the core passes NUL-terminated strings or NULL.
    (!p.is_null()).then(|| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

extern "C" fn on_state(ctx: *mut c_void, state: i32, message: *const c_char) {
    let name = ["connecting", "connected", "disconnected"].get(state as usize).copied().unwrap_or("?");
    eprintln!("[state] {name} {}", opt(message).unwrap_or_default());
    probe(ctx).state.store(state, Ordering::SeqCst);
}

extern "C" fn on_frame(ctx: *mut c_void, bgra: *const u8, width: u32, height: u32) {
    // SAFETY: the core passes width * height * 4 bytes.
    let pixels = unsafe { std::slice::from_raw_parts(bgra, (width * height * 4) as usize) }.to_vec();
    let mut frame = probe(ctx).frame.lock().unwrap();
    if frame.is_none() {
        let opaque = pixels.as_chunks::<4>().0.iter().all(|px| px[3] == 0xFF);
        eprintln!("[frame] first frame {width}x{height}, alpha {}", if opaque { "ok" } else { "NOT 0xFF" });
    }
    *frame = Some((pixels, width, height));
}

extern "C" fn acquire_token(
    ctx: *mut c_void,
    authority: *const c_char,
    client_id: *const c_char,
    scope: *const c_char,
    claims: *const c_char,
    req_cnf: *const c_char,
) -> *mut c_char {
    let (authority, client_id, scope) = (opt(authority).unwrap(), opt(client_id).unwrap(), opt(scope).unwrap());
    let probe = probe(ctx);
    let mut refresh_token = probe.refresh_token.lock().unwrap();
    eprintln!("[token] {authority} scope={scope} pop={}", !req_cnf.is_null());
    match redeem(&refresh_token, &authority, &client_id, &scope, opt(claims), opt(req_cnf)) {
        Ok((access, rotated)) => {
            if let Some(rotated) = rotated.filter(|r| *r != *refresh_token) {
                eprintln!("[token] refresh token rotated");
                *refresh_token = rotated;
            }
            let access = CString::new(access).unwrap();
            // SAFETY: strdup allocates with malloc, which the core frees.
            unsafe { strdup(access.as_ptr()) }
        }
        Err(error) => {
            eprintln!("[token] failed: {error:#}");
            std::ptr::null_mut()
        }
    }
}

/// refresh_token grant with curl; the body goes through stdin, out of the process list.
fn redeem(
    refresh_token: &str,
    authority: &str,
    client_id: &str,
    scope: &str,
    claims: Option<String>,
    req_cnf: Option<String>,
) -> anyhow::Result<(String, Option<String>)> {
    let mut form = url::form_urlencoded::Serializer::new(String::new());
    form.append_pair("client_id", client_id)
        .append_pair("grant_type", "refresh_token")
        .append_pair("refresh_token", refresh_token)
        .append_pair("scope", scope);
    if let Some(claims) = &claims {
        form.append_pair("claims", claims);
    }
    if let Some(req_cnf) = &req_cnf {
        form.append_pair("req_cnf", req_cnf).append_pair("token_type", "pop");
    }
    let mut curl = Command::new("curl")
        .args(["-sS", "-X", "POST", "--data-binary", "@-"])
        .arg(format!("{authority}/oauth2/v2.0/token"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .context("run curl")?;
    curl.stdin.take().context("curl stdin")?.write_all(form.finish().as_bytes())?;
    let json: serde_json::Value = serde_json::from_slice(&curl.wait_with_output()?.stdout).context("not JSON")?;
    if let Some(error) = json["error"].as_str() {
        bail!("{error}: {}", json["error_description"].as_str().unwrap_or(""));
    }
    let access = json["access_token"].as_str().context("no access_token")?.to_owned();
    Ok((access, json["refresh_token"].as_str().map(str::to_owned)))
}

fn read_password() -> String {
    eprint!("Password: ");
    let stty = |arg| Command::new("stty").arg(arg).stdin(Stdio::inherit()).status();
    let _ = stty("-echo");
    let mut line = String::new();
    let _ = std::io::stdin().read_line(&mut line);
    let _ = stty("echo");
    eprintln!();
    line.trim_end_matches(['\r', '\n']).to_owned()
}

/// 32-bit top-down BMP: the pixels are already in its B, G, R, X order.
fn write_bmp(path: &str, bgra: &[u8], width: u32, height: u32) -> std::io::Result<()> {
    let mut file = Vec::with_capacity(54 + bgra.len());
    file.extend_from_slice(b"BM");
    file.extend_from_slice(&(54 + bgra.len() as u32).to_le_bytes());
    file.extend_from_slice(&[0; 4]);
    file.extend_from_slice(&54u32.to_le_bytes());
    file.extend_from_slice(&40u32.to_le_bytes());
    file.extend_from_slice(&(width as i32).to_le_bytes());
    file.extend_from_slice(&(-(height as i32)).to_le_bytes());
    file.extend_from_slice(&1u16.to_le_bytes());
    file.extend_from_slice(&32u16.to_le_bytes());
    file.extend_from_slice(&[0; 24]);
    file.extend_from_slice(bgra);
    std::fs::write(path, file)
}

fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_env("IRONRDP_LOG"))
        .with_writer(std::io::stderr)
        .init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [rdp_file, username, cache, out] = args.as_slice() else {
        bail!("usage: probe <file.rdp> <windows-username> <token-cache.json> <out.bmp>");
    };
    let rdp = std::fs::read_to_string(rdp_file).with_context(|| format!("read {rdp_file}"))?;
    let cache: serde_json::Value = serde_json::from_slice(&std::fs::read(cache).context("read token cache")?)?;
    let refresh_token = cache["entries"]
        .as_object()
        .and_then(|entries| entries.values().find_map(|e| e["refresh_token"].as_str()))
        .context("no refresh token in the cache file")?
        .to_owned();
    let password = read_password();

    let probe: &'static Probe = Box::leak(Box::new(Probe {
        refresh_token: Mutex::new(refresh_token),
        state: AtomicI32::new(REGI_RDP_CONNECTING),
        frame: Mutex::new(None),
    }));
    let callbacks = RegiRdpCallbacks {
        ctx: std::ptr::from_ref(probe).cast_mut().cast(),
        on_state,
        on_frame,
        acquire_token,
    };
    let c = |s: &str| CString::new(s).unwrap();
    let (rdp, username, password) = (c(&rdp), c(username), c(&password));
    // SAFETY: NUL-terminated strings; the callbacks match the header.
    let session = unsafe { regi_rdp_connect(rdp.as_ptr(), username.as_ptr(), password.as_ptr(), 1280, 800, callbacks) };
    anyhow::ensure!(!session.is_null(), "connect refused the .rdp file");

    let started = Instant::now();
    while probe.state.load(Ordering::SeqCst) != REGI_RDP_CONNECTED && started.elapsed() < Duration::from_secs(120) {
        if probe.state.load(Ordering::SeqCst) == REGI_RDP_DISCONNECTED {
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    if probe.state.load(Ordering::SeqCst) == REGI_RDP_CONNECTED {
        eprintln!("connected after {:.1}s; letting the desktop settle", started.elapsed().as_secs_f32());
        std::thread::sleep(Duration::from_secs(15));
    }
    if let Some((pixels, width, height)) = probe.frame.lock().unwrap().take() {
        write_bmp(out, &pixels, width, height)?;
        eprintln!("saved {out}");
    }
    let freeing = Instant::now();
    // SAFETY: from regi_rdp_connect, freed once, not from a callback.
    unsafe { regi_rdp_free(session) };
    eprintln!("freed in {:.1}s", freeing.elapsed().as_secs_f32());
    Ok(())
}
