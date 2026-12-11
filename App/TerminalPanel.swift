// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import KVMKit
import SwiftTerm
import SwiftUI

/// The host terminal panel under the video: the selected shell's screen and
/// a bar to drag for its height. Its tabs live in the status bar
/// (`TerminalBar`); full screen hides that, so the panel carries them then.
struct TerminalPanel: View {
    let isFullscreen: Bool
    @Environment(HostTerminals.self) private var terminals
    @AppStorage("RegiTerminalPanelHeight") private var height: Double = 280
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            handle
            if isFullscreen {
                HStack { TerminalBar(); Spacer() }
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(.bar)
            }
            ZStack {
                Color(nsColor: .textBackgroundColor)
                if let id = terminals.selected, let tab = terminals.tab(id) {
                    TerminalHost(view: tab.view, focus: tab.opener == .you && !terminals.inputLocked).id(tab.id)
                } else if let error = terminals.openError {
                    Text(verbatim: error).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView().controlSize(.small)
                }
                if terminals.inputLocked {
                    // Clicks would focus the terminal; while a script types
                    // there, the banner above the video is where to stop it.
                    Color.clear.contentShape(Rectangle()).onTapGesture {}
                        .help("A script is using this terminal")
                }
            }
            .frame(height: height)
        }
    }

    private var handle: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 5)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStart ?? height
                    dragStart = start
                    height = min(max(start - value.translation.height, 120), 900)
                }
                .onEnded { _ in dragStart = nil })
    }
}

/// The terminal's controls in the status bar. Before the first shell, a
/// Terminal button opens one. Then the tabs are the control: clicking one
/// shows that shell, clicking the one already showing hides the panel (the
/// shells keep running), + opens another, and a tab's × ends its shell.
struct TerminalBar: View {
    @Environment(HostTerminals.self) private var terminals

    var body: some View {
        HStack(spacing: 4) {
            if terminals.tabs.isEmpty {
                Button { terminals.toggle() } label: {
                    HStack(spacing: 5) { Image(systemName: "apple.terminal"); Text("Terminal") }
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Open a shell on the host (⌘T)")
            } else {
                ForEach(terminals.tabs) { tab in
                    TerminalTab(tab: tab, selected: terminals.selected == tab.id, panelVisible: terminals.isVisible,
                                tap: { terminals.tap(tab) }, close: { terminals.close(tab) })
                }
                let limit = terminals.limit
                let atLimit = terminals.tabs.filter { $0.ended == nil }.count >= limit
                Button {
                    Task { _ = try? await terminals.open(by: .you) }
                } label: {
                    Image(systemName: "plus").padding(.horizontal, 4).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(atLimit || !terminals.canOpen)
                // The bar is grey already: disabled needs to look it.
                .opacity(atLimit || !terminals.canOpen ? 0.35 : 1)
                .help(atLimit
                    ? (limit == 1 ? "This host runs one shell at a time; close it first" : "The host runs at most \(limit) shells; close one first")
                    : (terminals.canOpen ? "New shell on the host" : "Waiting for host terminal channel…"))
            }
        }
        .foregroundStyle(.secondary)
    }
}

private struct TerminalTab: View {
    let tab: HostTerminal
    /// The panel shows (or, hidden, would show) this tab.
    let selected: Bool
    let panelVisible: Bool
    let tap: () -> Void
    let close: () -> Void

    private var showing: Bool { selected && panelVisible }

    var body: some View {
        HStack(spacing: 4) {
            if tab.opener == .script {
                Image(systemName: "sparkles").foregroundStyle(showing ? .white : .purple)
                    .help("Opened by an MCP script")
            }
            // Shells set long titles ("user@host: ~/some/dir"): keep the end.
            Text(verbatim: tab.title.count > 24 ? "…" + tab.title.suffix(23) : tab.title)
                .lineLimit(1)
                .opacity(tab.ended == nil ? 1 : 0.5)
            if selected {
                Image(systemName: panelVisible ? "chevron.down" : "chevron.up")
                    .font(.system(size: 8, weight: .bold))
            }
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 7, weight: .bold)) }
                .buttonStyle(.borderless)
                .foregroundStyle(showing ? Color.white.opacity(0.8) : Color.secondary)
                .help("End this shell")
        }
        .foregroundStyle(showing ? Color.white : Color.primary.opacity(0.8))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .fixedSize()
        .background(showing ? Color.accentColor : selected ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .help(tab.ended.map { "Ended: \($0)" } ?? (showing ? "Hide the terminal; its shells keep running (⌘T)" : "Show this shell"))
    }
}

/// Puts a tab's existing terminal view on screen; the view outlives it.
private struct TerminalHost: NSViewRepresentable {
    let view: TerminalView
    /// Take the keyboard: for a shell you opened, not one a script did.
    let focus: Bool

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = [.width, .height]
        view.removeFromSuperview()
        view.frame = container.bounds
        container.addSubview(view)
        if focus { DispatchQueue.main.async { view.window?.makeFirstResponder(view) } }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {}
}
