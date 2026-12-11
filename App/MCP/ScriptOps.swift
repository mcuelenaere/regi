// SPDX-License-Identifier: AGPL-3.0-or-later

import CoreGraphics
import CoreVideo
import Foundation
import KVMKit
import MCP

/// What a script can ask of Regi, by name; `ScriptRun` decides when each
/// runs. Keyboard and pointer ops always let go of what they press: a stopped
/// script cancels them only between presses, never while a key or button is
/// down. `power` and session management are deliberately not here.
@MainActor
enum ScriptOps {
    typealias Failure = MCPTools.Failure

    /// Mean colour difference (0–255) between two thumbnails above which the
    /// screen counts as changing.
    static let stableThreshold = 1.0

    static func run(_ name: String, _ json: String, in run: ScriptRun) async throws -> Value {
        let args = MCPTools.Args(raw: (try? JSONDecoder().decode([String: Value].self, from: Data(json.utf8))) ?? [:])
        let open = run.open
        guard MCPHost.shared.sessions[open.id]?.session === open.session else {
            throw Failure("the session's window was closed")
        }
        let started = Date()
        if ScriptRun.inputOps.contains(name), !name.hasPrefix("terminal_") {
            // The backends drop input silently while not connected.
            guard case .connected = open.session.state else {
                throw Failure("\(open.id) is \(MCPTools.describe(open.session)), so input would be lost")
            }
            run.beforeInput = await ScreenReader.thumbnail(of: open.session)
        }
        do {
            let (value, summary) = try await perform(name, args, open, run)
            if let summary { record(run, name, summary, error: nil, since: started) }
            return value
        } catch {
            if !(error is CancellationError), !["ocr", "elements", "size", "terminal_text", "terminal_output", "terminal_list"].contains(name) {
                record(run, name, "", error: "\(error)", since: started)
            }
            throw error
        }
    }

    /// Keyboard and pointer actions, and waits, get a row in the activity
    /// window; reads don't, since `waitForText` polls them several times a second.
    private static func record(_ run: ScriptRun, _ name: String, _ details: String, error: String?, since started: Date) {
        MCPHost.shared.record(.init(time: started, client: run.client, session: run.open.id,
                                    tool: "run_script ▸ \(name)", details: details,
                                    result: error ?? "ok", isError: error != nil,
                                    duration: Date().timeIntervalSince(started)))
    }

    private static func perform(_ name: String, _ a: MCPTools.Args, _ open: MCPHost.OpenSession,
                                _ run: ScriptRun) async throws -> (Value, String?) {
        let session = open.session
        switch name {
        case "size":
            guard let size = ScreenReader.size(of: session) else { throw MCPTools.noVideo(open) }
            return (["width": .int(size.width), "height": .int(size.height)], nil)
        case "ocr": return (try await ocr(a, open, run), nil)
        case "elements": return (try await elements(a, open), nil)
        case "snapshot": return try await snapshot(a, open, run)
        case "stable": return try await stable(a, open, run)
        case "press": return try await press(a, session)
        case "type": return try await type(a, session)
        case "move": return try await move(a, open)
        case "click": return try await click(a, open)
        case "drag": return try await drag(a, open)
        case "scroll": return try await scroll(a, session)
        case let name where name.hasPrefix("terminal_"): return try await terminal(name, a, open)
        case "clipboard_get", "clipboard_set": return try await clipboard(name, a, open)
        default: throw Failure("unknown operation \(name)")
        }
    }

    // MARK: - Clipboard

    /// The host's text clipboard (VNC, or a JetKVM whose host runs OS
    /// Services), apart from the clipboard sync: this Mac's pasteboard is
    /// neither read nor written.
    private static func clipboard(_ name: String, _ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> (Value, String?) {
        guard let clipboard = open.session.textClipboard, clipboard.isAvailable else {
            throw Failure("\(open.id) has no clipboard now: that needs a connected VNC server, or a JetKVM whose host runs OS Services")
        }
        if name == "clipboard_get" {
            let text = try await clipboard.readRemote()
            return (text.map(Value.string) ?? .null, text.map { "read \($0.count) characters" } ?? "read: unknown")
        }
        guard let text = a.string("text") else { throw Failure("missing text") }
        try await clipboard.writeRemote(text)
        return (.object([:]), String(text.prefix(200)))
    }

    // MARK: - Host terminals

    /// The shells in the session window's terminal panel (JetKVM with OS
    /// Services), yours and the scripts'. Only when the user allowed it in
    /// Settings: a shell runs anything as the host's desktop user.
    private static func terminal(_ name: String, _ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> (Value, String?) {
        guard UserDefaults.standard.bool(forKey: MCPHost.terminalsEnabledKey) else {
            throw Failure("host terminals are off for scripts; the user can turn them on in Regi ▸ Settings ▸ MCP ▸ Allow scripts to use host terminals")
        }
        let terminals = open.terminals
        if name == "terminal_list" {
            return (.array(terminals.tabs.map(describe)), nil)
        }
        if name == "terminal_open" {
            guard terminals.canOpen else {
                throw Failure("\(open.id) offers no terminal: that needs a JetKVM whose host runs OS Services with its terminal on, or an RDP host running rdpty")
            }
            let tab = try await terminals.open(by: .script)
            return (["id": .int(tab.id), "mark": .int(tab.mark)], "opened terminal \(tab.id)")
        }
        let id = Int(a.number("id") ?? -1)
        guard let tab = terminals.tab(id) else {
            let open = terminals.tabs.map { String($0.id) }.joined(separator: ", ")
            throw Failure("no terminal \(id) in \(open.isEmpty ? "this session (none is open)" : "this session; open: \(open)")")
        }
        switch name {
        case "terminal_text":
            return (["lines": .array(tab.screen.map(Value.string)), "mark": .int(tab.mark)], nil)
        case "terminal_output":
            let since = a.number("since").map { Int($0) } ?? tab.mark
            var result: [String: Value] = ["lines": .array(tab.output(since: since).map(Value.string))]
            if let ended = tab.ended { result["ended"] = .string(ended) }
            return (.object(result), nil)
        case "terminal_type":
            try running(tab)
            let text = try a.required("text")
            let mark = tab.mark
            tab.type(text)
            return (["mark": .int(mark)], "terminal \(tab.id): \(text.prefix(200))")
        case "terminal_press":
            try running(tab)
            let chords = a.raw["chords"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let interval = min(max(a.number("interval_ms") ?? 50, 0), 2000)
            let mark = tab.mark
            for (index, chord) in chords.enumerated() {
                if index > 0 { try await Task.sleep(for: .milliseconds(Int(interval))) }
                do { try tab.press(chord) } catch { throw Failure("\(error)") }
            }
            return (["mark": .int(mark)], "terminal \(tab.id): \(chords.joined(separator: ", "))")
        case "terminal_close":
            terminals.close(tab)
            return (.object([:]), "closed terminal \(tab.id)")
        default:
            throw Failure("unknown operation \(name)")
        }
    }

    private static func running(_ tab: HostTerminal) throws {
        if let ended = tab.ended { throw Failure("terminal \(tab.id) has ended (\(ended)); open another") }
    }

    private static func describe(_ tab: HostTerminal) -> Value {
        var entry: [String: Value] = ["id": .int(tab.id), "title": .string(tab.title),
                                      "opened_by": .string(tab.opener.rawValue)]
        if let ended = tab.ended { entry["ended"] = .string(ended) }
        return .object(entry)
    }

    // MARK: - Screen

    /// The `region` argument, clipped to the framebuffer; nil when there is none.
    private static func region(_ a: MCPTools.Args, width: Int, height: Int) throws -> CGRect? {
        guard let region = a.raw["region"]?.objectValue else { return nil }
        func number(_ key: String) -> Double { region[key]?.doubleValue ?? region[key]?.intValue.map(Double.init) ?? 0 }
        let rect = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height")).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isNull, !rect.isEmpty else {
            throw Failure("region must lie inside the \(width)×\(height) framebuffer")
        }
        return rect
    }

    /// What a script sees of a box: its centre as a click target, the box, a confidence.
    private static func place(_ box: CGRect, _ confidence: Float, text: String) -> Value {
        ["text": .string(text), "x": .int(Int(box.midX)), "y": .int(Int(box.midY)),
         "box": [.int(Int(box.minX)), .int(Int(box.minY)), .int(Int(box.width.rounded())), .int(Int(box.height.rounded()))],
         "confidence": .double((Double(confidence) * 100).rounded() / 100)]
    }

    /// OCR of the frame, or of just the region: a crop reads small text better.
    /// The same frame and region read the same, so `waitForText` polling a
    /// screen that hasn't changed reuses the last result.
    private static func ocr(_ a: MCPTools.Args, _ open: MCPHost.OpenSession, _ run: ScriptRun) async throws -> Value {
        guard let buffer = ScreenReader.buffer(of: open.session) else { throw MCPTools.noVideo(open) }
        let rect = try region(a, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        if let last = run.lastOCR, last.buffer === buffer, last.region == rect { return last.value }
        let lines = try await Task.detached {
            guard let image = ScreenReader.render(buffer, region: rect) else { throw Failure("couldn't capture the frame") }
            return try ScreenReader.recognizeText(in: image)
        }.value
        let origin = rect?.origin ?? .zero
        let value = Value.array(lines.map { place($0.box.offsetBy(dx: origin.x, dy: origin.y), $0.confidence, text: $0.text) })
        run.lastOCR = (buffer, rect, value)
        return value
    }

    /// Detected controls, each with the OCR text it shares at least half of
    /// the smaller box with ("" for an icon), both read from the same frame.
    /// Overlap rather than containment: on text screens the detector boxes
    /// single words, which must not pass for icons. The detector always sees
    /// the whole frame: it was trained on screenshots at their own scale, and
    /// a blown-up crop loses controls (Calculator's ÷ × − +). A region only
    /// keeps the elements centred inside it. Top to bottom, left to right.
    private static func elements(_ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> Value {
        guard let image = await ScreenReader.frame(of: open.session) else { throw MCPTools.noVideo(open) }
        let rect = try region(a, width: image.width, height: image.height)
        async let detected = Task.detached { try ScreenReader.detectElements(in: image) }.value
        async let read = Task.detached { try ScreenReader.recognizeText(in: image) }.value
        guard let elements = try await detected else { throw Failure("this build of Regi has no UI element detector") }
        let lines = try await read
        return .array(elements
            .filter { rect?.contains(CGPoint(x: $0.box.midX, y: $0.box.midY)) ?? true }
            .sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
            .map { element in
                let text = lines.filter { ScreenReader.overlaps(element.box, $0.box) }.map(\.text)
                return place(element.box, element.confidence, text: text.joined(separator: " "))
            })
    }

    /// A JPEG of the screen, or of a region of it, attached to the reply for
    /// the LLM to look at. Cropped at full resolution, then scaled down to
    /// `max_width`: a small region costs few image tokens and stays sharp.
    private static func snapshot(_ a: MCPTools.Args, _ open: MCPHost.OpenSession, _ run: ScriptRun) async throws -> (Value, String?) {
        guard let size = ScreenReader.size(of: open.session) else { throw MCPTools.noVideo(open) }
        let full = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let region = try region(a, width: size.width, height: size.height) ?? full
        let maxWidth = min(max(a.number("max_width") ?? 1280, 64), 1920)
        let scale = min(1, maxWidth / region.width)
        // Boxes to number, in framebuffer pixels, mapped into the image.
        let marks = try (a.raw["marks"]?.arrayValue ?? []).map { mark -> CGRect in
            let numbers = mark.objectValue?["box"]?.arrayValue?.compactMap { $0.doubleValue ?? $0.intValue.map(Double.init) } ?? []
            guard numbers.count == 4 else { throw Failure("marks are elements from screen.elements() or lines from screen.text()") }
            return CGRect(x: (numbers[0] - region.minX) * scale, y: (numbers[1] - region.minY) * scale,
                          width: numbers[2] * scale, height: numbers[3] * scale)
        }
        guard let frame = await ScreenReader.frame(of: open.session, region: region == full ? nil : region, scale: scale) else {
            throw Failure("couldn't capture the frame")
        }
        let image = marks.isEmpty ? frame : await Task.detached { ScreenReader.mark(frame, boxes: marks) }.value
        guard let jpeg = await Task.detached(operation: { ScreenReader.encode(image, png: false) }).value else {
            throw Failure("couldn't capture the frame")
        }

        let label = a.string("label") ?? ""
        let place = region == full ? "the whole screen" : "region x \(Int(region.minX)), y \(Int(region.minY)), \(Int(region.width))×\(Int(region.height))"
        // How a position in the image maps back to framebuffer pixels.
        let x = Int(region.minX), y = Int(region.minY), s = String(format: "%.3f", scale)
        let mapping: String
        switch (region == full, scale < 1) {
        case (true, false): mapping = "image pixels are framebuffer pixels"
        case (true, true): mapping = "framebuffer = image pixel ÷ \(s)"
        case (false, false): mapping = "framebuffer = (\(x), \(y)) + image pixel"
        case (false, true): mapping = "framebuffer = (\(x), \(y)) + image pixel ÷ \(s)"
        }
        let number = try run.attach(jpeg) { number in
            "snapshot \(number)\(label.isEmpty ? "" : " \u{201C}\(label)\u{201D}"): \(place), \(image.width)×\(image.height); \(mapping)"
                + (marks.isEmpty ? "" : "; \(marks.count) boxes tagged with their index in marks")
        }
        return (["number": .int(number), "width": .int(image.width), "height": .int(image.height)], nil)
    }

    /// Stable once no two thumbnails 100 ms apart differ by more than the
    /// threshold for `quiet_ms`. `noise` is the largest difference seen while
    /// quiet and `peak` the largest overall, to tune the threshold on real
    /// streams.
    // ponytail: a mean over a 96 px thumbnail, so a change of a few thumbnail
    // pixels (a blinking cursor, a ticking clock) never counts; compare tiles
    // if a screen needs finer.
    /// With `after_change`, it first waits for the screen to differ from how
    /// it looked before the script's last key press or pointer action (or
    /// when called, if there was none), so a page that hasn't started loading
    /// isn't taken for a settled one; never changing is not stable.
    private static func stable(_ a: MCPTools.Args, _ open: MCPHost.OpenSession, _ run: ScriptRun) async throws -> (Value, String?) {
        let quiet = min(max(a.number("quiet_ms") ?? 500, 100), 60_000) / 1000
        let timeout = min(max(a.number("timeout_s") ?? 10, 0.1), 600)
        let started = Date()
        guard var previous = await ScreenReader.thumbnail(of: open.session) else { throw MCPTools.noVideo(open) }
        if a.raw["after_change"]?.boolValue == true {
            let before = run.beforeInput ?? previous
            while ScreenReader.difference(before, previous) <= stableThreshold {
                guard Date().timeIntervalSince(started) < timeout else {
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    return (["stable": .bool(false), "elapsed_ms": .int(ms), "changed": .bool(false),
                             "noise": .double(0), "peak": .double(0)],
                            "no change after \(ms) ms")
                }
                try await Task.sleep(for: .milliseconds(100))
                guard let next = await ScreenReader.thumbnail(of: open.session) else { throw MCPTools.noVideo(open) }
                previous = next
            }
        }
        var quietSince = Date(), changed = a.raw["after_change"]?.boolValue == true, noise = 0.0, peak = 0.0
        while true {
            try await Task.sleep(for: .milliseconds(100))
            guard let next = await ScreenReader.thumbnail(of: open.session) else { throw MCPTools.noVideo(open) }
            let difference = ScreenReader.difference(previous, next)
            previous = next
            peak = max(peak, difference)
            if difference > stableThreshold {
                changed = true
                quietSince = Date()
                noise = 0
            } else {
                noise = max(noise, difference)
            }
            let now = Date()
            let isStable = now.timeIntervalSince(quietSince) >= quiet
            guard isStable || now.timeIntervalSince(started) >= timeout else { continue }
            let ms = Int(now.timeIntervalSince(started) * 1000)
            let rounded = { (value: Double) in Value.double((value * 100).rounded() / 100) }
            return (["stable": .bool(isStable), "elapsed_ms": .int(ms), "changed": .bool(changed),
                     "noise": rounded(noise), "peak": rounded(peak)],
                    "\(isStable ? "stable" : "still changing") after \(ms) ms; noise \(String(format: "%.2f", noise)), peak \(String(format: "%.2f", peak))")
        }
    }

    // MARK: - Keyboard

    private static func press(_ a: MCPTools.Args, _ session: Session) async throws -> (Value, String?) {
        let names = a.raw["chords"]?.arrayValue?.compactMap(\.stringValue) ?? []
        guard !names.isEmpty else { throw Failure("keys.press needs at least one chord") }
        // Every chord parses before any is sent.
        let chords = try names.map { try KeyNames.chord($0) }
        let gap = min(max(a.number("interval_ms") ?? 100, 0), 5000)
        for (index, chord) in chords.enumerated() {
            // Nothing is held between chords, so a stop may land here.
            if index > 0 { try await Task.sleep(for: .milliseconds(gap)) }
            await press(chord, on: session)
        }
        return (.null, names.joined(separator: ", "))
    }

    /// Modifiers travel the same `flagsChanged` path as a real keyboard's:
    /// the backends read held state from the device bits in `rawFlags`.
    private static func press(_ chord: KeyNames.Chord, on session: Session) async {
        var held: UInt64 = 0
        for modifier in chord.modifiers {
            held |= ModifierTracker.deviceFlagBit(forKeyCode: modifier) ?? 0
            session.handleFlagsChanged(virtualKeyCode: modifier, rawFlags: held, source: .eventTap)
            await pause(15)
        }
        if let key = chord.key {
            session.sendKeypress(virtualKeyCode: key, pressed: true, source: .eventTap)
            // macOS ignores a Caps Lock tap shorter than about 150 ms.
            await pause(key == KeyNames.capsLock ? 200 : 40)
            session.sendKeypress(virtualKeyCode: key, pressed: false, source: .eventTap)
        }
        for modifier in chord.modifiers.reversed() {
            await pause(15)
            held &= ~(ModifierTracker.deviceFlagBit(forKeyCode: modifier) ?? 0)
            session.handleFlagsChanged(virtualKeyCode: modifier, rawFlags: held, source: .eventTap)
        }
    }

    private static func type(_ a: MCPTools.Args, _ session: Session) async throws -> (Value, String?) {
        let text = a.string("text") ?? ""
        let strokes = try KeyNames.strokes(for: text)
        let delay = min(max(a.number("delay_ms") ?? 15, 1), 1000)
        let shiftBit = ModifierTracker.deviceFlagBit(forKeyCode: KeyNames.shift) ?? 0
        var shifted = false
        for stroke in strokes {
            if Task.isCancelled { break }
            if stroke.shift != shifted {
                shifted = stroke.shift
                session.handleFlagsChanged(virtualKeyCode: KeyNames.shift, rawFlags: shifted ? shiftBit : 0, source: .eventTap)
                await pause(delay)
            }
            session.sendKeypress(virtualKeyCode: stroke.keyCode, pressed: true, source: .eventTap)
            await pause(delay)
            session.sendKeypress(virtualKeyCode: stroke.keyCode, pressed: false, source: .eventTap)
            await pause(delay)
        }
        if shifted {
            session.handleFlagsChanged(virtualKeyCode: KeyNames.shift, rawFlags: 0, source: .eventTap)
        }
        try Task.checkCancellation()
        return (.null, text)
    }

    /// A pause inside a press: never throws, so a stopped script still lets go.
    private static func pause(_ ms: Double) async {
        try? await Task.sleep(for: .milliseconds(ms))
    }

    // MARK: - Pointer

    private typealias Point = (x: Int32, y: Int32)

    private static func point(_ a: MCPTools.Args, _ xKey: String, _ yKey: String, _ open: MCPHost.OpenSession) throws -> Point {
        guard let size = ScreenReader.size(of: open.session) else { throw MCPTools.noVideo(open) }
        let x = try a.requiredNumber(xKey), y = try a.requiredNumber(yKey)
        guard x >= 0, y >= 0, x < Double(size.width), y < Double(size.height) else {
            throw Failure("(\(String(format: "%g", x)), \(String(format: "%g", y))) is outside the \(size.width)×\(size.height) framebuffer")
        }
        // Aim at the pixel's centre.
        return (AbsolutePointer.normalize(CGFloat(x) + 0.5, extent: CGFloat(size.width)),
                AbsolutePointer.normalize(CGFloat(y) + 0.5, extent: CGFloat(size.height)))
    }

    private static func buttons(_ a: MCPTools.Args) throws -> MouseButtons {
        switch a.string("button") ?? "left" {
        case "left": return .left
        case "right": return .right
        case "middle": return .middle
        default: throw Failure("button is left, right or middle")
        }
    }

    /// Jump (0 ms) or glide with smoothstep easing at about 60 Hz. A stopped
    /// script ends the glide wherever it got to; returns that point.
    private static func glide(_ session: Session, to: Point, durationMs: Double, buttons: MouseButtons) async -> Point {
        guard durationMs > 0, let from = session.lastPointer else {
            session.sendPointerMotion(normalizedX: to.x, normalizedY: to.y, buttons: buttons)
            // Backends drop motion within 8 ms of the last; keep the next one clear.
            await pause(16)
            return to
        }
        let steps = max(2, Int(durationMs / 16))
        var at = from
        for step in 1...steps {
            if Task.isCancelled { break }
            let t = Double(step) / Double(steps)
            let eased = t * t * (3 - 2 * t)
            at = (from.x + Int32((Double(to.x - from.x) * eased).rounded()),
                  from.y + Int32((Double(to.y - from.y) * eased).rounded()))
            session.sendPointerMotion(normalizedX: at.x, normalizedY: at.y, buttons: buttons)
            await pause(16)
        }
        return at
    }

    private static func label(_ a: MCPTools.Args, _ x: String = "x", _ y: String = "y") -> String {
        "(\(Int(a.number(x) ?? 0)),\(Int(a.number(y) ?? 0)))"
    }

    private static func move(_ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> (Value, String?) {
        let to = try point(a, "x", "y", open)
        let duration = min(max(a.number("duration_ms") ?? 0, 0), 10_000)
        _ = await glide(open.session, to: to, durationMs: duration, buttons: [])
        try Task.checkCancellation()
        return (.null, label(a) + (duration > 0 ? " over \(Int(duration)) ms" : ""))
    }

    private static func click(_ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> (Value, String?) {
        let session = open.session
        let at: Point
        if a.number("x") == nil, a.number("y") == nil {
            guard let current = session.lastPointer else { throw Failure("the pointer hasn't been placed yet; click a target") }
            at = current
        } else {
            at = try point(a, "x", "y", open)
        }
        let button = try buttons(a)
        let count = Int(min(max(a.number("count") ?? 1, 1), 3))
        // Arrive first, as a mouse would: some targets only react to a hover.
        if session.lastPointer.map({ $0 != at }) ?? true {
            session.sendPointerMotion(normalizedX: at.x, normalizedY: at.y, buttons: [])
            await pause(30)
        }
        for index in 0..<count {
            if index > 0 { try await Task.sleep(for: .milliseconds(60)) }
            session.sendPointerButtonChange(normalizedX: at.x, normalizedY: at.y, buttons: button)
            await pause(40)
            session.sendPointerButtonChange(normalizedX: at.x, normalizedY: at.y, buttons: [])
        }
        return (.null, "\(a.number("x") == nil ? "pointer" : label(a)) \(a.string("button") ?? "left")×\(count)")
    }

    private static func drag(_ a: MCPTools.Args, _ open: MCPHost.OpenSession) async throws -> (Value, String?) {
        let session = open.session
        let from = try point(a, "from_x", "from_y", open), to = try point(a, "to_x", "to_y", open)
        let button = try buttons(a)
        let duration = min(max(a.number("duration_ms") ?? 300, 0), 10_000)
        session.sendPointerMotion(normalizedX: from.x, normalizedY: from.y, buttons: [])
        await pause(30)
        session.sendPointerButtonChange(normalizedX: from.x, normalizedY: from.y, buttons: button)
        await pause(50)
        let end = await glide(session, to: to, durationMs: duration, buttons: button)
        await pause(50)
        session.sendPointerButtonChange(normalizedX: end.x, normalizedY: end.y, buttons: [])
        try Task.checkCancellation()
        return (.null, "\(label(a, "from_x", "from_y")) → \(label(a, "to_x", "to_y"))")
    }

    private static func scroll(_ a: MCPTools.Args, _ session: Session) async throws -> (Value, String?) {
        // Range-checked before Int(), which traps past Int.max.
        let rawY = a.number("dy") ?? 0, rawX = a.number("dx") ?? 0
        guard abs(rawY) <= 100, abs(rawX) <= 100 else { throw Failure("at most 100 notches per call") }
        let dy = Int(rawY), dx = Int(rawX)
        guard dy != 0 || dx != 0 else { throw Failure("pointer.scroll needs dy and/or dx, in wheel notches") }
        // One notch per report, so hosts that integrate wheel velocity see
        // every step. HID wheel reports count up as away-from-user (scroll up).
        for step in 0..<max(abs(dy), abs(dx)) {
            if step > 0 { try await Task.sleep(for: .milliseconds(20)) }
            let wheelY: Int8 = step < abs(dy) ? (dy > 0 ? -1 : 1) : 0
            let wheelX: Int8 = step < abs(dx) ? (dx > 0 ? 1 : -1) : 0
            session.sendWheelReport(wheelY: wheelY, wheelX: wheelX)
        }
        return (.null, "dy=\(dy) dx=\(dx)")
    }
}
