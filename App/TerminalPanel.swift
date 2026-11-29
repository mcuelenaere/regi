// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import KVMKit
import SwiftTerm
import SwiftUI

/// The host terminal panel under the video: a tab per shell, the shell's
/// screen, and a bar to drag for its height. Like the JetKVM web UI's
/// terminal panel, hiding it ends the shells.
struct TerminalPanel: View {
    @Environment(HostTerminals.self) private var terminals
    @AppStorage("RegiTerminalPanelHeight") private var height: Double = 280
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            handle
            tabBar
            Divider()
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

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(terminals.tabs) { tab in
                TerminalTab(tab: tab, selected: terminals.selected == tab.id,
                            select: { terminals.selected = tab.id },
                            close: { terminals.close(tab) })
            }
            Button {
                Task { _ = try? await terminals.open(by: .you) }
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(terminals.tabs.filter { $0.ended == nil }.count >= HostTerminals.limit)
            .help("New shell on the host")
            Spacer()
            Button("Hide") { terminals.hide() }
                .buttonStyle(.borderless)
                .help("Hide the terminal and end its shells")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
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
            Text(verbatim: tab.title)
                .lineLimit(1)
                .foregroundStyle(tab.ended == nil ? .primary : .secondary)
            Button(action: close) { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless)
                .help("End this shell")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: 200)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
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
