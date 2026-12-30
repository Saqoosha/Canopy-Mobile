import Foundation

/// Tells the page which kinds of rows no installed mod draws, so it draws them at once.
///
/// The Mac names the kinds of rows its mods hook, and the page then asks how to draw each such row, four at a time,
/// with a placeholder ("Waiting for your plugins…") in its place until the answer. Claude Code's own built-ins hook
/// every tool call and change nothing (296 of 296 rows of one session came back as they were), so on a phone the
/// whole cost was round trips: 21 s of placeholders 25 pt tall turning into rows of 200 pt under the reader, for 121
/// rows at 300 ms a trip.
///
/// `hookedByBuiltIns` in an answer speaks for the whole kind: with a mod that draws `Edit` rows only, the answer for a
/// `Bash` row lost it too (checked on 2.1.358). So one question per kind settles every row of it. A kind an installed
/// mod draws stays named, and its rows wait as before: such a mod may be there to hide text.
///
/// The answer still comes a second after the first rows are drawn. So the last one is remembered for each Mac and
/// given to the page ahead of its rows, as the extension does with its own `engine_hooks_kept`.
struct MirrorRowHooks {
    /// The hooked names that stand for rows of the conversation; the rest (a pane, the band above the prompt) move no text.
    static let rowKinds: Set<String> = ["UserMessage", "AssistantMessage", "ToolUse", "ToolResult", "ToolGroup",
                                        "CommandOutput", "AgentRow"]

    enum Verdict {
        case deliver
        /// Keep the frame back and send these questions to the Mac first.
        case hold(questions: [[String: Any]])
        /// The frame answered a question of ours and is not for the page. `released` are the frames it was holding up.
        case answered(released: [[String: Any]])
    }

    /// Frames that name hooked kinds, in order, until every question is answered.
    private var waiting: [[String: Any]] = []
    /// The kind each open question is about, by request id.
    private var asked: [String: String] = [:]
    /// Kinds asked about since the last release, and those of them no installed mod draws.
    private var known: Set<String> = []
    private var idle: Set<String> = []

    /// The row kinds an installed mod draws, once the Mac has said so for all of them.
    private(set) var settled: [String]?

    var isWaiting: Bool { !waiting.isEmpty }

    /// One frame on its way to the page. `channelId` is the page's own channel, for a frame that names none.
    mutating func admit(_ frame: [String: Any], channelId: String?) -> Verdict {
        guard let message = frame["message"] as? [String: Any] else { return .deliver }
        if message["type"] as? String == "response", let requestId = message["requestId"] as? String,
           let kind = asked.removeValue(forKey: requestId) {
            if Self.leavesRowsAlone(message["response"] as? [String: Any]) { idle.insert(kind) }
            guard asked.isEmpty else { return .answered(released: []) }
            let drawn = known.subtracting(idle).sorted()
            let released = release()
            settled = drawn
            return .answered(released: released)
        }
        guard let kinds = Self.names(in: message)?.filter(Self.rowKinds.contains) else { return .deliver }
        if kinds.isEmpty, waiting.isEmpty { settled = [] }
        // `engine_hooks_kept` belongs to no channel and carries an empty one.
        let own = (message["channelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard !kinds.isEmpty, let channel = own ?? channelId else { return .deliver }
        waiting.append(frame)
        return .hold(questions: kinds.filter { known.insert($0).inserted }.map { question(about: $0, on: channel) })
    }

    /// Lets everything go. A kind without an answer stays named, so its rows wait for the Mac as they always did.
    mutating func release() -> [[String: Any]] {
        let released = waiting.map(withoutIdleKinds)
        self = MirrorRowHooks()
        return released
    }

    private mutating func question(about kind: String, on channel: String) -> [String: Any] {
        let id = "canopy-rows-\(UUID().uuidString)"
        asked[id] = kind
        return ["type": "request", "requestId": id, "channelId": channel,
                "request": ["type": "engine_ui_render", "component": kind, "instanceId": id, "props": [String: Any]()] as [String: Any]]
    }

    private static func leavesRowsAlone(_ answer: [String: Any]?) -> Bool {
        guard let answer, answer["type"] as? String == "engine_ui_render_response" else { return false }
        return answer["hooked"] as? Bool == false
            || (answer["hookedByBuiltIns"] as? Bool == true && answer["rewritten"] as? Bool != true)
    }

    /// The frame that gives a page the remembered names before it draws a row.
    static func remembered(_ names: [String]) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "request", "channelId": "", "requestId": "canopy-rows-\(UUID().uuidString)",
                     "request": ["type": "engine_hooks_kept", "word": names] as [String: Any]] as [String: Any]]
    }

    /// Where a message carries the hooked names: the page's own question answered, the Mac's word that they changed,
    /// or the names the extension kept from an earlier session.
    private static func place(of message: [String: Any]) -> (body: String, names: String)? {
        let body = message["type"] as? String == "response" ? "response" : "request"
        switch (message[body] as? [String: Any])?["type"] as? String {
        case "engine_ui_state_response", "engine_surface_state": return (body, "hooked")
        case "engine_hooks_kept": return (body, "word")
        default: return nil
        }
    }

    private static func names(in message: [String: Any]) -> [String]? {
        place(of: message).flatMap { (message[$0.body] as? [String: Any])?[$0.names] as? [String] }
    }

    private func withoutIdleKinds(_ frame: [String: Any]) -> [String: Any] {
        guard !idle.isEmpty, var message = frame["message"] as? [String: Any], let place = Self.place(of: message),
              var body = message[place.body] as? [String: Any], let names = body[place.names] as? [String]
        else { return frame }
        body[place.names] = names.filter { !idle.contains($0) }
        message[place.body] = body
        var frame = frame
        frame["message"] = message
        return frame
    }
}

/// The last settled answer of each Mac, kept across launches.
enum MirrorRowHooksMemory {
    private static let key = "mirrorRowHooks"

    static func names(for address: String, in defaults: UserDefaults = .standard) -> [String]? {
        (defaults.dictionary(forKey: key) as? [String: [String]])?[address]
    }

    static func remember(_ names: [String], for address: String, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
        guard all[address] != names else { return }
        all[address] = names
        defaults.set(all, forKey: key)
    }
}
