// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import SwiftUI
import KVMKit

/// Popover content with power buttons, the clipboard-sync toggle, and a link
/// out to the device's own web UI. Fed by Session's cached control-plane
/// state — Session refreshes once when the rpc channel opens.
///
/// Deliberately narrow: everything that's a *device* setting rather than a
/// session operation (video tuning, network, EDID, firmware) stays in the
/// device's web interface, which the Device section opens.
struct ControlPanel: View {
    @Environment(Session.self) private var session
    /// The power action awaiting confirmation, if any. Drives the single
    /// confirmation dialog shared by all destructive power buttons.
    @State private var confirmAction: KVMPowerAction?
    @State private var pendingError: String?
    /// Persisted across launches; consumed by TextClipboardSyncManager
    /// in KVMSessionWindow to decide whether to actually shuttle
    /// pasteboard data. Off by default — every local clipboard
    /// write while it's on flows to the connected host.
    @AppStorage("RegiClipboardSyncEnabled") private var clipboardSyncEnabled: Bool = false

    private var caps: KVMCapabilities { session.capabilities }
    private var hasPowerControls: Bool { !session.availablePowerActions.isEmpty }
    /// The device's own web UI, when its family has one (nil for VNC).
    private var webInterfaceURL: URL? { session.webInterfaceURL }
    private var hasAnyControls: Bool {
        hasPowerControls || caps.clipboardSync || webInterfaceURL != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Sections are gated on device capabilities so a PiKVM
            // session (no control plane in v1) doesn't show JetKVM-only
            // controls. Each owns a trailing Divider except the last.
            if hasPowerControls {
                powerSection
                Divider()
            }
            if caps.clipboardSync {
                clipboardSection
                if webInterfaceURL != nil {
                    Divider()
                }
            }
            if let url = webInterfaceURL {
                deviceSection(url)
            }
            if !hasAnyControls {
                Text("No additional controls for this device.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let err = pendingError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    // MARK: - Power

    /// One backend-agnostic power section. The active backend advertises which
    /// `KVMPowerAction`s it can perform (JetKVM ATX, VNC XVP); we render a
    /// button per action and switch display copy on the case. No per-backend
    /// branching — the section only appears when the backend has power control.
    private var powerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Power").font(.headline)
                Spacer()
                if !session.powerBoardResponding {
                    Label("ATX board not responding", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let on = session.powerIndicator {
                    Label(on ? "On" : "Off", systemImage: on ? "circle.fill" : "circle")
                        .font(.caption)
                        .foregroundStyle(on ? .green : .secondary)
                }
            }
            HStack(spacing: 8) {
                ForEach(session.availablePowerActions, id: \.self) { action in
                    Button(Self.presentation(for: action).title) {
                        if Self.presentation(for: action).isDestructive {
                            confirmAction = action
                        } else {
                            perform(action)
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            confirmAction.map { Self.presentation(for: $0).confirmTitle } ?? "",
            isPresented: Binding(
                get: { confirmAction != nil },
                set: { if !$0 { confirmAction = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmAction
        ) { action in
            Button(Self.presentation(for: action).confirmButton, role: .destructive) {
                perform(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(Self.presentation(for: action).confirmMessage)
        }
    }

    private func perform(_ action: KVMPowerAction) {
        Task { await runAction { try await session.sendPowerAction(action) } }
    }

    /// Display copy for a power action. Semantics live in `KVMPowerAction`
    /// (KVMCore); the wording is a UI concern and stays here.
    private struct PowerPresentation {
        let title: LocalizedStringKey
        let isDestructive: Bool
        let confirmTitle: LocalizedStringKey
        let confirmButton: LocalizedStringKey
        let confirmMessage: LocalizedStringKey
    }

    private static func presentation(for action: KVMPowerAction) -> PowerPresentation {
        switch action {
        case .powerButtonShort:
            return .init(title: "Power", isDestructive: false, confirmTitle: "", confirmButton: "", confirmMessage: "")
        case .powerButtonLong:
            return .init(title: "Force Off…", isDestructive: true, confirmTitle: "Force-power off?", confirmButton: "Force Off", confirmMessage: "Holds the power button for 5 seconds.")
        case .reset:
            return .init(title: "Reset…", isDestructive: true, confirmTitle: "Reset the machine?", confirmButton: "Reset", confirmMessage: "Sends a hard reset. Unsaved state is lost.")
        case .shutdown:
            return .init(title: "Shut Down…", isDestructive: true, confirmTitle: "Shut down?", confirmButton: "Shut Down", confirmMessage: "Sends an ACPI shutdown request to the guest.")
        case .reboot:
            return .init(title: "Reboot…", isDestructive: true, confirmTitle: "Reboot?", confirmButton: "Reboot", confirmMessage: "Reboots the guest.")
        }
    }

    // MARK: - Clipboard sync

    @ViewBuilder
    private var clipboardSection: some View {
        // VNC, and a JetKVM with OS Services, expose a text-only
        // clipboard surface.
        if let textClipboard = session.textClipboard {
            textClipboardSection(textClipboard)
        } else {
            jetKVMClipboardSection
        }
    }

    /// A JetKVM whose host runs no OS Services sender has no clipboard.
    private var jetKVMClipboardSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Clipboard sync").font(.headline)
            Toggle("Sync text clipboard with guest", isOn: $clipboardSyncEnabled)
                .disabled(true)
            Text("Install OS Services on the host to enable clipboard sync.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func textClipboardSection(_ clipboard: TextClipboard) -> some View {
        // Only a JetKVM reports a guest clipboard; its text clipboard is
        // OS Services'.
        let osServices = session.videoState?.guestClipboard != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Clipboard sync").font(.headline)
                Spacer()
                Text(osServices ? "OS Services" : clipboard.supportsUTF8 ? "UTF-8 clipboard" : "Basic clipboard")
                    .font(.caption)
                    .foregroundStyle(clipboard.isAvailable ? .green : .secondary)
            }
            Toggle("Sync text clipboard with guest", isOn: $clipboardSyncEnabled)
                .disabled(!clipboard.isAvailable)
            if !clipboard.isAvailable {
                Text("Connect to sync the clipboard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if clipboardSyncEnabled && osServices {
                Text("Text-only sync through OS Services, both directions. The host's clipboard is read when you switch away from this window. Password-manager copies are skipped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if clipboardSyncEnabled {
                Text("Text-only sync, both directions. UTF-8 needs a guest clipboard agent (e.g. spice-vdagent with `-vga …,clipboard=vnc`); otherwise Latin-1 only. Password-manager copies marked transient are skipped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Device

    /// Hand off to the device's own web UI. Regi doesn't reimplement the
    /// device's settings; this is the one-click way to reach them, on the same
    /// scheme/host/port the session is already using.
    private func deviceSection(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Device").font(.headline)
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                Label("Open Web Interface…", systemImage: "arrow.up.forward.app")
            }
            Text("Opens \(url.host() ?? "the device") in your browser for video, network and firmware settings.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Helpers

    private func runAction(_ action: @escaping () async throws -> Void) async {
        do {
            try await action()
            pendingError = nil
        } catch {
            pendingError = "\(error)"
        }
    }
}

/// Compact single-line strip showing the host video + USB state at
/// the bottom of the KVM window. Each segment is only rendered when
/// we have data to show — empty segments collapse rather than
/// rendering a "Loading…" placeholder.
struct StatusStrip: View {
    @Binding var showStats: Bool
    @Environment(Session.self) private var session
    @Environment(HostTerminals.self) private var terminals

    var body: some View {
        HStack(spacing: 12) {
            statsButton
            usbSection
            Spacer()
            if terminals.canOpen || !terminals.tabs.isEmpty { TerminalBar() }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.thinMaterial)
    }

    /// The readout opens the full Stats popover (also ⌘I).
    private var statsButton: some View {
        Button { showStats.toggle() } label: {
            ZStack(alignment: .leading) {
                // Keep a constant line height even when videoSection is empty
                // (e.g. idle RDP/VNC at 0 fps); otherwise StatusStrip shrinks by
                // 1 pt and bounces dynamic-resize backends between two heights.
                Text("0")
                    .hidden()
                    .accessibilityHidden(true)
                HStack(spacing: 6) {
                    Image(systemName: "chart.line.uptrend.xyaxis")
                    videoSection
                    Image(systemName: showStats ? "chevron.down" : "chevron.up")
                        .font(.system(size: 8, weight: .bold))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .background(showStats ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityIdentifier(AXIdentifiers.sessionStatsButton)
        .popover(isPresented: $showStats, arrowEdge: .top) {
            StatsPanel().environment(session)
        }
        .help("Live network and video diagnostics (⌘I).")
    }

    @ViewBuilder
    private var videoSection: some View {
        if session.videoState != nil || session.latestStats != nil {
            HStack(spacing: 6) {
                // Resolution from getVideoState (host's HDMI capture).
                // Text(verbatim:) bypasses LocalizedStringKey, which
                // would otherwise insert locale thousand separators
                // into 1920 / 1080.
                if let video = session.videoState {
                    Text(verbatim: "\(video.width)×\(video.height)")
                        .monospacedDigit()
                        .accessibilityIdentifier(AXIdentifiers.sessionResolutionText)
                }
                // Decoded FPS from WebRTC stats. Different from
                // videoState.fps (host's HDMI rate) — the stats one
                // reflects actual delivery to our decoder, which is
                // the user-feel "is video smooth right now" number.
                if let stats = session.latestStats, stats.framesPerSecond > 0 {
                    Text(verbatim: "\(Int(stats.framesPerSecond.rounded())) fps")
                        .monospacedDigit()
                }
                // Live RTT from the active ICE candidate pair.
                if let rtt = session.latestStats?.roundTripTimeMs {
                    Text(verbatim: "\(Int(rtt.rounded()))ms")
                        .monospacedDigit()
                }
                // Error string ("no_signal", "no_lock", …) only when
                // the JetKVM is reporting one.
                if let err = session.videoState?.error, !err.isEmpty {
                    Text(err.replacingOccurrences(of: "_", with: " "))
                        .foregroundStyle(.red)
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    /// Only while the link to the host is down: that is when it explains
    /// input going nowhere. Clicking it opens Stats, which says more.
    @ViewBuilder
    private var usbSection: some View {
        if let raw = session.usbState, let warning = USBLink(raw).warning {
            Button { showStats = true } label: {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.orange)
            .help("The KVM's USB link to the host is down. Click for details.")
        }
    }
}

/// The KVM's USB link to the host: the JetKVM's USB device controller
/// state, which says whether the host has set up the keyboard and mouse.
struct USBLink {
    let raw: String
    init(_ raw: String) { self.raw = raw }

    /// `configured` is the USB spec's "set up and working".
    var isUp: Bool { raw == "configured" }

    var label: String {
        switch raw {
        case "configured": "Connected"
        case "addressed", "default", "powered", "attached", "connected": "Connecting"
        case "suspended": "Suspended"
        case "disconnected", "not attached": "Disconnected"
        default: raw
        }
    }

    /// What it means for you; nil while the link is up.
    var meaning: String? {
        switch raw {
        case "configured": nil
        case "suspended": "The host is asleep or has suspended USB: keys and clicks won't reach it until it wakes."
        case "disconnected", "not attached": "The host is off, or the USB cable is out: keys and clicks go nowhere."
        default: "The host is still setting up the KVM's keyboard and mouse."
        }
    }

    /// The status bar's warning; nil while the link is up.
    var warning: String? {
        switch raw {
        case "configured": nil
        case "suspended": "USB suspended: host asleep?"
        case "disconnected", "not attached": "USB disconnected: host off?"
        default: "USB connecting…"
        }
    }
}
