// SPDX-License-Identifier: AGPL-3.0-or-later
//! C interface over IronRDP for Regi's RDP backend; `include/regi_rdp.h` documents it.
//!
//! Microsoft Entra sign-in and the refresh token stay with the embedder: IronRDP asks for
//! access tokens through `acquire_token`, so it never opens a browser itself (its loopback and
//! device-code flows don't work with the AVD client ID).

use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr::{null, null_mut};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicU8, AtomicU32, Ordering::Relaxed};
use std::thread::JoinHandle;

use anyhow::Context as _;
use ironrdp_client::avd::{AvdGatewayChallenge, AvdHostPopTokenRequest, AvdTokenProvider, normalize_oauth_authority};
use ironrdp_client::config::{Config, ConfigBuilder, MissingField};
use ironrdp_client::output_channel::output_channel;
use ironrdp_client::rdp::{RdpClient, RdpInputEvent, RdpInputSender, RdpOutputEvent};
use ironrdp_cliprdr::backend::{ClipboardMessage, CliprdrBackend, CliprdrBackendFactory};
use ironrdp_cliprdr::pdu::{
    ClipboardFormat, ClipboardFormatId, ClipboardGeneralCapabilityFlags, FileContentsRequest, FileContentsResponse,
    FormatDataRequest, FormatDataResponse, LockDataId, OwnedFormatDataResponse,
};
use ironrdp_pdu::input::MousePdu;
use ironrdp_pdu::input::fast_path::{FastPathInputEvent, KeyboardFlags};
use ironrdp_pdu::input::mouse::PointerFlags;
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
    pub on_clipboard_text: extern "C" fn(ctx: *mut c_void, text: *const c_char),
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
    clipboard: TextClipboard,
    /// `width << 16 | height` of the latest frame, which pointer positions scale to.
    size: Arc<AtomicU32>,
    /// `x << 16 | y` in desktop pixels and the buttons held, as last sent.
    pointer: AtomicU32,
    buttons: AtomicU8,
    thread: Option<JoinHandle<()>>,
}

impl RegiRdpSession {
    fn send(&self, events: Vec<FastPathInputEvent>) {
        // ponytail: input is dropped while IronRDP's queue (128 events) is full; that only happens
        // when the session has stalled.
        let _ = self.input.try_send(RdpInputEvent::FastPath(events.into()));
    }

    fn mouse(&self, flags: PointerFlags, wheel: i16) -> FastPathInputEvent {
        let pointer = self.pointer.load(Relaxed);
        let (x_position, y_position) = ((pointer >> 16) as u16, pointer as u16);
        FastPathInputEvent::MouseEvent(MousePdu { flags, number_of_wheel_rotation_units: wheel, x_position, y_position })
    }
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
    let clipboard = TextClipboard { input: input.clone(), callbacks, local: Arc::default() };
    let client = client.with_cliprdr_backend_factory(Box::new(clipboard.clone()));
    let size = Arc::new(AtomicU32::new(0));
    let frame_size = Arc::clone(&size);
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
                        frame_size.store(u32::from(width.get()) << 16 | u32::from(height.get()), Relaxed);
                        (callbacks.on_frame)(callbacks.ctx, buffer.as_ptr().cast(), width.get().into(), height.get().into());
                        continue;
                    }
                    RdpOutputEvent::Connected | RdpOutputEvent::AutoReconnected => (REGI_RDP_CONNECTED, None),
                    RdpOutputEvent::AutoReconnecting { .. } => (REGI_RDP_CONNECTING, Some("reconnecting".to_owned())),
                    RdpOutputEvent::ConnectionFailure(error) => (REGI_RDP_DISCONNECTED, Some(error.to_string())),
                    RdpOutputEvent::Terminated(Ok(reason)) => (REGI_RDP_DISCONNECTED, Some(reason.to_string())),
                    RdpOutputEvent::Terminated(Err(error)) => (REGI_RDP_DISCONNECTED, Some(error.to_string())),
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
        Ok(thread) => Box::into_raw(Box::new(RegiRdpSession {
            input,
            clipboard,
            size,
            pointer: AtomicU32::new(0),
            buttons: AtomicU8::new(0),
            thread: Some(thread),
        })),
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

/// # Safety
/// `session` comes from `regi_rdp_connect` and isn't freed yet, or is NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_key(session: *const RegiRdpSession, scancode: u8, extended: bool, down: bool) {
    // SAFETY: see above.
    let Some(session) = (unsafe { session.as_ref() }) else { return };
    let mut flags = KeyboardFlags::empty();
    flags.set(KeyboardFlags::EXTENDED, extended);
    flags.set(KeyboardFlags::RELEASE, !down);
    session.send(vec![FastPathInputEvent::KeyboardEvent(flags, scancode)]);
}

/// # Safety
/// `session` comes from `regi_rdp_connect` and isn't freed yet, or is NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_pointer(session: *const RegiRdpSession, x: u16, y: u16, buttons: u8) {
    // SAFETY: see above.
    let Some(session) = (unsafe { session.as_ref() }) else { return };
    let size = session.size.load(Relaxed);
    let (width, height) = (size >> 16, size & 0xFFFF);
    if width == 0 || height == 0 {
        return;
    }
    let scale = |n: u16, pixels: u32| u32::from(n.min(32767)) * (pixels - 1) / 32767;
    session.pointer.store(scale(x, width) << 16 | scale(y, height), Relaxed);
    let mut events = vec![session.mouse(PointerFlags::MOVE, 0)];
    let changed = session.buttons.swap(buttons, Relaxed) ^ buttons;
    for (bit, flag) in [(1, PointerFlags::LEFT_BUTTON), (2, PointerFlags::RIGHT_BUTTON), (4, PointerFlags::MIDDLE_BUTTON_OR_WHEEL)] {
        if changed & bit != 0 {
            let down = if buttons & bit != 0 { PointerFlags::DOWN } else { PointerFlags::empty() };
            events.push(session.mouse(flag | down, 0));
        }
    }
    session.send(events);
}

/// # Safety
/// `session` comes from `regi_rdp_connect` and isn't freed yet, or is NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_wheel(session: *const RegiRdpSession, vertical: i8, horizontal: i8) {
    // SAFETY: see above.
    let Some(session) = (unsafe { session.as_ref() }) else { return };
    let mut events = Vec::new();
    for (notches, flag) in [(vertical, PointerFlags::VERTICAL_WHEEL), (horizontal, PointerFlags::HORIZONTAL_WHEEL)] {
        // One event of 120 units (WHEEL_DELTA) per notch, at most 8.
        for _ in 0..notches.unsigned_abs().min(8) {
            events.push(session.mouse(flag, if notches > 0 { 120 } else { -120 }));
        }
    }
    if !events.is_empty() {
        session.send(events);
    }
}

/// # Safety
/// `session` comes from `regi_rdp_connect` and isn't freed yet, or is NULL; `text` is NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn regi_rdp_clipboard_set_text(session: *const RegiRdpSession, text: *const c_char) {
    // SAFETY: see above.
    let Some(session) = (unsafe { session.as_ref() }) else { return };
    let text = unsafe { CStr::from_ptr(text) }.to_string_lossy().replace("\r\n", "\n").replace('\n', "\r\n");
    *session.clipboard.local.lock().unwrap_or_else(|e| e.into_inner()) = Some(text);
    session.clipboard.offer();
}

/// Text-only CLIPRDR. A copy on Windows is fetched at once and handed to `on_clipboard_text`;
/// text from `regi_rdp_clipboard_set_text` is offered to Windows, which asks for it on paste.
/// IronRDP builds one per connection; clones share the offered text, so a reconnect offers it again.
#[derive(Clone)]
struct TextClipboard {
    input: RdpInputSender,
    callbacks: RegiRdpCallbacks,
    /// With Windows line endings.
    local: Arc<Mutex<Option<String>>>,
}

impl core::fmt::Debug for TextClipboard {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("TextClipboard")
    }
}

ironrdp_pdu::impl_as_any!(TextClipboard);

impl TextClipboard {
    fn send(&self, message: ClipboardMessage) {
        // Fails only once the session is gone.
        let _ = self.input.send_clipboard(message);
    }

    fn local(&self) -> Option<String> {
        self.local.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn offer(&self) {
        let formats = self.local().map(|_| ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT));
        self.send(ClipboardMessage::SendInitiateCopy(formats.into_iter().collect()));
    }
}

impl CliprdrBackendFactory for TextClipboard {
    fn build_cliprdr_backend(&self) -> Box<dyn CliprdrBackend> {
        Box::new(self.clone())
    }
}

impl CliprdrBackend for TextClipboard {
    fn temporary_directory(&self) -> &str {
        ""
    }

    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        ClipboardGeneralCapabilityFlags::empty()
    }

    fn on_ready(&mut self) {}

    fn on_request_format_list(&mut self) {
        self.offer();
    }

    fn on_process_negotiated_capabilities(&mut self, _: ClipboardGeneralCapabilityFlags) {}

    fn on_remote_copy(&mut self, formats: &[ClipboardFormat]) {
        if formats.iter().any(|format| format.id == ClipboardFormatId::CF_UNICODETEXT) {
            self.send(ClipboardMessage::SendInitiatePaste(ClipboardFormatId::CF_UNICODETEXT));
        }
    }

    fn on_format_data_request(&mut self, request: FormatDataRequest) {
        let response = match self.local() {
            Some(text) if request.format == ClipboardFormatId::CF_UNICODETEXT => {
                OwnedFormatDataResponse::new_unicode_string(&text)
            }
            _ => OwnedFormatDataResponse::new_error(),
        };
        self.send(ClipboardMessage::SendFormatData(response));
    }

    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        // Only CF_UNICODETEXT is ever asked for.
        let Ok(text) = response.to_unicode_string() else { return };
        if !response.is_error() {
            let text = CString::new(text.replace("\r\n", "\n").replace('\0', "")).unwrap_or_default();
            (self.callbacks.on_clipboard_text)(self.callbacks.ctx, text.as_ptr());
        }
    }

    fn on_file_contents_request(&mut self, _: FileContentsRequest) {}

    fn on_file_contents_response(&mut self, _: FileContentsResponse<'_>) {}

    fn on_lock(&mut self, _: LockDataId) {}

    fn on_unlock(&mut self, _: LockDataId) {}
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

#[cfg(test)]
mod tests {
    use super::*;

    static PASTED: Mutex<Vec<String>> = Mutex::new(Vec::new());

    extern "C" fn on_state(_: *mut c_void, _: i32, _: *const c_char) {}
    extern "C" fn on_frame(_: *mut c_void, _: *const u8, _: u32, _: u32) {}
    extern "C" fn on_clipboard_text(_: *mut c_void, text: *const c_char) {
        // SAFETY: the core passes a NUL-terminated string.
        PASTED.lock().unwrap().push(unsafe { CStr::from_ptr(text) }.to_str().unwrap().to_owned());
    }
    extern "C" fn acquire_token(
        _: *mut c_void,
        _: *const c_char,
        _: *const c_char,
        _: *const c_char,
        _: *const c_char,
        _: *const c_char,
    ) -> *mut c_char {
        null_mut()
    }

    fn session(input: RdpInputSender, size: u32) -> RegiRdpSession {
        let callbacks = RegiRdpCallbacks { ctx: null_mut(), on_state, on_frame, on_clipboard_text, acquire_token };
        RegiRdpSession {
            clipboard: TextClipboard { input: input.clone(), callbacks, local: Arc::default() },
            input,
            size: Arc::new(AtomicU32::new(size)),
            pointer: AtomicU32::new(0),
            buttons: AtomicU8::new(0),
            thread: None,
        }
    }

    #[test]
    fn clipboard_text_crosses_with_each_side_s_line_endings() {
        let session = session(RdpInputSender::channel(8).0, 0);
        // SAFETY: a live session and a NUL-terminated string.
        unsafe { regi_rdp_clipboard_set_text(&session, c"a\nb\r\nc".as_ptr()) };
        assert_eq!(session.clipboard.local().as_deref(), Some("a\r\nb\r\nc"));

        let windows = OwnedFormatDataResponse::new_unicode_string("x\r\ny");
        session.clipboard.clone().on_format_data_response(windows);
        session.clipboard.clone().on_format_data_response(OwnedFormatDataResponse::new_error());
        assert_eq!(*PASTED.lock().unwrap(), ["x\ny"]);
    }

    #[test]
    fn pointer_scales_to_the_frame_and_presses_only_changed_buttons() {
        let (input, mut sent) = RdpInputSender::channel(8);
        let session = session(input, 1280 << 16 | 800);
        let mouse = |flags, wheel, x, y| {
            FastPathInputEvent::MouseEvent(MousePdu { flags, number_of_wheel_rotation_units: wheel, x_position: x, y_position: y })
        };
        let mut next = || match sent.try_recv() {
            Ok(RdpInputEvent::FastPath(events)) => events.to_vec(),
            other => panic!("{other:?}"),
        };

        // SAFETY: a live session.
        unsafe { regi_rdp_pointer(&session, 32767, 16384, 0b001) };
        assert_eq!(next(), [
            mouse(PointerFlags::MOVE, 0, 1279, 399),
            mouse(PointerFlags::LEFT_BUTTON | PointerFlags::DOWN, 0, 1279, 399),
        ]);
        // SAFETY: a live session.
        unsafe { regi_rdp_pointer(&session, 0, 0, 0b010) };
        assert_eq!(next(), [
            mouse(PointerFlags::MOVE, 0, 0, 0),
            mouse(PointerFlags::LEFT_BUTTON, 0, 0, 0),
            mouse(PointerFlags::RIGHT_BUTTON | PointerFlags::DOWN, 0, 0, 0),
        ]);
        // SAFETY: a live session.
        unsafe { regi_rdp_wheel(&session, -2, 0) };
        assert_eq!(next(), [mouse(PointerFlags::VERTICAL_WHEEL, -120, 0, 0); 2]);
    }
}
