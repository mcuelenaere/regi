// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import KVMKit
import SwiftTerm
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "terminal")

/// The host shells of one session window: a tab each in the status bar, the
/// selected one's screen in the terminal panel above it. You and MCP scripts
/// share them: each tab's `TerminalView` is the one emulator both see, the
/// panel drawing it and scripts reading its text.
///
/// No shell runs unseen: hiding the panel keeps the shells running, but
/// their tabs stay in the status bar; opening one shows the panel; a tab's ×
/// ends its shell, and closing the window ends them all.
@MainActor
@Observable
final class HostTerminals {
    /// The host's own limit, the browser's shells included; ours alone
    /// can't pass it either.
    static let limit = 4

    private(set) var tabs: [HostTerminal] = []
    var selected: HostTerminal.ID?
    /// The panel is up. Hidden, the shells keep running.
    private(set) var isVisible = false
    /// Why the last open failed, shown in the panel until the next one.
    private(set) var openError: String?
    /// While a script runs on the session, its terminals take no keys from
    /// you (as the video doesn't), only from the script.
    var inputLocked = false {
        didSet {
            guard inputLocked else { return }
            for tab in tabs where tab.view.window?.firstResponder === tab.view {
                tab.view.window?.makeFirstResponder(nil)
            }
        }
    }

    @ObservationIgnored private weak var session: Session?
    @ObservationIgnored private var nextID = 1

    init(session: Session) {
        self.session = session
    }

    var canOpen: Bool { session?.canOpenTerminal == true }
    var limit: Int { session?.terminalLimit ?? Self.limit }

    /// ⌘T: show or hide the panel; with no shell yet, open one of yours.
    func toggle() {
        if !tabs.isEmpty {
            isVisible.toggle()
        } else if isVisible {
            // Only an open error on show: dismiss it.
            isVisible = false
            openError = nil
        } else {
            Task { _ = try? await open(by: .you) }
        }
    }

    /// A tab clicked in the status bar: its screen in the panel, or, if the
    /// panel already shows it, the panel hidden.
    func tap(_ tab: HostTerminal) {
        if isVisible, selected == tab.id {
            isVisible = false
        } else {
            selected = tab.id
            isVisible = true
        }
    }

    /// Ends every shell and the panel with them (the window closing).
    func closeAll() {
        for tab in tabs { tab.close() }
        tabs = []
        selected = nil
        openError = nil
        isVisible = false
    }

    @discardableResult
    func open(by opener: HostTerminal.Opener) async throws -> HostTerminal {
        isVisible = true
        openError = nil
        do {
            guard let session else { throw GuestTerminalError.unavailable }
            let limit = session.terminalLimit
            guard tabs.filter({ $0.ended == nil }).count < limit else {
                let message = limit == 1
                    ? "this host runs one terminal at a time; close it first"
                    : "the host runs at most \(limit) terminals; close one first"
                throw HostTerminalError(message)
            }
            let guest = try await session.openTerminal()
            let tab = HostTerminal(id: nextID, guest: guest, opener: opener)
            nextID += 1
            tabs.append(tab)
            selected = tab.id
            log.info("terminal \(tab.id, privacy: .public) opened by \(String(describing: opener), privacy: .public)")
            return tab
        } catch {
            openError = "\(error)"
            throw error
        }
    }

    /// Ends the tab's shell; the panel goes when its last tab does.
    func close(_ tab: HostTerminal) {
        tab.close()
        tabs.removeAll { $0 === tab }
        if selected == tab.id { selected = tabs.last?.id }
        if tabs.isEmpty { closeAll() }
    }

    func tab(_ id: Int) -> HostTerminal? { tabs.first { $0.id == id } }
}

struct HostTerminalError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// One shell on the host: its OS Services channel and the terminal view
/// that emulates it.
@MainActor
@Observable
final class HostTerminal: Identifiable {
    enum Opener: String { case you, script }

    let id: Int
    let opener: Opener
    /// What the shell set as its title (OSC 0/2), else "Shell N".
    private(set) var title: String
    /// Why the shell ended; nil while it runs.
    private(set) var ended: String?
    @ObservationIgnored let view: TerminalView

    @ObservationIgnored private let guest: GuestTerminal
    @ObservationIgnored private var delegate: Delegate?

    fileprivate init(id: Int, guest: GuestTerminal, opener: Opener) {
        self.id = id
        self.guest = guest
        self.opener = opener
        title = "Shell \(id)"
        var options = TerminalOptions.default
        options.scrollback = 10_000
        view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 300), options: options)
        view.optionAsMetaKey = true
        let delegate = Delegate(owner: self)
        self.delegate = delegate
        view.terminalDelegate = delegate
        let size = view.terminalDimensions
        guest.resize(rows: size.rows, cols: size.cols)
        Task { [weak self, guest] in
            for await data in guest.output {
                self?.view.feed(byteArray: ArraySlice(data))
            }
            let reason = await guest.endReason() ?? "The terminal closed"
            guard let self else { return }
            ended = reason
            view.feed(text: "\r\n[\(reason)]\r\n")
            log.info("terminal \(self.id, privacy: .public) ended: \(reason, privacy: .public)")
        }
    }

    fileprivate func close() { guest.close() }

    // MARK: - For scripts

    /// Typed as on a keyboard: a newline is Enter.
    func type(_ text: String) {
        guest.send(Data(text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r").utf8))
    }

    func press(_ chord: String) throws {
        let applicationCursor = view.terminalInputStateSnapshot()?.applicationCursor ?? false
        guest.send(Data(try TerminalKeys.bytes(for: chord, applicationCursor: applicationCursor)))
    }

    var screen: [String] { TerminalText.screen(snapshot) }
    var mark: Int { TerminalText.mark(snapshot) }
    func output(since: Int) -> [String] { TerminalText.output(snapshot, since: since) }

    private var snapshot: TerminalText.Snapshot { { [view] in view.terminalContentSnapshot(region: $0, buffer: $1) } }

    // MARK: - Terminal view

    fileprivate func send(_ data: ArraySlice<UInt8>) { guest.send(Data(data)) }
    fileprivate func resized(cols: Int, rows: Int) { guest.resize(rows: rows, cols: cols) }
    fileprivate func setTitle(_ title: String) { if !title.isEmpty { self.title = title } }

    /// Holds no strong reference back, so a tab that goes away frees its view.
    private final class Delegate: TerminalViewDelegate {
        weak var owner: HostTerminal?
        init(owner: HostTerminal) { self.owner = owner }

        func send(source: TerminalView, data: ArraySlice<UInt8>) { owner?.send(data) }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { owner?.resized(cols: newCols, rows: newRows) }
        func setTerminalTitle(source: TerminalView, title: String) { owner?.setTitle(title) }
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link), ["http", "https"].contains(url.scheme) { NSWorkspace.shared.open(url) }
        }
        func bell(source: TerminalView) { NSSound.beep() }
        /// OSC 52: a program on the host asking to set this Mac's clipboard.
        /// Ignored: clipboard sync is opt-in, and selecting text and ⌘C
        /// still copies.
        func clipboardCopy(source: TerminalView, content: Data) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
