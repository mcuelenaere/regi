// SPDX-License-Identifier: AGPL-3.0-or-later
//! C interface over IronRDP for Regi's RDP backend; `include/regi_rdp.h` documents it.
//!
//! Microsoft Entra sign-in and the refresh token stay with the embedder: IronRDP asks for
//! access tokens through `acquire_token`, so it never opens a browser itself (its loopback and
//! device-code flows don't work with the AVD client ID).

use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr::{null, null_mut};
use std::sync::Arc;
use std::thread::JoinHandle;

use anyhow::Context as _;
use ironrdp_client::avd::{AvdGatewayChallenge, AvdHostPopTokenRequest, AvdTokenProvider, normalize_oauth_authority};
use ironrdp_client::config::{Config, ConfigBuilder, MissingField};
use ironrdp_client::output_channel::output_channel;
use ironrdp_client::rdp::{RdpClient, RdpInputSender, RdpOutputEvent};
use ironrdp_pdu::rdp::capability_sets::MajorPlatformType;

pub const REGI_RDP_CONNECTING: i32 = 0;
pub const REGI_RDP_CONNECTED: i32 = 1;
pub const REGI_RDP_DISCONNECTED: i32 = 2;

/// The claims IronRDP's own provider asks for with gateway tokens ("cp1": the client handles
/// claims challenges).
const CP1_CLAIMS: &str = r#"{"access_token":{"xms_cc":{"values":["cp1"]}}}"#;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct RegiRdpCallbacks {
    pub ctx: *mut c_void,
    pub on_state: extern "C" fn(ctx: *mut c_void, state: i32, message: *const c_char),
    pub on_frame: extern "C" fn(ctx: *mut c_void, bgra: *const u8, width: u32, height: u32),
    pub acquire_token: extern "C" fn(
        ctx: *mut c_void,
        authority: *const c_char,
        client_id: *const c_char,
        scope: *const c_char,
        claims: *const c_char,
        req_cnf: *const c_char,
    ) -> *mut c_char,
}

// SAFETY: the header makes the embedder promise `ctx` and the callbacks work from the session's
// threads until `regi_rdp_free` returns.
unsafe impl Send for RegiRdpCallbacks {}
unsafe impl Sync for RegiRdpCallbacks {}

impl RegiRdpCallbacks {
    fn state(&self, state: i32, message: Option<&str>) {
        let message = message.map(|m| CString::new(m.replace('\0', " ")).unwrap_or_default());
        (self.on_state)(self.ctx, state, message.as_ref().map_or(null(), |m| m.as_ptr()));
    }
}

pub struct RegiRdpSession {
    input: RdpInputSender,
    thread: Option<JoinHandle<()>>,
}

unsafe extern "C" {
    fn free(ptr: *mut c_void);
}

/// # Safety
/// The strings must be NUL-terminated; see `regi_rdp.h` for the callbacks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_connect(
    rdp_file: *const c_char,
    username: *const c_char,
    password: *const c_char,
    width: u16,
    height: u16,
    callbacks: RegiRdpCallbacks,
) -> *mut RegiRdpSession {
    // SAFETY: the caller passes NUL-terminated strings.
    let text = |p: *const c_char| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    let username = text(username);
    let tokens = Arc::new(CallbackTokens { callbacks, username: username.clone() });
    let config = match build_config(&text(rdp_file), username, text(password), width, height, tokens) {
        Ok(config) => config,
        Err(error) => {
            callbacks.state(REGI_RDP_DISCONNECTED, Some(&format!("{error:#}")));
            return null_mut();
        }
    };

    let (output_sender, mut output) = output_channel(64);
    let client = RdpClient::new(config, output_sender);
    let input = client.input_sender();
    let thread = std::thread::Builder::new().name("regi-rdp".into()).spawn(move || {
        let runtime = match tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
            Ok(runtime) => runtime,
            Err(error) => return callbacks.state(REGI_RDP_DISCONNECTED, Some(&error.to_string())),
        };
        runtime.block_on(async move {
            callbacks.state(REGI_RDP_CONNECTING, None);
            // run() isn't Send (IronRDP's AVD code), so it stays on this thread instead of tokio::spawn.
            let run = client.run();
            tokio::pin!(run);
            let mut running = true;
            let mut state = REGI_RDP_CONNECTING;
            loop {
                let event = if running {
                    tokio::select! {
                        biased;
                        event = output.recv() => event,
                        () = &mut run => {
                            running = false;
                            continue;
                        }
                    }
                } else {
                    // Drain what the finished session left without waiting on stray senders.
                    tokio::time::timeout(std::time::Duration::from_secs(1), output.recv()).await.ok().flatten()
                };
                let Some(event) = event else { break };
                let (next, message) = match event {
                    RdpOutputEvent::Image { mut buffer, width, height } => {
                        // IronRDP leaves alpha at 0, which Regi's layer would draw transparent.
                        buffer.iter_mut().for_each(|px| *px |= 0xFF00_0000);
                        (callbacks.on_frame)(callbacks.ctx, buffer.as_ptr().cast(), width.get().into(), height.get().into());
                        continue;
                    }
                    RdpOutputEvent::Connected | RdpOutputEvent::AutoReconnected => (REGI_RDP_CONNECTED, None),
                    RdpOutputEvent::AutoReconnecting { .. } => (REGI_RDP_CONNECTING, Some("reconnecting".to_owned())),
                    RdpOutputEvent::ConnectionFailure(error) => (REGI_RDP_DISCONNECTED, Some(error.to_string())),
                    RdpOutputEvent::Terminated(reason) => (REGI_RDP_DISCONNECTED, Some(format!("{reason:?}"))),
                    _ => continue,
                };
                if next != state || message.is_some() {
                    state = next;
                    callbacks.state(state, message.as_deref());
                }
            }
            if state != REGI_RDP_DISCONNECTED {
                callbacks.state(REGI_RDP_DISCONNECTED, None);
            }
        });
    });
    match thread {
        Ok(thread) => Box::into_raw(Box::new(RegiRdpSession { input, thread: Some(thread) })),
        Err(error) => {
            callbacks.state(REGI_RDP_DISCONNECTED, Some(&error.to_string()));
            null_mut()
        }
    }
}

/// # Safety
/// `session` comes from `regi_rdp_connect` and is freed once, outside its callbacks.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_free(session: *mut RegiRdpSession) {
    if session.is_null() {
        return;
    }
    // SAFETY: the pointer came from Box::into_raw in regi_rdp_connect.
    let mut session = unsafe { Box::from_raw(session) };
    session.input.request_close();
    if let Some(thread) = session.thread.take() {
        let _ = thread.join();
    }
}

fn build_config(
    rdp_file: &str,
    username: String,
    password: String,
    width: u16,
    height: u16,
    tokens: Arc<CallbackTokens>,
) -> anyhow::Result<Config> {
    let mut properties = ironrdp_propertyset::PropertySet::new();
    // Entries IronRDP doesn't know are skipped; the rest of the file still applies.
    let _ = ironrdp_rdpfile::load(&mut properties, rdp_file);
    // The size goes in up front: resizing after connecting timed out on AVD and forced a reconnect.
    properties.insert("desktopwidth", width);
    properties.insert("desktopheight", height);
    let mut builder = ConfigBuilder::from_property_set(&properties)?
        .with_username(username)
        .with_password(password)
        .with_avd_token_provider(tokens);
    for field in builder.missing() {
        builder = match field {
            MissingField::ClientBuild => builder.with_client_build(1),
            // What FreeRDP and IronRDP's viewer send.
            MissingField::ClientDir => builder.with_client_dir("C:\\Windows\\System32\\mstscax.dll"),
            MissingField::Platform => builder.with_platform(MajorPlatformType::MACINTOSH),
            MissingField::ClientName => builder.with_client_name("Regi"),
            other => anyhow::bail!("the .rdp file has no {other}"),
        };
    }
    builder.build()
}

struct CallbackTokens {
    callbacks: RegiRdpCallbacks,
    username: String,
}

impl CallbackTokens {
    fn acquire(
        &self,
        authority: &str,
        client_id: &str,
        scope: &str,
        claims: Option<&str>,
        req_cnf: Option<&str>,
    ) -> anyhow::Result<String> {
        // Only Microsoft's login hosts get the refresh token, whatever the gateway asks for.
        let authority = normalize_oauth_authority(authority)?;
        let c = |s: &str| CString::new(s).context("NUL in a token request");
        let (authority, client_id, scope_c) = (c(&authority)?, c(client_id)?, c(scope)?);
        let claims = claims.map(c).transpose()?;
        let req_cnf = req_cnf.map(c).transpose()?;
        let ptr = |s: &Option<CString>| s.as_ref().map_or(null(), |s| s.as_ptr());
        let token = (self.callbacks.acquire_token)(
            self.callbacks.ctx,
            authority.as_ptr(),
            client_id.as_ptr(),
            scope_c.as_ptr(),
            ptr(&claims),
            ptr(&req_cnf),
        );
        anyhow::ensure!(!token.is_null(), "no Microsoft Entra token for {scope}: sign in again");
        // SAFETY: the embedder returns a NUL-terminated string from malloc and gives it to us.
        let value = unsafe { CStr::from_ptr(token) }.to_string_lossy().into_owned();
        unsafe { free(token.cast()) };
        Ok(value)
    }
}

impl AvdTokenProvider for CallbackTokens {
    fn acquire_gateway_token(&self, challenge: &AvdGatewayChallenge) -> anyhow::Result<(String, String)> {
        let scope = format!("{} offline_access openid profile", scope_with_suffix(&challenge.resource, ".default"));
        let token = self.acquire(&challenge.authority, &challenge.client_id, &scope, Some(CP1_CLAIMS), None)?;
        // IronRDP makes this the session host's CredSSP user name, so keep the configured one.
        Ok((token, self.username.clone()))
    }

    fn acquire_host_pop_token(&self, request: &AvdHostPopTokenRequest) -> anyhow::Result<String> {
        let scope = format!("{} offline_access", scope_with_suffix(&request.resource_uri, "user_impersonation"));
        self.acquire(&request.authority, &request.client_id, &scope, None, Some(&request.req_cnf))
    }
}

/// `resource/suffix`, unless the resource already names a scope (as IronRDP's own provider does).
fn scope_with_suffix(resource: &str, suffix: &str) -> String {
    let trimmed = resource.trim().trim_end_matches('/');
    if trimmed.ends_with("/.default") || trimmed.ends_with("/user_impersonation") {
        trimmed.to_owned()
    } else {
        format!("{trimmed}/{suffix}")
    }
}
