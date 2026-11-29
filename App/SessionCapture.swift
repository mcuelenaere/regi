// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import SwiftUI
import KVMKit
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "recording")

/// A session window's screenshots and recording. Files go to the Desktop,
/// named like the macOS screenshot tool names its own.
@MainActor @Observable
final class SessionCapture {
    /// When the open recording started, or nil when not recording.
    private(set) var recordingSince: Date?
    /// A short note over the video, e.g. where a screenshot went.
    private(set) var notice: String?

    @ObservationIgnored private var recorder: H264FileRecorder?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    private static var desktop: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    private static func fileName(_ kind: String, host: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let safeHost = host.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return "\(kind) \(safeHost) \(formatter.string(from: Date()))"
    }

    /// Whether the session's video arrives as H.264 we can record as is.
    static func canRecord(_ session: Session) -> Bool {
        session.videoRenderer?.encodedVideo?.sawFrame == true
    }

    func saveScreenshot(of session: Session, host: String) async {
        guard let image = await ScreenReader.frame(of: session),
              let png = ScreenReader.encode(image, png: true) else {
            show("No frame to save yet")
            return
        }
        let url = Self.desktop.appendingPathComponent(Self.fileName("Screenshot", host: host) + ".png")
        do {
            try png.write(to: url, options: .withoutOverwriting)
            show("Screenshot saved to the Desktop")
        } catch {
            log.error("Screenshot: \(error, privacy: .public)")
            show("Could not save the screenshot")
        }
    }

    func startRecording(_ session: Session, host: String) {
        guard recorder == nil, let tap = session.videoRenderer?.encodedVideo else { return }
        let recorder = H264FileRecorder(tap: tap, directory: Self.desktop,
                                        baseName: Self.fileName("Recording", host: host))
        recorder.start()
        self.recorder = recorder
        recordingSince = Date()
    }

    /// Close the file(s) and show them in the Finder.
    func stopRecording() {
        guard let recorder else { return }
        self.recorder = nil
        recordingSince = nil
        Task {
            let files = await recorder.stop()
            if files.isEmpty {
                show("Nothing recorded: no keyframe arrived")
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(files)
            }
        }
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { notice = nil }
        }
    }
}

/// Bottom-right over the video: a red "REC" with the elapsed time while
/// recording, and capture notices such as where a screenshot went.
struct CaptureIndicator: View {
    let capture: SessionCapture

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let notice = capture.notice {
                Text(notice)
                    .font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
            }
            if let since = capture.recordingSince {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    HStack(spacing: 6) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text("REC \(Duration.seconds(context.date.timeIntervalSince(since).rounded(.down)).formatted(.time(pattern: .minuteSecond)))")
                            .font(.callout.monospacedDigit().weight(.semibold))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .help("Recording to the Desktop. Stop with Option-Command-R.")
                }
            }
        }
        .allowsHitTesting(false)
        .animation(.default, value: capture.notice)
    }
}
