import CryptoKit
import Foundation

/// Tells the page which kinds of rows no installed mod draws, so it draws them at once.
///
/// The Mac names the kinds of rows its mods hook, and the page then asks how to draw each such row, a few at a time,
/// with a placeholder ("Waiting for your plugins…") in its place until the answer. Claude Code's own built-ins hook
/// every tool call and change nothing, so on a slow link each row was a placeholder for a round trip and then grew
/// under the reader. The measurements are in AGENTS.md.
///
/// `hookedByBuiltIns` in an answer speaks for the whole kind: with a mod that draws `Edit` rows only, the answer for a
/// `Bash` row lost it too (checked on 2.1.358). So one question per kind settles every row of it. A kind an installed
/// mod draws stays named, and its rows wait as before: such a mod may be there to hide text.
struct MirrorRowHooks {
    /// The hooked names that are rows of the conversation.
    static let rowKinds: Set<String> = ["UserMessage", "AssistantMessage", "ToolUse", "ToolResult", "ToolGroup",
                                        "CommandOutput", "AgentRow"]
    private static let idPrefix = "canopy-rows-"

    enum Verdict {
        case deliver
        /// Keep the frame back and send these questions to the Mac first.
        case hold(questions: [[String: Any]])
        /// The frame answered a question of ours and is not for the page.
        case consumed
        /// Give the page these instead. `settled` is what to remember: the names now in force, once the Mac has
        /// answered for all of them. `failed` are the kinds it gave no real answer for.
        case release([[String: Any]], settled: [String]?, failed: [String])
    }

    /// Frames about the hooked names, in order, until every question is answered.
    private var waiting: [[String: Any]] = []
    /// The kind each open question is about, by request id.
    private(set) var asked: [String: String] = [:]
    /// Kinds asked about since the last release, those of them no installed mod draws, and those without a real answer.
    private var known: Set<String> = []
    private var idle: Set<String> = []
    private var failed: [String] = []

    var isWaiting: Bool { !waiting.isEmpty }

    /// One frame on its way to the page. `channelId` is the page's own channel, for a frame that names none.
    mutating func admit(_ frame: [String: Any], channelId: String?) -> Verdict {
        guard let message = frame["message"] as? [String: Any] else { return .deliver }
        if message["type"] as? String == "response", let requestId = message["requestId"] as? String,
           requestId.hasPrefix(Self.idPrefix) {
            return answered(requestId, message["response"] as? [String: Any])
        }
        guard let place = Self.place(of: message) else { return .deliver }
        let names = (message[place.body] as? [String: Any])?[place.names] as? [String]
        let kinds = names?.filter(Self.rowKinds.contains) ?? []
        // `engine_hooks_kept` belongs to no channel and carries an empty one.
        let channel = (message["channelId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? channelId
        guard isWaiting || (!kinds.isEmpty && channel != nil) else {
            return kinds.isEmpty && place.isLive && names != nil ? .release([frame], settled: names, failed: []) : .deliver
        }
        // Behind an older one even with nothing to ask, or the older one would land on top of it.
        waiting.append(frame)
        guard let channel else { return .hold(questions: []) }
        return .hold(questions: kinds.filter { known.insert($0).inserted }.map { question(about: $0, on: channel) })
    }

    /// Lets everything go. A kind without an answer stays named, so its rows wait for the Mac as they always did.
    mutating func release() -> [[String: Any]] {
        let released = waiting.map(withoutIdleKinds)
        self = MirrorRowHooks()
        return released
    }

    private mutating func answered(_ requestId: String, _ answer: [String: Any]?) -> Verdict {
        // One that comes after `release` has nothing left to settle.
        guard let kind = asked.removeValue(forKey: requestId) else { return .consumed }
        if answer?["type"] as? String != "engine_ui_render_response" {
            failed.append(kind)
        } else if answer?["hooked"] as? Bool == false
            || (answer?["hookedByBuiltIns"] as? Bool == true && answer?["rewritten"] as? Bool != true) {
            idle.insert(kind)
        }
        guard asked.isEmpty else { return .consumed }
        let failed = failed
        let released = release()
        return .release(released, settled: failed.isEmpty ? Self.latestNames(in: released) : nil, failed: failed)
    }

    private mutating func question(about kind: String, on channel: String) -> [String: Any] {
        let id = Self.idPrefix + UUID().uuidString
        asked[id] = kind
        return ["type": "request", "requestId": id, "channelId": channel,
                "request": ["type": "engine_ui_render", "component": kind, "instanceId": id, "props": [String: Any]()] as [String: Any]]
    }

    /// The frame that gives a page the remembered names before it draws a row.
    static func remembered(_ names: [String]) -> [String: Any] {
        ["type": "from-extension",
         "message": ["type": "request", "channelId": "", "requestId": idPrefix + UUID().uuidString,
                     "request": ["type": "engine_hooks_kept", "word": names] as [String: Any]] as [String: Any]]
    }

    /// Where a message carries the hooked names: the page's own question answered, the Mac's word that they changed,
    /// or the names the extension kept from an earlier session, which are not live.
    private static func place(of message: [String: Any]) -> (body: String, names: String, isLive: Bool)? {
        let body = message["type"] as? String == "response" ? "response" : "request"
        switch (message[body] as? [String: Any])?["type"] as? String {
        case "engine_ui_state_response", "engine_surface_state": return (body, "hooked", true)
        case "engine_hooks_kept": return (body, "word", false)
        default: return nil
        }
    }

    private static func latestNames(in frames: [[String: Any]]) -> [String]? {
        frames.reversed().lazy.compactMap { frame -> [String]? in
            guard let message = frame["message"] as? [String: Any], let place = place(of: message), place.isLive
            else { return nil }
            return (message[place.body] as? [String: Any])?[place.names] as? [String]
        }.first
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

/// The names last settled in each folder of each Mac, kept across launches, so a page can draw its first rows without
/// waiting. The extension keeps its own `engine_hooks_kept` the same way: per workspace, and dropped when the plugin
/// settings change, since a new mod may be there to hide text.
enum MirrorRowHooksMemory {
    private static let key = "mirrorRowHooks"

    /// A folder on a Mac, with the plugins it had. Read from the answer to the page's `init`, which comes before any row.
    struct Place: Equatable {
        let folder: String
        let plugins: String

        init?(address: String, extensionVersion: String?, frame: [String: Any]) {
            guard let response = (frame["message"] as? [String: Any])?["response"] as? [String: Any],
                  response["type"] as? String == "init_response",
                  let state = response["state"] as? [String: Any], let cwd = state["defaultCwd"] as? String,
                  let settings = state["settings"] as? [String: Any]
            else { return nil }
            let picture: [String: Any] = [
                "extension": extensionVersion ?? "",
                "enabled": settings["enabledPlugins"] ?? [String: Any](),
                "dirs": (settings["env"] as? [String: Any])?["CLAUDE_CODE_PLUGIN_DIRS"] ?? "",
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: picture, options: .sortedKeys) else { return nil }
            folder = "\(address) \(cwd)"
            plugins = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func names(at place: Place, in defaults: UserDefaults = .standard) -> [String]? {
        guard let entry = defaults.dictionary(forKey: key)?[place.folder] as? [String: Any],
              entry["plugins"] as? String == place.plugins else { return nil }
        return entry["names"] as? [String]
    }

    static func remember(_ names: [String], at place: Place, in defaults: UserDefaults = .standard) {
        guard self.names(at: place, in: defaults) != names else { return }
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[place.folder] = ["plugins": place.plugins, "names": names] as [String: Any]
        defaults.set(all, forKey: key)
    }
}
