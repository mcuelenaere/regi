// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMKit
import MCP
import SwiftUI

/// The MCP tool surface. Sessions and screenshots have their own tools; the
/// work itself — reading text, typing, clicking, waiting — happens in
/// `run_script`, so a whole flow costs the LLM one call instead of one per
/// step. Every coordinate is a framebuffer pixel of the remote display.
@MainActor
enum MCPTools {
    static let instructions = """
        Regi shows remote computers through KVM-over-IP devices (JetKVM, PiKVM), VNC and RDP, one window per \
        session, and lets you operate them. Use list_hosts and open_session to connect, then do the work with \
        run_script: one JavaScript call reads the screen with on-device OCR, types, clicks and waits for text, \
        so a sequence of steps is one call. Use screenshot to see what OCR can't read. Coordinates are \
        framebuffer pixels of the remote display.
        """

    nonisolated static func install(on server: Server, connection: UUID) async {
        _ = await server.withMethodHandler(ListTools.self) { _ in
            await MainActor.run { ListTools.Result(tools: definitions) }
        }
        _ = await server.withMethodHandler(CallTool.self) { params in
            await call(params, connection: connection)
        }
    }

    // MARK: - Dispatch

    struct Outcome {
        var content: [Tool.Content]
        /// One line for the activity window.
        var summary: String
        /// Set when the call failed but still has content to return.
        var failure: String?
        /// Report the failure in the content only, not as an MCP error:
        /// clients keep just the text of an error result, and a failed
        /// script's screenshot is the part that explains it.
        var failureInContent = false
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func call(_ params: CallTool.Parameters, connection: UUID) async -> CallTool.Result {
        let started = Date()
        let args = Args(raw: params.arguments ?? [:])
        var outcome: Outcome
        do {
            outcome = try await run(params.name, args, connection: connection)
        } catch {
            outcome = Outcome(content: [textContent("\(error)")], summary: args.brief, failure: "\(error)")
        }
        let host = MCPHost.shared
        host.record(.init(time: started, client: host.clientName(connection),
                          session: args.string("session") ?? args.string("host") ?? "",
                          tool: params.name, details: outcome.summary,
                          result: outcome.failure ?? "ok",
                          isError: outcome.failure != nil, duration: Date().timeIntervalSince(started)))
        return CallTool.Result(content: outcome.content, isError: outcome.failure != nil && !outcome.failureInContent)
    }

    private static func run(_ name: String, _ a: Args, connection: UUID) async throws -> Outcome {
        switch name {
        case "list_hosts": return try await listHosts()
        case "open_session": return try await openSession(a)
        case "close_session": return try await closeSession(a)
        case "list_sessions": return listSessions()
        case "screenshot": return try await screenshot(a)
        case "run_script": return try await runScript(a, connection: connection)
        case "power": return try await power(a)
        case "send_files": return try await sendFiles(a)
        default: throw Failure("unknown tool \(name)")
        }
    }

    struct Args {
        let raw: [String: Value]

        func string(_ key: String) -> String? { raw[key]?.stringValue }
        func number(_ key: String) -> Double? { raw[key]?.doubleValue ?? raw[key]?.intValue.map(Double.init) }

        func required(_ key: String) throws -> String {
            guard let value = string(key), !value.isEmpty else { throw Failure("missing \(key)") }
            return value
        }

        func requiredNumber(_ key: String) throws -> Double {
            guard let value = number(key) else { throw Failure("missing \(key) (a number)") }
            return value
        }

        /// What a failed call was asked to do, for the activity window.
        var brief: String {
            [string("action"), string("script").map(MCPTools.oneLine), string("host")].compactMap { $0 }.first ?? ""
        }
    }

    // MARK: - Hosts and sessions

    private static func listHosts() async throws -> Outcome {
        let hosts: [Value] = hostEntries(in: MCPHost.shared.hostStore.hosts).map { entry in
            let host = entry.host
            return ["id": .string(entry.id), "name": .string(host.displayName), "kind": .string(host.kind.displayName),
                    "session_open": .bool(MCPHost.shared.session(for: KVMSessionWindowID(saved: host)) != nil)]
        }
        return Outcome(content: [json(.array(hosts))], summary: "\(hosts.count) hosts")
    }

    /// Stable, unique MCP id for each saved host: `host:port` for JetKVM/PiKVM/VNC,
    /// `user@host:port` for RDP when a username is set, plus `#2`, `#3`, … if two
    /// saved entries still share the same base (e.g. two AVD `.rdp` files with the
    /// same `full address` and user).
    private static func hostEntries(in hosts: [SavedHost]) -> [(id: String, host: SavedHost)] {
        var seen: [String: Int] = [:]
        return hosts.map { host in
            let base: String
            if host.kind == .rdp, !host.username.isEmpty {
                base = "\(host.username)@\(host.host):\(host.port)"
            } else {
                base = "\(host.host):\(host.port)"
            }
            let count = (seen[base] ?? 0) + 1
            seen[base] = count
            let id = count == 1 ? base : "\(base)#\(count)"
            return (id: id, host: host)
        }
    }

    /// SwiftUI's `openWindow`, which `HostsView` hands over when it appears.
    /// Regi can launch with no windows at all, so open the Hosts window if it
    /// never has been. Also used by the Dock menu.
    static func openWindowAction() async throws -> OpenWindowAction {
        if MCPHost.shared.openWindow == nil { openHostsViaMenu() }
        for _ in 0..<20 {
            if let openWindow = MCPHost.shared.openWindow { return openWindow }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failure("Regi's Hosts window didn't open; ask the user to open it (Window ▸ Hosts)")
    }

    private static func openSession(_ a: Args) async throws -> Outcome {
        let wanted = try a.required("host")
        let entries = hostEntries(in: MCPHost.shared.hostStore.hosts)
        let host: SavedHost
        if let exact = entries.first(where: { $0.id == wanted }) {
            host = exact.host
        } else {
            let nameMatches = entries.filter { $0.host.displayName.caseInsensitiveCompare(wanted) == .orderedSame }
            if nameMatches.count > 1 {
                let ids = nameMatches.map(\.id).joined(separator: ", ")
                throw Failure("ambiguous host \"\(wanted)\"; pass one of the ids from list_hosts: \(ids)")
            }
            guard let matched = nameMatches.first?.host else {
                throw Failure("no saved host \"\(wanted)\"; see list_hosts")
            }
            host = matched
        }

        let windowID = KVMSessionWindowID(saved: host)
        // An already-open window is just brought forward.
        let openWindow = try await openWindowAction()
        openWindow(value: windowID)
        var state = "opening"
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let open = MCPHost.shared.session(for: windowID) {
                state = describe(open.session)
                if settled(open.session) { break }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let open = MCPHost.shared.session(for: windowID) else {
            return Outcome(content: [json(["state": .string(state)])], summary: state)
        }
        await MCPHost.shared.watch(open)
        if open.session.state == .connected,
           open.session.videoRenderer?.latestFrame() == nil, (open.session.videoState?.error ?? "").isEmpty {
            state = "connected, no video frame yet"
        }
        var entry = sessionEntry(open)
        entry["state"] = .string(state)
        return Outcome(content: [json(.object(entry))], summary: state)
    }

    /// Connected with video (or a reported reason there is none), or stopped
    /// at something only the user can resolve.
    private static func settled(_ session: Session) -> Bool {
        switch session.state {
        case .connected:
            return session.videoRenderer?.latestFrame() != nil || !(session.videoState?.error ?? "").isEmpty
        case .awaitingPassword, .sessionExpired, .awaitingTrustOverride, .failed, .kicked:
            return true
        default:
            return false
        }
    }

    private static func closeSession(_ a: Args) async throws -> Outcome {
        let open = try lookup(a)
        open.close()
        for _ in 0..<12 where MCPHost.shared.sessions[open.id] != nil {
            try await Task.sleep(for: .milliseconds(250))
        }
        return Outcome(content: [textContent("closed \(open.id)")], summary: "closed")
    }

    private static func listSessions() -> Outcome {
        let sessions: [Value] = MCPHost.shared.sessions.values.sorted { $0.id < $1.id }.map { .object(sessionEntry($0)) }
        return Outcome(content: [json(.array(sessions))], summary: "\(sessions.count) sessions")
    }

    /// One session as list_sessions and open_session describe it.
    private static func sessionEntry(_ open: MCPHost.OpenSession) -> [String: Value] {
        let session = open.session
        var entry: [String: Value] = [
            "id": .string(open.id), "name": .string(open.windowID.displayName),
            "kind": .string(open.windowID.kind.displayName), "state": .string(describe(session)),
            "power_actions": .array(session.availablePowerActions.map { .string($0.rawValue) }),
            "script_running": .bool(MCPHost.shared.scripts[open.id] != nil),
            "clipboard": .bool(session.textClipboard?.isAvailable == true),
            "send_files": .bool(session.canDropFiles),
        ]
        if UserDefaults.standard.bool(forKey: MCPHost.terminalsEnabledKey), session.canOpenTerminal || !open.terminals.tabs.isEmpty {
            entry["terminals"] = .array(open.terminals.tabs.map { tab in
                var item: [String: Value] = ["id": .int(tab.id), "title": .string(tab.title),
                                             "opened_by": .string(tab.opener.rawValue)]
                if let ended = tab.ended { item["ended"] = .string(ended) }
                return .object(item)
            })
        }
        if let size = ScreenReader.size(of: session) {
            entry["framebuffer"] = ["width": .int(size.width), "height": .int(size.height)]
        }
        if let led = session.powerIndicator { entry["power_led"] = .bool(led) }
        return entry
    }

    static func lookup(_ a: Args) throws -> MCPHost.OpenSession {
        let id = try a.required("session")
        if let open = MCPHost.shared.sessions[id] { return open }
        let ids = MCPHost.shared.sessions.keys.sorted()
        throw Failure("no open session \"\(id)\"; open sessions: \(ids.isEmpty ? "none (see open_session)" : ids.joined(separator: ", "))")
    }

    static func describe(_ session: Session) -> String {
        switch session.state {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .awaitingPassword: return "waiting for a password: the user must enter it in Regi's window"
        case .sessionExpired: return "signed out after inactivity: the user must sign in again in Regi's window"
        case .awaitingTrustOverride(let host, _): return "waiting for the user to trust \(host)'s certificate in Regi's window"
        case .connected:
            if let error = session.videoState?.error, !error.isEmpty { return "connected, no video signal: \(error)" }
            return "connected"
        case .reconnecting(let attempt): return "reconnecting (attempt \(attempt))"
        case .kicked: return "kicked: another client took over the device"
        case .failed(let reason): return "failed: \(reason)"
        }
    }

    static func noVideo(_ open: MCPHost.OpenSession) -> Failure {
        Failure("no video from \(open.id) yet (\(describe(open.session)))")
    }

    /// When the device says there is no HDMI signal, frames stop arriving and
    /// the last one stays put: say so rather than let a stale frame pass as live.
    static func signalWarning(_ open: MCPHost.OpenSession) -> String? {
        guard let error = open.session.videoState?.error, !error.isEmpty else { return nil }
        return "the device reports no video signal (\(error)); this frame may be stale"
    }

    // MARK: - Screenshot

    private static func screenshot(_ a: Args) async throws -> Outcome {
        let open = try lookup(a)
        await MCPHost.shared.watch(open)
        guard let size = ScreenReader.size(of: open.session) else { throw noVideo(open) }
        var scale = 1.0
        if let w = a.number("max_width"), w > 0 { scale = min(scale, w / Double(size.width)) }
        if let h = a.number("max_height"), h > 0 { scale = min(scale, h / Double(size.height)) }
        let format = a.string("format") ?? "png"
        guard format == "png" || format == "jpeg" else { throw Failure("format is png or jpeg") }

        guard let image = await ScreenReader.frame(of: open.session, scale: scale) else { throw noVideo(open) }
        var data = await Task.detached { ScreenReader.encode(image, png: format == "png") }.value
        var mime = "image/\(format)"
        var notes: [String] = []
        // The Anthropic API refuses images over 5 MB, measured base64-encoded.
        if format == "png", (data?.count ?? 0) * 4 / 3 > 5_000_000 {
            data = await Task.detached { ScreenReader.encode(image, png: false) }.value
            mime = "image/jpeg"
            notes.append("The PNG was over 5 MB, so this is a JPEG.")
        }
        guard let data else { throw Failure("couldn't encode the frame") }
        if scale < 1 {
            notes.insert("\(image.width)×\(image.height) image of the \(size.width)×\(size.height) framebuffer (scale \(String(format: "%.3f", scale))). Coordinates take framebuffer pixels: divide this image's pixel positions by the scale.", at: 0)
        } else {
            notes.insert("\(size.width)×\(size.height), the full framebuffer: coordinates take these pixels.", at: 0)
        }
        if let warning = signalWarning(open) { notes.append(warning) }
        return Outcome(content: [imageContent(data, mimeType: mime), textContent(notes.joined(separator: " "))],
                       summary: "\(image.width)×\(image.height) \(mime.dropFirst(6)), \(data.count / 1024) KB")
    }

    // MARK: - Script

    private static func runScript(_ a: Args, connection: UUID) async throws -> Outcome {
        let open = try lookup(a)
        let script = try a.required("script")
        guard MCPHost.shared.scripts[open.id] == nil else {
            throw Failure("a script is already running on \(open.id); wait for it to finish")
        }
        await MCPHost.shared.watch(open)
        let timeout = min(max(a.number("timeout_s") ?? 60, 1), 600)
        let run = ScriptRun(open: open, connection: connection, client: MCPHost.shared.clientName(connection))
        MCPHost.shared.scripts[open.id] = run
        defer { if MCPHost.shared.scripts[open.id] === run { MCPHost.shared.scripts[open.id] = nil } }

        let report = await withTaskCancellationHandler {
            await run.run(script, timeout: timeout)
        } onCancel: {
            run.stop("cancelled by the client")
        }

        var reply: [String: Value] = ["log": .array(report.log.map(Value.string))]
        if case .failure = report.result { reply["ok"] = false } else { reply["ok"] = true }
        // Snapshots the script asked for, each after its caption.
        var images: [Tool.Content] = report.snapshots.flatMap { snapshot in
            [textContent(snapshot.caption), imageContent(snapshot.jpeg)]
        }
        let trace = Value.array(report.trace.map(Value.string))
        switch report.result {
        case .success(let result):
            reply["result"] = (try? JSONDecoder().decode(Value.self, from: Data(result.utf8))) ?? .null
            reply["elapsed_s"] = .double((report.elapsed * 10).rounded() / 10)
            if a.raw["trace"]?.boolValue == true { reply["trace"] = trace }
            if report.unfinishedInput > 0 {
                reply["warning"] = .string("\(report.unfinishedInput) keyboard or pointer call(s) had not finished when the script returned, so they were cut short or skipped. Await every call.")
            }
            if let warning = signalWarning(open) { reply["video"] = .string(warning) }
            return Outcome(content: [json(.object(reply))] + images, summary: script)
        case .failure(let failure):
            reply["error"] = .string(failure.message)
            if let line = failure.line { reply["line"] = .int(line) }
            reply["trace"] = trace
            reply["screen"] = await screenText(open)
            // What the screen looked like when it failed: often what explains it.
            if let jpeg = await failureShot(open) {
                images += [textContent("The screen when the script failed (1280 px wide at most; framebuffer = image pixel ÷ scale, see list_sessions for its size)."),
                           imageContent(jpeg)]
            }
            return Outcome(content: [json(.object(reply))] + images, summary: script, failure: failure.message,
                           failureInContent: true)
        }
    }

    private static func failureShot(_ open: MCPHost.OpenSession) async -> Data? {
        guard MCPHost.shared.sessions[open.id]?.session === open.session,
              let size = ScreenReader.size(of: open.session),
              let image = await ScreenReader.frame(of: open.session, scale: min(1, 1280 / Double(size.width)))
        else { return nil }
        return await Task.detached { ScreenReader.encode(image, png: false) }.value
    }

    static func imageContent(_ data: Data, mimeType: String = "image/jpeg") -> Tool.Content {
        .image(data: data.base64EncodedString(), mimeType: mimeType, annotations: nil, _meta: nil)
    }

    /// What is on screen now, as text lines, for a failed script's report.
    private static func screenText(_ open: MCPHost.OpenSession) async -> Value {
        guard MCPHost.shared.sessions[open.id]?.session === open.session,
              let image = await ScreenReader.frame(of: open.session),
              let lines = try? await Task.detached(operation: { try ScreenReader.recognizeText(in: image) }).value
        else { return .null }
        return .array(lines.map { .string($0.text) })
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ⏎ ")
    }

    // MARK: - Power

    private static func power(_ a: Args) async throws -> Outcome {
        let open = try lookup(a)
        let name = try a.required("action")
        let available = open.session.availablePowerActions
        guard let action = KVMPowerAction(rawValue: name), available.contains(action) else {
            throw Failure("\(open.id) offers: \(available.isEmpty ? "no power actions" : available.map(\.rawValue).joined(separator: ", "))")
        }
        try await open.session.sendPowerAction(action)
        return Outcome(content: [textContent("sent \(name) to \(open.id)")], summary: name)
    }

    // MARK: - Files

    /// Files from this Mac into the host's Downloads folder (JetKVM OS
    /// Services), the same as dropping them on the session window: the user
    /// sees the progress there and can cancel. Waits for the batch to end.
    private static func sendFiles(_ a: Args) async throws -> Outcome {
        let open = try lookup(a)
        guard open.session.canDropFiles else {
            throw Failure("\(open.id) takes no files now: that needs a connected JetKVM whose host runs OS Services")
        }
        let paths = a.raw["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !paths.isEmpty else { throw Failure("missing paths (files on this Mac)") }
        let urls = try paths.map { path in
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile else {
                throw Failure("no file at \(path) on this Mac")
            }
            guard isFile else { throw Failure("\(path) isn't a file (folders can't be sent; zip it first)") }
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure("can't read \(path)") }
            return url
        }
        let session = open.session
        // A drop already running takes these as its next batch, appended
        // to its items; otherwise they start a new one.
        let first = session.fileDrop.flatMap { $0.outcome == nil ? $0.items.count : nil } ?? 0
        session.dropFiles(urls)
        guard let items = session.fileDrop?.items, items.count >= first + urls.count else {
            throw Failure(session.fileDrop?.outcome ?? "the files weren't taken")
        }
        let ids = items[first..<(first + urls.count)].map(\.id)
        let mine = { (session.fileDrop?.items ?? []).filter { ids.contains($0.id) } }

        let timeout = min(max(a.number("timeout_s") ?? 300, 1), 3600)
        let deadline = Date().addingTimeInterval(timeout)
        while session.fileDrop?.outcome == nil, Date() < deadline {
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                for id in ids { session.cancelFileDrop(item: id) }
                throw error
            }
        }
        let files: [Value] = mine().map { item in
            var entry: [String: Value] = ["name": .string(item.name), "size": .int(Int(item.size))]
            switch item.state {
            case .pending: entry["state"] = "sending"; entry["sent_bytes"] = .int(Int(item.sentBytes))
            case .sent: entry["state"] = "sent"
            case .cancelled: entry["state"] = "cancelled"
            case .failed(let why): entry["state"] = "failed"; entry["error"] = .string(why)
            }
            return .object(entry)
        }
        let states = files.compactMap { $0.objectValue?["state"]?.stringValue }
        let sent = states.filter { $0 == "sent" }.count
        var reply: [String: Value] = ["files": .array(files)]
        if session.fileDrop?.outcome == nil {
            reply["note"] = .string("Still sending after \(Int(timeout)) s; it carries on, with its progress in the session window.")
        }
        let failure = states.contains { $0 == "failed" || $0 == "cancelled" } ? "\(sent) of \(urls.count) sent" : nil
        return Outcome(content: [json(.object(reply))], summary: "\(sent) of \(urls.count) files sent", failure: failure,
                       failureInContent: true)
    }

    // MARK: - Output

    static func textContent(_ string: String) -> Tool.Content {
        .text(text: string, annotations: nil, _meta: nil)
    }

    static func json(_ value: Value) -> Tool.Content {
        textContent(encode(value))
    }

    static func encode(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    // MARK: - Definitions

    /// The schemas and descriptions: the documentation the LLM reads.
    static let definitions: [Tool] = {
        func object(_ properties: [String: Value], required: [String] = []) -> Value {
            ["type": "object", "properties": .object(properties), "required": .array(required.map(Value.string))]
        }
        func property(_ type: String, _ description: String) -> Value {
            ["type": .string(type), "description": .string(description)]
        }
        let session = property("string", "Session id from list_sessions (host:port).")
        let readOnly = Tool.Annotations(readOnlyHint: true)

        return [
            Tool(name: "list_hosts",
                 description: "Saved hosts in Regi (JetKVM, PiKVM, VNC and RDP), with whether each has an open session. Pass an id to open_session.",
                 inputSchema: object([:]), annotations: readOnly),
            Tool(name: "open_session",
                 description: """
                    Open a saved host in a Regi window and connect; the user sees the window. Waits up to 15 s for the \
                    connection to settle, then returns the session as list_sessions describes it (id, state, framebuffer \
                    size, …). If the state says Regi is waiting for a password or a certificate decision, the user has to \
                    answer in that window: check back with list_sessions. An RDP host behind Microsoft Entra may also \
                    open a Microsoft sign-in window, the first time or once the sign-in expires; the user completes it.
                    """,
                 inputSchema: object(["host": property("string", "A host id from list_hosts (host:port), or the host's name.")],
                                     required: ["host"]),
                 annotations: .init(destructiveHint: false, idempotentHint: true)),
            Tool(name: "close_session",
                 description: "Close a session's window, which disconnects it.",
                 inputSchema: object(["session": session], required: ["session"]),
                 annotations: .init(destructiveHint: false)),
            Tool(name: "list_sessions",
                 description: """
                    Open sessions: id, state, framebuffer size (the pixel space every coordinate uses), available power \
                    actions, the power LED, whether a script is running, whether run_script's clipboard and send_files \
                    work there, and the host terminals open in the session (present when run_script's terminal API works \
                    there). power_led is the target's power LED as the device's ATX power integration reads it, absent \
                    while that integration isn't answering. It only means something when an ATX board is wired to the \
                    target's front panel: without one (a Mac has no such header) it can read false on a running machine.
                    """,
                 inputSchema: object([:]), annotations: readOnly),
            Tool(name: "screenshot",
                 description: """
                    The session's current frame as an image, at the remote display's full resolution unless max_width or \
                    max_height ask for less. PNG by default: lossless, exactly what Regi shows; jpeg is smaller. The text \
                    part gives the scale when the image is reduced. To read text or find something to click, \
                    run_script's screen.text() is cheaper: it costs no image tokens.
                    """,
                 inputSchema: object(["session": session,
                                      "max_width": property("number", "Largest width to return, in pixels."),
                                      "max_height": property("number", "Largest height to return, in pixels."),
                                      "format": ["type": "string", "enum": ["png", "jpeg"], "description": "png by default."]],
                                     required: ["session"]),
                 annotations: readOnly),
            Tool(name: "run_script",
                 description: runScriptDescription,
                 inputSchema: object(["session": session,
                                      "script": property("string", "JavaScript: the body of an async function."),
                                      "timeout_s": property("number", "Stop the script after this long; 60 by default, at most 600."),
                                      "trace": property("boolean", "Return the trace on success too (a failure always has it).")],
                                     required: ["session", "script"])),
            Tool(name: "send_files",
                 description: """
                    Copy files from this Mac into the host's Downloads folder, as if the user dropped them on the session \
                    window, where they see the progress and can cancel. Needs a JetKVM whose host runs OS Services \
                    (list_sessions: send_files). Waits for the transfer to finish, then gives each file's state: sent, \
                    failed (with an error), cancelled (by the user), or sending (with sent_bytes) if timeout_s ran out \
                    first. Files only, not folders: zip a folder first.
                    """,
                 inputSchema: object(["session": session,
                                      "paths": ["type": "array", "items": ["type": "string"],
                                                "description": "Absolute paths of files on this Mac (~ is expanded)."],
                                      "timeout_s": property("number", "Stop waiting after this long (the transfer carries on); 300 by default, at most 3600.")],
                                     required: ["session", "paths"]),
                 annotations: .init(destructiveHint: false)),
            Tool(name: "power",
                 description: """
                    Run one of the session's power actions (list_sessions shows which): powerButtonShort, powerButtonLong \
                    (force off), reset, shutdown, reboot. This acts on a real machine's power.
                    """,
                 inputSchema: object(["session": session,
                                      "action": property("string", "A power action from list_sessions.")],
                                     required: ["session", "action"]),
                 annotations: .init(destructiveHint: true)),
        ]
    }()

    private static let runScriptDescription = """
        Operate one session with JavaScript: read the screen, type, click and wait, all in one call. A whole flow \
        (press a key, wait for a prompt, pick a menu entry, confirm) is one run_script, so prefer it over \
        several calls. The script is the body of an async function: await every call, and return what you want \
        back (any JSON value). While it runs, the user's keyboard and mouse on this host are paused, so never \
        wait inside a script for the user to do something.

        API. Coordinates are framebuffer pixels; every function but log returns a Promise.
        type Line = { text, x, y, box: [x, y, w, h], confidence }   // x, y: the centre, a ready click target
        type Element = Line                                          // a detected control; text is "" for an icon
        type Target = string | RegExp | Line | Element | { x, y }
        screen.size(): { width, height }
        screen.text(region?: { x, y, width, height }): Line[]        // on-device OCR, top to bottom, left to right within a row
        screen.find(what: string | RegExp, region?): Line[]
        screen.elements(region?): Element[]                          // buttons, icons, fields, rows, with the text inside each; region keeps those centred in it
        screen.waitForText(what, { timeoutS = 30, gone = false, region }?): Line | null
        screen.waitStable({ quietMs = 500, timeoutS = 10, afterChange = false }?): boolean   // true once the picture stops changing
        screen.snapshot(label?, { region, maxWidth = 1280, marks }?)   // attach a JPEG to the reply for you to see
        keys.press(...chords, { intervalMs = 100 }?)
        keys.type(text, { delayMs = 15 }?)
        pointer.click(target, { button = "left", count = 1 }?)
        pointer.move(target, { durationMs = 0 }?)                       // 0 jumps; more glides
        pointer.drag(from, to, { durationMs = 300, button = "left" }?)
        pointer.scroll(dy, dx = 0)                                      // wheel notches at the pointer; dy > 0 scrolls down
        terminal.list(), terminal.open(), terminal.get(id): Terminal     // see Terminals below
        clipboard.get(): string | null, clipboard.set(text)             // the host's text clipboard; see Clipboard below
        sleep(ms)
        log(...values)

        Text: a string matches case-insensitively as a substring, and exact matches win over partial ones; if \
        nothing matches, spaces are ignored (OCR merges and splits words). A RegExp is tested against each line. A string or RegExp target must match exactly one line: none or several \
        throws, listing the screen's text (with positions when several match), so pick one and pass it or {x, y}. \
        waitForText throws on timeout, with the visible text; gone: true waits for the text to disappear. Text \
        is matched anywhere on screen, address-bar suggestions and tab titles included: pass a region to wait for \
        the page's own text. A region also reads small text far better: a 12 pt line that full-screen OCR \
        garbles often reads exactly in a region a little larger than the line.

        Timing: keys typed while a page or window is still opening are lost. After anything that navigates or \
        opens something, wait for text that only the new content shows (in a region), or for \
        waitStable({ afterChange: true }), before typing: it first waits for the screen to differ from how it \
        looked before your last key press or pointer action, so a page that hasn't started loading isn't taken \
        for a loaded one, and returns false if nothing changed. Prefer either \
        over sleep(). A small change (a line of streaming text, a spinner) may not count as change: wait for the \
        text you need instead.

        Scrolling: pointer.scroll moves by wheel notches, whose distance varies; keys.press("pagedown") or \
        "space" moves a page. Hovering: the pointer stays where it clicked, so tooltips and link previews can \
        cover what you read next; pointer.move it out of the way first.

        Keys: \(KeyNames.accepted) keys.type sends printable ASCII, newline (Enter) and tab as US-layout keystrokes. \
        They are keystrokes, so the host's autocorrect, smart quotes and autocomplete apply ("regi" can arrive as \
        "regional"): when the text must arrive exactly, paste it (see Clipboard).

        Seeing: screen.snapshot shows you what OCR can't read (icons, layout, colours). Image tokens grow with \
        pixels, so pass a region when you know where to look; it is cropped at full resolution, then scaled to \
        maxWidth. At most \(ScriptRun.maxSnapshots) per run; each image comes with a caption that maps its \
        pixels back to framebuffer pixels. To click something you only see in an image, don't convert pixels by \
        hand: click its text, or snapshot elements with marks (below) and click the one you pick by index.

        Controls without text: screen.elements() runs an on-device detector for interactive things (buttons, \
        icons, toggles, fields, list rows) and attaches the OCR text inside each. Icons mostly have text "", \
        but OCR reads some symbols (÷, ×, +, >) as a character, so don't rely on !e.text alone: pick by \
        position relative to text you can read, e.g. the element just left of a "Wi-Fi" line, or the one \
        right of "%". When you can't tell which icon is which, return the candidates and \
        snapshot(label, { marks: candidates }): each box is drawn tagged with its index in marks, so you can \
        pick one by number next call. Elements are detections, not facts: a few miss, a few are spurious, so \
        keep marks to the candidates (a region or a filter), not the whole screen.

        Clipboard: where list_sessions says clipboard: true (VNC, or a JetKVM whose host runs OS Services), \
        clipboard.set puts text on the host's clipboard and clipboard.get reads it: a JetKVM asks the host \
        each time; a VNC server tells Regi only about copies made while connected, so there it is the last one \
        reported (null: none yet). This Mac's clipboard is never involved. \
        To enter text keys.type can't (non-ASCII, a non-US layout, a long block), set it and paste: \
        await clipboard.set("Grüße"); await keys.press("ctrl+v") (cmd+v on a Mac host). Text-only; a VNC server \
        without the Extended Clipboard takes Latin-1 only, a JetKVM at most 64 KB.

        Terminals: where list_sessions has a terminals list (a JetKVM whose host runs OS Services, or an RDP \
        host running rdpty, and the user allowed it), a script can use real shells on the host, as its logged-in \
        desktop user. They are the tabs in the session window's status bar, shown in the terminal panel above it: \
        the user sees them and may have opened some (opened_by: "you"). terminal.open() adds a tab and shows the \
        panel (up to 4 on JetKVM, up to 32 on RDP); the user may hide the panel again, which keeps the shells \
        running. Ids are numbers, counting up per session window and never reused; closing the last terminal also \
        closes the panel. A terminal stays open across \
        run_script calls until it is closed, so a long job can be checked on later with terminal.get(id). \
        The screen is a real terminal emulator's, so pagers, prompts, progress bars, full-screen programs and \
        any shell (zsh, bash, fish, PowerShell) work as they would for a person.
        type Terminal = {
          id,
          type(text),                     // keystrokes; "\n" is Enter
          press(...chords, { intervalMs = 50 }?),   // "ctrl+c", "q", "up", "tab", "esc", "alt+b"
          text(): string[],               // the visible screen
          mark(): number,                 // the cursor's line, for since
          output({ since }?): string[],   // rendered lines since the last type/press (or since a mark; 0 = all)
          waitForText(what, { timeoutS = 30, since, gone = false }?): { text, index, match } | null,
          close(),                        // ends the shell
        }
        waitForText matches lines printed since the last type/press: a string case-insensitively, a RegExp \
        with its groups in match. It throws on timeout or if the shell ends, with the last lines. A command \
        gives no exit status by itself; type `cmd; echo "rc=$?"` (PowerShell: `cmd; "rc=$LASTEXITCODE"`) and \
        wait for /rc=(\\d+)/: the echoed command line shows the literal $?, so only the result matches. A \
        pager (git log, man) waits on its screen: press "q". A program asking a question waits for your \
        answer; ctrl+c stops a command. Start a line with a space to keep it out of shell history.
        Example: const t = await terminal.open(); await t.type('uname -a; echo "rc=$?"\\n'); \
        const done = await t.waitForText(/rc=(\\d+)/); return { rc: Number(done.match[1]), out: await t.output() };

        Returns {ok: true, result, log, elapsed_s}, then any snapshots. trace: true adds the trace: one timed \
        line per key press, typing, click (what was asked for and where it landed), wait and snapshot. A script \
        that fails returns {ok: false, error, line, log, trace, screen}: the message, the script line, your log() \
        output, the trace, and the text on screen, followed by any snapshots and a screenshot of that moment. \
        Check ok before trusting result.

        Example:
        await keys.press("ctrl+alt+delete");
        await screen.waitForText(/press (del|f2)/i, { timeoutS: 60 });
        await keys.press("delete");
        await screen.waitForText("Boot");
        await pointer.click("Boot");
        return (await screen.text()).map(l => l.text);
        """
}
