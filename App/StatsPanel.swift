// SPDX-License-Identifier: AGPL-3.0-or-later

import Charts
import SwiftUI
import KVMKit

/// Popover content showing live WebRTC connection metrics.
/// Mirrors the diagnostic overlay the JetKVM web UI ships, plus a
/// few extras (composite end-to-end latency, connection type badge,
/// negotiated codec, traffic split by what it carried, freezes).
///
/// Each card pulls its current value from `session.latestStats` and
/// its sparkline from `session.statsHistory` — both update at ~1 Hz
/// from the WebRTCFacade stats poller.
struct StatsPanel: View {
    @Environment(Session.self) private var session

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hostSection
                badgesRow
                section("Network") {
                    TrafficCard(samples: history)
                    grid(columns: 3) {
                        MetricCard(
                            title: "Round-trip",
                            value: latest?.roundTripTimeMs.map { "\(Int($0.rounded())) ms" } ?? "—",
                            samples: history,
                            sample: { $0.roundTripTimeMs }
                        )
                        MetricCard(
                            title: "Jitter",
                            value: latest?.jitterMs.map { String(format: "%.1f ms", $0) } ?? "—",
                            samples: history,
                            sample: { $0.jitterMs }
                        )
                        MetricCard(
                            title: "Packet loss",
                            value: latest?.packetLossPercent.map { String(format: "%.2f%%", $0) } ?? "—",
                            samples: history,
                            sample: { $0.packetLossPercent }
                        )
                    }
                }
                section("Video") {
                    grid {
                        MetricCard(
                            title: "FPS",
                            value: latest.map { "\(Int($0.framesPerSecond.rounded()))" } ?? "—",
                            samples: history,
                            sample: { $0.framesPerSecond }
                        )
                        MetricCard(
                            title: "Decode time",
                            value: latest?.decodeTimePerFrameMs.map { String(format: "%.1f ms", $0) } ?? "—",
                            samples: history,
                            sample: { $0.decodeTimePerFrameMs }
                        )
                    }
                }
                section("Latency") {
                    grid {
                        MetricCard(
                            title: "Input latency",
                            value: latest?.endToEndLatencyMs.map { "\(Int($0.rounded())) ms" } ?? "—",
                            samples: history,
                            sample: { $0.endToEndLatencyMs },
                            highlight: true
                        )
                        MetricCard(
                            title: "Playback delay",
                            value: latest?.playbackDelayMs.map { String(format: "%.1f ms", $0) } ?? "—",
                            samples: history,
                            sample: { $0.playbackDelayMs }
                        )
                    }
                }
                sessionFooter
            }
            .padding(20)
        }
        .frame(width: 460, height: 640)
    }

    // MARK: - Host

    /// What the KVM knows about the host, each row only when it does.
    @ViewBuilder
    private var hostSection: some View {
        let rows = hostRows
        if !rows.isEmpty {
            section("Host") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, id: \.label) { HostRow(row: $0) }
                }
                .statCardChrome()
            }
        }
    }

    private var hostRows: [HostRow.Model] {
        var rows: [HostRow.Model] = []
        if let video = session.videoState {
            if let error = video.error, !error.isEmpty {
                rows.append(.init(icon: "display", label: "Video in",
                                  value: error.replacingOccurrences(of: "_", with: " ").capitalized, tint: .red))
            } else {
                // Firmware `osservices.VideoSource`; absent without OS Services.
                let source: String? = switch video.source {
                case "physical": "HDMI"
                case "guest": "OS Services screen capture"
                case "switching_to_guest": "Switching to OS Services screen capture"
                case "switching_to_physical": "Switching to HDMI"
                default: nil
                }
                rows.append(.init(icon: "display", label: "Video in",
                                  value: "\(video.width)×\(video.height) · \(Int(video.fps.rounded())) Hz", note: source))
            }
        }
        if let raw = session.usbState {
            let usb = USBLink(raw)
            rows.append(.init(icon: "cable.connector", label: "USB", value: usb.label,
                              tint: usb.isUp ? .green : .orange, note: usb.meaning))
        }
        if let row = osServicesRow { rows.append(row) }
        if let firmware = session.firmwareVersion {
            rows.append(.init(icon: "cpu", label: "JetKVM", value: "Firmware \(firmware)"))
        }
        return rows
    }

    private var osServicesRow: HostRow.Model? {
        guard let video = session.videoState, let status = video.osServices else { return nil }
        let label = "OS Services", icon = "puzzlepiece.extension"
        if status.enabled == false {
            return .init(icon: icon, label: label, value: "Off", tint: .secondary,
                         note: "Turned off in the JetKVM's settings.")
        }
        if status.approvalPending == true {
            return .init(icon: icon, label: label, value: "Waiting for approval", tint: .orange,
                         note: "Allow this KVM on the host (\"Allow this KVM?\").")
        }
        guard status.connected == true else {
            return .init(icon: icon, label: label, value: "Not running on the host", tint: .secondary,
                         note: "Install it on the host for clipboard sync, file drops and a terminal.")
        }
        let os: String? = switch video.guestClipboard?.os {
        case "macos": "macOS"
        case "windows": "Windows"
        case "linux": "Linux"
        default: nil
        }
        let value = (["Connected", os, status.sender?.version].compactMap { $0 }).joined(separator: " · ")
        var features: [String] = []
        if let clipboard = video.guestClipboard, clipboard.read || clipboard.write { features.append("clipboard") }
        if video.guestFile?.receive == true { features.append("files") }
        if video.guestTerminal == true { features.append("terminal") }
        let list = features.joined(separator: ", ")
        return .init(icon: icon, label: label, value: value,
                     note: list.isEmpty ? nil : list.prefix(1).uppercased() + list.dropFirst())
    }

    // MARK: - Helpers

    private var latest: ConnectionStats? { session.latestStats }
    private var history: [ConnectionStats] { session.statsHistory }

    @ViewBuilder
    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }

    @ViewBuilder
    private func grid<Content: View>(columns: Int = 2, @ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns),
            spacing: 12
        ) {
            content()
        }
    }

    @ViewBuilder
    private var badgesRow: some View {
        HStack(spacing: 12) {
            Badge(
                label: "Connection",
                value: latest?.connectionType.map(connectionTypeLabel) ?? "—",
                tint: connectionTint
            )
            Badge(
                label: "Codec",
                value: latest?.codec.map(codecLabel) ?? "—",
                tint: .secondary
            )
            Badge(
                label: "Quality",
                value: session.streamQualityFactor
                    .map { String(format: "%.0f%%", $0 * 100) } ?? "—",
                tint: .secondary
            )
        }
    }

    @ViewBuilder
    private var sessionFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Session totals")
                .font(.headline)
            HStack(alignment: .top, spacing: 0) {
                if let latest {
                    TrafficTotals(traffic: latest.traffic)
                }
                Spacer(minLength: 24)
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    FooterStat(
                        label: "Packets received",
                        value: latest.map { $0.packetsReceived.formatted(.number) } ?? "—"
                    )
                    FooterStat(
                        label: "Packets lost",
                        value: latest.map { $0.packetsLost.formatted(.number) } ?? "—"
                    )
                    FooterStat(
                        label: "Freezes",
                        value: latest.map {
                            $0.freezeCount == 0
                                ? "0"
                                : "\($0.freezeCount) (\(String(format: "%.1fs", $0.totalFreezesDurationSec)))"
                        } ?? "—"
                    )
                }
                .padding(.leading, 16)
                .padding(.top, 2)
                // Matches the spacer before the divider, so the divider
                // sits midway through the free space.
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Formatting

    private func connectionTypeLabel(_ type: ConnectionType) -> String {
        switch type {
        case .host:  return "Direct (LAN)"
        case .srflx: return "NAT-traversed"
        case .prflx: return "Peer-reflexive"
        case .relay: return "Relay (TURN)"
        }
    }

    private var connectionTint: Color {
        switch latest?.connectionType {
        case .host?: return .green
        case .srflx?, .prflx?: return .blue
        case .relay?: return .orange
        case nil: return .secondary
        }
    }

    /// Strip the "video/" prefix from the W3C codec mimeType.
    private func codecLabel(_ mimeType: String) -> String {
        String(mimeType.split(separator: "/").last ?? "")
    }
}

// MARK: - Card components

private extension View {
    /// The tinted rounded rectangle a metric card and a badge share.
    func statCardChrome() -> some View {
        padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08))
            .cornerRadius(8)
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let samples: [ConnectionStats]
    let sample: (ConnectionStats) -> Double?
    var highlight: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(highlight ? .title3.monospacedDigit() : .body.monospacedDigit())
                .fontWeight(highlight ? .semibold : .regular)
            sparkline
                .frame(height: 32)
                .padding(.top, 2)
        }
        .statCardChrome()
    }

    @ViewBuilder
    private var sparkline: some View {
        let plotted = samples.compactMap { stat -> (Date, Double)? in
            guard let v = sample(stat) else { return nil }
            return (stat.timestamp, v)
        }
        if plotted.count >= 2 {
            Chart {
                ForEach(plotted, id: \.0) { point in
                    LineMark(
                        x: .value("t", point.0),
                        y: .value("v", point.1)
                    )
                    .interpolationMethod(.linear)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
        } else {
            // Not enough points for a line; show an empty box so
            // the layout doesn't reflow once the second sample arrives.
            Rectangle()
                .fill(Color.secondary.opacity(0.1))
                .cornerRadius(2)
        }
    }
}

private struct HostRow: View {
    struct Model {
        let icon: String
        let label: String
        let value: String
        var tint: Color = .primary
        var note: String? = nil
    }

    let row: Model

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: row.icon).frame(width: 18).foregroundStyle(.secondary)
            Text(row.label).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.value).foregroundStyle(row.tint)
                if let note = row.note {
                    Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
    }
}

private struct Badge: View {
    let label: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.medium))
                .foregroundStyle(tint)
        }
        .statCardChrome()
    }
}

private struct FooterStat: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit())
        }
    }
}
