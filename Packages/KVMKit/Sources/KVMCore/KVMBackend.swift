// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import CoreVideo
import Foundation

/// One locally-decoded frame ready to present, from a backend that renders
/// its own video (VNC) rather than receiving a WebRTC track. Reference type
/// and `@unchecked Sendable` because `CVPixelBuffer` isn't `Sendable`, but the
/// producer hands off exclusive ownership across the decode-thread → main-actor
/// boundary and never mutates it afterward.
public final class LocalVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let width: Int
    public let height: Int
    public init(pixelBuffer: CVPixelBuffer, width: Int, height: Int) {
        self.pixelBuffer = pixelBuffer
        self.width = width
        self.height = height
    }
}

/// A backend-owned video renderer. Each backend builds the renderer that suits
/// its video technology — `WebRTCVideoRenderer` (JetKVM/PiKVM) or
/// `LocalVideoRenderer` (VNC) — and the App embeds `view` and observes size
/// changes. This keeps WebRTC out of `KVMCore` and the App: the host view never
/// has to know which pipeline is behind the pixels.
///
/// `@MainActor` because it vends and mutates an `NSView`.
@MainActor
public protocol KVMVideoRenderer: AnyObject {
    /// The view that displays the video. The host embeds it and owns layout.
    var view: NSView { get }
    /// Fired on the main actor when the source video size changes. The first
    /// non-zero size doubles as "first frame rendered"; the host also uses the
    /// size for aspect-fit coordinate mapping.
    var onVideoSizeChanged: ((CGSize) -> Void)? { get set }
    /// The most recently decoded frame at the source's full resolution, or
    /// nil before the first one. For readers that need the pixels themselves
    /// (screenshots, OCR); the pixel format is whatever the pipeline decodes
    /// to, so convert through CoreImage rather than reading planes directly.
    func latestFrame() -> CVPixelBuffer?
    /// Stop rendering and release the hookup to the video source.
    func detach()
}

/// Which family of KVM device a connection targets. Carried on
/// `DeviceEndpoint` and used by `Session` to pick the right backend.
/// JetKVM and PiKVM speak entirely different protocols (see the PiKVM
/// support plan) but share the same App-layer UI through the `Session`
/// façade.
public enum DeviceKind: String, Sendable, Codable, Hashable, CaseIterable {
    case jetKVM
    case piKVM
    /// A plain RFB server reachable over TCP (QEMU/libvirt `-vnc`, Proxmox
    /// VM consoles reached via their QEMU VNC port, etc.).
    case vnc
    /// A Remote Desktop host described by an imported .rdp file; so far the
    /// Azure Virtual Desktop kind, with Microsoft Entra sign-in.
    case rdp

    /// Human-facing label for the device family (used in the host list
    /// and the add-host form).
    public var displayName: String {
        switch self {
        case .jetKVM: return "JetKVM"
        case .piKVM: return "PiKVM"
        case .vnc: return "VNC"
        case .rdp: return "RDP"
        }
    }
}

/// Connection state surfaced to the UI. Shared across backends so the
/// App layer's `ConnectionStatusView` / `KVMWindowView` switches work
/// regardless of device kind. (Was `Session.State`; `Session.State`
/// remains a typealias to this.)
public enum KVMState: Equatable, Sendable {
    case idle
    case connecting(Phase)
    /// Password (and, for PiKVM, username) required. The UI collects the
    /// credential and re-runs `connect(...)`.
    case awaitingPassword
    /// The device signed us out after its idle timeout and we have no
    /// saved password to sign back in with. Same recovery as
    /// `.awaitingPassword`; the UI just says why.
    case sessionExpired
    /// First request to the device failed system trust evaluation and
    /// the user hasn't opted into trusting self-signed certs for this
    /// host. UI prompts; on accept the caller re-runs `connect(...)`
    /// with `endpoint.allowSelfSignedCertificate == true`.
    case awaitingTrustOverride(host: String, reason: String)
    case connected
    /// Connection dropped after we'd been `.connected`; backing off
    /// before the next retry. `attempt` counts up across the reconnect
    /// cycle (1 = first retry).
    case reconnecting(attempt: Int)
    case kicked
    case failed(String)

    public enum Phase: Sendable {
        case checkingStatus
        case authenticating
        case signaling
        case offering
        case awaitingAnswer
        case iceGathering
    }
}

/// A power-control action a backend can perform. Semantic, not wire-level:
/// each backend maps the cases it supports to its own protocol (JetKVM ATX RPC,
/// VNC XVP). The App renders a button per `KVMBackend.availablePowerActions`
/// and switches display copy on the case, so the panel needs no per-backend
/// branching.
public enum KVMPowerAction: String, Sendable, CaseIterable {
    /// Momentary power-button press — clean power-on / ACPI power-off.
    case powerButtonShort
    /// Held power-button press — force power-off.
    case powerButtonLong
    /// Hard reset (physical reset line / XVP reset).
    case reset
    /// ACPI shutdown request to the guest OS.
    case shutdown
    /// Reboot request (XVP; modelled for servers that honour it).
    case reboot
}

/// Which optional control-plane features a connected backend exposes.
/// The App layer gates optional UI (clipboard sync) on these so a PiKVM
/// session shows only what it can actually drive. JetKVM advertises
/// everything; PiKVM v1 advertises nothing (core video + input only). Power
/// control is gated separately on `availablePowerActions`, and the web
/// interface on `webInterfaceURL`.
public struct KVMCapabilities: Sendable, Equatable {
    public var clipboardSync: Bool
    public var pauseResume: Bool

    public init(
        clipboardSync: Bool = false,
        pauseResume: Bool = false
    ) {
        self.clipboardSync = clipboardSync
        self.pauseResume = pauseResume
    }

    /// No optional features — the baseline a bare video+input backend
    /// (PiKVM v1) advertises.
    public static let none = KVMCapabilities()

    /// Everything the JetKVM transport supports today.
    public static let jetKVM = KVMCapabilities(
        clipboardSync: true,
        pauseResume: true
    )
}

/// Remote pointer shape reported by a backend (e.g. RDP server pointer
/// updates). `nil` means the backend does not drive the local cursor.
public enum RemoteCursor: Equatable, Sendable {
    case hidden
    case systemDefault
    case rgba(width: Int, height: Int, bytesPerRow: Int, pixels: Data, hotSpotX: Int, hotSpotY: Int)
}

/// The behaviour `Session` delegates to per device kind. Implemented by
/// `JetKVMBackend` (WebRTC + HID-RPC + JSON-RPC) and `PiKVMBackend`
/// (Janus WebRTC video + `/api/ws` JSON input). The backend owns the
/// live transport and publishes observable state; `Session` is a thin
/// `@Observable` façade that forwards reads and input to whichever
/// backend is active.
///
/// `@MainActor` so SwiftUI can observe the backends' `@Observable`
/// state directly through the façade without a translation layer.
@MainActor
public protocol KVMBackend: AnyObject {
    // Observable connection state
    var state: KVMState { get }
    /// The renderer for the live video, or nil before video is available.
    /// The backend builds the renderer matching its video technology; the
    /// App embeds `videoRenderer.view`.
    var videoRenderer: (any KVMVideoRenderer)? { get }
    var hasReceivedFirstFrame: Bool { get }
    var capabilities: KVMCapabilities { get }
    var latestStats: ConnectionStats? { get }
    var statsHistory: [ConnectionStats] { get }

    // Power control. Empty when the backend can't drive power (PiKVM, VNC
    // without XVP) — the App hides the Power section then. `powerIndicator`
    // is the front-panel power-LED state, or nil when the backend can't
    // report it (VNC).
    var availablePowerActions: [KVMPowerAction] { get }
    var powerIndicator: Bool? { get }
    /// False when the power hardware (JetKVM ATX board) has gone quiet, so
    /// `powerIndicator` can't be trusted. True everywhere else.
    var powerBoardResponding: Bool { get }
    func sendPowerAction(_ action: KVMPowerAction) async throws

    /// Deep link into the device's own browser-based admin UI, or nil when the
    /// device family has none (VNC is a bare RFB port). Each backend points at
    /// the most useful entry page for its firmware — JetKVM's settings route,
    /// PiKVM's index — and the App opens it in the default browser. Nil until
    /// the backend knows where it's connected, so the button only appears on a
    /// live session.
    var webInterfaceURL: URL? { get }

    /// Remote pointer shape when the backend renders the cursor client-side
    /// (RDP) rather than baking it into the video stream. Nil elsewhere.
    var remoteCursor: RemoteCursor? { get }

    /// True when the backend dynamically resizes the remote desktop to fit the
    /// Regi window (e.g. RDP Display Control). When true, the App forwards view
    /// size changes instead of locking the macOS window to the initial aspect.
    var supportsDynamicDesktopResize: Bool { get }
    func setPreferredDesktopSize(width: Int, height: Int, backingScaleFactor: CGFloat)

    // Lifecycle
    func connect(endpoint: DeviceEndpoint, password: String?) async
    func disconnect() async
    func markFirstFrameReceived()

    // Input — the App layer's normalized contract (virtual keycodes,
    // 0..32767 absolute coords, signed-byte relative deltas). Each
    // backend translates to its own wire format.
    // `source` says which App path the event came by; see
    // `KeyEventSource` for why the distinction has to travel with the
    // event rather than be tracked as backend state.
    func sendKeypress(virtualKeyCode: UInt16, pressed: Bool, source: KeyEventSource)
    func handleFlagsChanged(virtualKeyCode: UInt16, rawFlags: UInt64, source: KeyEventSource)
    func releaseAllHeldModifiers()
    func sendPointerMotion(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons)
    func sendPointerButtonChange(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons)
    func sendMouseRelative(dx: Int8, dy: Int8, buttons: MouseButtons)
    func sendWheelReport(wheelY: Int8, wheelX: Int8)

    // Bandwidth gate. JetKVM pauses the encoder feed; PiKVM v1 no-ops.
    func pauseVideo()
    func resumeVideo()
}

public extension KVMBackend {
    /// Backends without power control (PiKVM) inherit these no-op defaults.
    var availablePowerActions: [KVMPowerAction] { [] }
    var powerIndicator: Bool? { nil }
    var powerBoardResponding: Bool { true }
    func sendPowerAction(_ action: KVMPowerAction) async throws {}

    /// Backends fronting a device with no web UI of its own (VNC) inherit this.
    var webInterfaceURL: URL? { nil }

    /// Backends whose video stream includes the host cursor (JetKVM, PiKVM, VNC) inherit this.
    var remoteCursor: RemoteCursor? { nil }

    /// Backends with a fixed remote framebuffer inherit these no-op defaults.
    var supportsDynamicDesktopResize: Bool { false }
    func setPreferredDesktopSize(width: Int, height: Int, backingScaleFactor: CGFloat) {}
}
