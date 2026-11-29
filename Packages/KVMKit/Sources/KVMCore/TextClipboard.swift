// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import Observation

/// The App-facing surface for a text-only clipboard: VNC cut text, or a
/// JetKVM's OS Services clipboard. The App-layer `TextClipboardSyncManager`
/// binds `onRemoteText` (to apply incoming text to `NSPasteboard`) and calls
/// `setLocalText` (when the local pasteboard changes); the backend owns the
/// protocol behind it.
///
/// `@Observable` so SwiftUI (the clipboard toggle in `ControlPanel`) tracks
/// `isAvailable`/`supportsUTF8`.
@MainActor
@Observable
public final class TextClipboard {
    /// True while the remote clipboard can be used — the sync manager gates
    /// on this.
    public var isAvailable = false
    /// False while only Latin-1 text can be exchanged (VNC without the
    /// Extended Clipboard).
    public var supportsUTF8 = false

    /// Set by the sync manager; the backend calls it (on the main actor) when
    /// remote clipboard text arrives.
    @ObservationIgnored public var onRemoteText: ((String) -> Void)?
    /// Set by the backend; invoked by `setLocalText` when the local pasteboard
    /// text changes (nil to clear).
    @ObservationIgnored public var onLocalText: ((String?) -> Void)?
    /// Set by a backend whose remote side never pushes (OS Services): invoked
    /// by `fetchRemoteText` to read the remote clipboard now. Nil when the
    /// remote pushes its changes on its own (VNC).
    @ObservationIgnored public var onFetchRemote: (() -> Void)?
    /// Set by the backend: the remote clipboard's text now, nil when unknown.
    /// For MCP scripts; unlike `fetchRemoteText` it bypasses the sync's
    /// change tracking, so it works whether or not sync is on.
    @ObservationIgnored public var onReadRemote: (() async throws -> String?)?
    /// Set by the backend: put text on the remote clipboard, throwing when it
    /// can't go. For MCP scripts; leaves this Mac's pasteboard alone.
    @ObservationIgnored public var onWriteRemote: ((String) async throws -> Void)?

    public init() {}

    public func readRemote() async throws -> String? {
        try await onReadRemote?()
    }

    public func writeRemote(_ text: String) async throws {
        try await onWriteRemote?(text)
    }

    /// Called by the App-layer sync manager when the local pasteboard text
    /// changes; forwards to the backend's clipboard state machine.
    public func setLocalText(_ text: String?) {
        onLocalText?(text)
    }

    /// Called by the sync manager when the operator is likely about to paste
    /// locally (Regi lost focus). A changed remote text arrives through
    /// `onRemoteText`.
    public func fetchRemoteText() {
        onFetchRemote?()
    }
}

/// Why `readRemote`/`writeRemote` couldn't.
public struct ClipboardError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
