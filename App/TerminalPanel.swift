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

/// The terminal's controls in the status bar: Terminal shows or hides the
/// panel (the shells keep running), a tab per shell, + for another, and
/// Close, which ends them all.
struct TerminalBar: View {
    @Environment(HostTerminals.self) private var terminals

    var body: some View {
        HStack(spacing: 4) {
            toggle
            ForEach(terminals.tabs) { tab in
                TerminalTab(tab: tab, selected: terminals.isVisible && terminals.selected == tab.id,
                            select: { terminals.select(tab) },
                            close: { terminals.close(tab) })
            }
            if !terminals.tabs.isEmpty {
                Button {
                    Task { _ = try? await terminals.open(by: .you) }
                } label: {
                    Image(systemName: "plus").padding(.horizontal, 4).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!terminals.canOpen || terminals.tabs.filter { $0.ended == nil }.count >= HostTerminals.limit)
                .help("New shell on the host")
                Button("Close") { terminals.closeAll() }
                    .buttonStyle(.borderless)
                    .help("End every shell and close the terminal")
            }
        }
        .foregroundStyle(.secondary)
    }

    private var toggle: some View {
        Button { terminals.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "apple.terminal")
                Text("Terminal")
                Image(systemName: terminals.isVisible ? "chevron.down" : "chevron.up")
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(terminals.isVisible ? Color.white : Color.secondary)
        .background(terminals.isVisible ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
        .help(terminals.isVisible ? "Hide the terminal; its shells keep running (⌘T)"
              : terminals.tabs.isEmpty ? "Open a shell on the host (⌘T)" : "Show the terminal (⌘T)")
    }
}

private struct TerminalTab: View {
    let tab: HostTerminal
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if tab.opener == .script {
                Image(systemName: "sparkles").foregroundStyle(.purple)
                    .help("Opened by an MCP script")
            }
            // Shells set long titles ("user@host: ~/some/dir"): keep the end.
            Text(verbatim: tab.title.count > 24 ? "…" + tab.title.suffix(23) : tab.title)
                .lineLimit(1)
                .foregroundStyle(tab.ended == nil ? .primary : .secondary)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                .buttonStyle(.borderless)
                .help("End this shell")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .fixedSize()
        .background(selected ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help(tab.ended.map { "Ended: \($0)" } ?? "Show this shell")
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
