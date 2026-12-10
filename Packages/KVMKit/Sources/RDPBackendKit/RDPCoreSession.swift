// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore
import RegiRDPCore

/// One session of the Rust RDP core (`Rust/regi-rdp`, documented in `regi_rdp.h`).
///
/// The handlers run on the core's threads. They must not block on the thread
/// that calls `close()`, which waits for them to finish.
final class RDPCoreSession {
    enum State: Equatable, Sendable {
        case connecting
        case connected
        case disconnected(reason: String?)
    }

    /// A refresh-token grant the core needs answered: POST it to
    /// `<authority>/oauth2/v2.0/token` (see `acquire_token` in `regi_rdp.h`).
    struct TokenRequest: Equatable, Sendable {
        let authority: String
        let clientID: String
        let scope: String
        let claims: String?
        let reqCnf: String?
    }

    struct Handlers: Sendable {
        var state: @Sendable (State) -> Void
        /// B, G, R, A pixels of the whole desktop, valid only during the call.
        var frame: @Sendable (_ bgra: UnsafeRawBufferPointer, _ width: Int, _ height: Int) -> Void
        /// Text copied on the host.
        var clipboardText: @Sendable (String) -> Void
        /// The access token, or nil when there is none.
        var token: @Sendable (TokenRequest) -> String?
    }

    private var handle: OpaquePointer?
    private let context: Unmanaged<HandlerBox>

    /// Nil when the core refuses the .rdp file; `handlers.state` has then
    /// already been called with the reason, on this thread.
    init?(rdpFile: String, username: String, password: String, width: UInt16, height: UInt16, handlers: Handlers) {
        let context = Unmanaged.passRetained(HandlerBox(handlers))
        let callbacks = RegiRdpCallbacks(
            ctx: context.toOpaque(),
            on_state: { ctx, state, message in
                let reason = message.map { String(cString: $0) }
                let state: State = switch Int(state) {
                case REGI_RDP_CONNECTING: .connecting
                case REGI_RDP_CONNECTED: .connected
                default: .disconnected(reason: reason)
                }
                HandlerBox.from(ctx).handlers.state(state)
            },
            on_frame: { ctx, bgra, width, height in
                let pixels = UnsafeRawBufferPointer(start: bgra, count: Int(width) * Int(height) * 4)
                HandlerBox.from(ctx).handlers.frame(pixels, Int(width), Int(height))
            },
            on_clipboard_text: { ctx, text in
                HandlerBox.from(ctx).handlers.clipboardText(String(cString: text!))
            },
            acquire_token: { ctx, authority, clientID, scope, claims, reqCnf in
                let text = { (p: UnsafePointer<CChar>?) in p.map { String(cString: $0) } }
                let request = TokenRequest(
                    authority: text(authority) ?? "",
                    clientID: text(clientID) ?? "",
                    scope: text(scope) ?? "",
                    claims: text(claims),
                    reqCnf: text(reqCnf)
                )
                // The core frees it with free().
                return HandlerBox.from(ctx).handlers.token(request).flatMap { strdup($0) }
            }
        )
        guard let handle = regi_rdp_connect(rdpFile, username, password, width, height, callbacks) else {
            context.release()
            return nil
        }
        self.handle = handle
        self.context = context
    }

    func key(_ scancode: XTScancode, down: Bool) {
        regi_rdp_key(handle, scancode.code, scancode.extended, down)
    }

    /// `x` and `y` are 0...32767 across the desktop.
    func pointer(x: Int32, y: Int32, buttons: MouseButtons) {
        regi_rdp_pointer(handle, UInt16(clamping: x), UInt16(clamping: y), buttons.intersection([.left, .right, .middle]).rawValue)
    }

    func wheel(vertical: Int8, horizontal: Int8) {
        regi_rdp_wheel(handle, vertical, horizontal)
    }

    func setClipboardText(_ text: String) {
        regi_rdp_clipboard_set_text(handle, text)
    }

    /// Disconnects and waits until no handler runs any more.
    func close() {
        guard let handle else { return }
        self.handle = nil
        regi_rdp_free(handle)
    }

    deinit {
        close()
        context.release()
    }
}

private final class HandlerBox {
    let handlers: RDPCoreSession.Handlers

    init(_ handlers: RDPCoreSession.Handlers) {
        self.handlers = handlers
    }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> HandlerBox {
        Unmanaged<HandlerBox>.fromOpaque(ctx!).takeUnretainedValue()
    }
}
