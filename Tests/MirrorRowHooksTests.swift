import Foundation
import Testing
@testable import CanopyMobile

struct MirrorRowHooksTests {
    private func state(_ hooked: [String]) -> [String: Any] {
        ["type": "from-extension", "message": ["type": "response", "requestId": "page-1",
                                               "response": ["type": "engine_ui_state_response", "available": true, "hooked": hooked] as [String: Any]] as [String: Any]]
    }

    private func push(_ hooked: [String]) -> [String: Any] {
        ["type": "from-extension", "message": ["type": "request", "requestId": "mac-1", "channelId": "c",
                                               "request": ["type": "engine_surface_state", "available": true, "hooked": hooked] as [String: Any]] as [String: Any]]
    }

    private func answer(_ id: String, _ flags: [String: Any], type: String = "engine_ui_render_response") -> [String: Any] {
        ["type": "from-extension", "message": ["type": "response", "requestId": id,
                                               "response": flags.merging(["type": type]) { $1 }] as [String: Any]]
    }

    private let builtIns: [String: Any] = ["hooked": true, "hookedByBuiltIns": true, "rewritten": false]

    private func hooked(_ frame: [String: Any]?) -> [String]? {
        let message = frame?["message"] as? [String: Any]
        let body = (message?["response"] ?? message?["request"]) as? [String: Any]
        return body?["hooked"] as? [String]
    }

    /// The questions a frame raised, as kind → request id.
    private func questions(_ verdict: MirrorRowHooks.Verdict) throws -> [String: String] {
        guard case .hold(let questions) = verdict else { Issue.record("not held: \(verdict)"); return [:] }
        return Dictionary(uniqueKeysWithValues: try questions.map {
            let request = try #require($0["request"] as? [String: Any])
            #expect(request["type"] as? String == "engine_ui_render")
            #expect($0["channelId"] as? String == "c")
            return (try #require(request["component"] as? String), try #require($0["requestId"] as? String))
        })
    }

    private func released(_ verdict: MirrorRowHooks.Verdict) -> [[String: Any]]? {
        guard case .answered(let frames) = verdict else { return nil }
        return frames
    }

    @Test func rowsOnlyBuiltInsHookAreNotNamedToThePage() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["Pane", "ToolUse", "ToolGroup"]), channelId: "c"))
        #expect(Set(asked.keys) == ["ToolUse", "ToolGroup"])
        #expect(released(hooks.admit(answer(asked["ToolUse"]!, builtIns), channelId: "c"))?.isEmpty == true)
        #expect(hooks.isWaiting)
        let frames = released(hooks.admit(answer(asked["ToolGroup"]!, builtIns), channelId: "c"))
        #expect(frames?.count == 1)
        #expect(hooked(frames?.first) == ["Pane"])
        #expect(!hooks.isWaiting)
        #expect(hooks.settled == [])
    }

    /// Such a mod may be there to hide text, so its rows still wait for it.
    @Test func rowsAnInstalledModDrawsStayNamed() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["ToolUse", "ToolGroup"]), channelId: "c"))
        _ = hooks.admit(answer(asked["ToolUse"]!, ["hooked": true, "rewritten": false]), channelId: "c")
        let frames = released(hooks.admit(answer(asked["ToolGroup"]!, builtIns), channelId: "c"))
        #expect(hooked(frames?.first) == ["ToolUse"])
        #expect(hooks.settled == ["ToolUse"])
    }

    /// What the extension kept from an earlier session names the built-ins' kinds too, and would hold the rows again.
    @Test func theKeptNamesAreClearedTheSameWay() throws {
        var hooks = MirrorRowHooks()
        let kept = MirrorRowHooks.remembered(["ToolUse", "Pane"])
        let asked = try questions(hooks.admit(kept, channelId: "c"))
        let frame = released(hooks.admit(answer(asked["ToolUse"]!, builtIns), channelId: "c"))?.first
        #expect(((frame?["message"] as? [String: Any])?["request"] as? [String: Any])?["word"] as? [String] == ["Pane"])
    }

    @Test func aBuiltInThatRewritesRowsStaysNamed() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["ToolUse"]), channelId: "c"))
        let rewriting: [String: Any] = ["hooked": true, "hookedByBuiltIns": true, "rewritten": true]
        #expect(hooked(released(hooks.admit(answer(asked["ToolUse"]!, rewriting), channelId: "c"))?.first) == ["ToolUse"])
    }

    @Test func anErrorOrAnUnsentAnswerLeavesTheKindNamed() throws {
        for type in ["error", "engine_ui_render_unsent_response"] {
            var hooks = MirrorRowHooks()
            let asked = try questions(hooks.admit(state(["ToolUse"]), channelId: "c"))
            #expect(hooked(released(hooks.admit(answer(asked["ToolUse"]!, [:], type: type), channelId: "c"))?.first) == ["ToolUse"])
        }
    }

    /// The Mac pushes the names and answers the page's own question within the same moment.
    @Test func framesThatWaitTogetherAskOnceAndKeepTheirOrder() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(push(["ToolUse"]), channelId: nil))
        #expect(try questions(hooks.admit(state(["ToolUse", "UserMessage"]), channelId: "c")).keys.sorted() == ["UserMessage"])
        #expect(asked.count == 1)
        let left = hooks.release()
        #expect(left.count == 2)
        #expect(hooked(left.first) == ["ToolUse"])
        #expect(hooked(left.last) == ["ToolUse", "UserMessage"])
        // Nobody answered, so there is nothing to remember.
        #expect(hooks.settled == nil)
    }

    @Test func theLastAnswerIsRememberedForEachMac() throws {
        let suite = "MirrorRowHooksTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(MirrorRowHooksMemory.names(for: "a:1", in: defaults) == nil)
        MirrorRowHooksMemory.remember([], for: "a:1", in: defaults)
        MirrorRowHooksMemory.remember(["ToolUse"], for: "b:1", in: defaults)
        #expect(MirrorRowHooksMemory.names(for: "a:1", in: defaults) == [])
        #expect(MirrorRowHooksMemory.names(for: "b:1", in: defaults) == ["ToolUse"])
    }

    @Test func framesWithNothingToAskPassThrough() {
        var hooks = MirrorRowHooks()
        for frame in [state(["Pane", "AbovePrompt"]), state([]), ["type": "from-extension", "message": ["type": "io_message"]]] {
            guard case .deliver = hooks.admit(frame, channelId: "c") else { Issue.record("held \(frame)"); continue }
        }
        if case .hold = hooks.admit(state(["ToolUse"]), channelId: nil) { Issue.record("held without a channel") }
    }

    // MARK: As the link drives it

    /// The page is built after the attach is answered, so the link has nobody to give the names to at that point.
    @MainActor
    @Test func theRememberedNamesComeAheadOfThePagesFirstFrame() throws {
        let host = "row-hooks-test"
        MirrorRowHooksMemory.remember(["AssistantMessage"], for: MirrorLink.address(host: host, port: 1))
        let link = MirrorLink(host: host, port: 1, sessionId: "s", token: "t")
        link.handleLine(Data(#"{"type":"attach_ok","html":"<p>","sessionId":"s","epoch":"e","seq":5}"#.utf8))
        var frames: [String] = []
        link.onFrame = { frames.append($0) }
        link.handleLine(Data(#"{"type":"from-extension","message":{"type":"io_message","n":1}}"#.utf8))
        link.handleLine(Data(#"{"type":"from-extension","message":{"type":"io_message","n":2}}"#.utf8))
        #expect(frames.count == 3)
        #expect(frames.first?.contains("engine_hooks_kept") == true)
        #expect(frames.first?.contains("AssistantMessage") == true)
    }

    @MainActor
    @Test func thePageNeverSeesTheQuestionAndCanResumeOnceItIsSettled() throws {
        let link = MirrorLink(host: "127.0.0.1", port: 1, sessionId: "s", token: "t")
        var frames: [String] = []
        link.onFrame = { frames.append($0) }
        link.handleLine(Data(#"{"type":"attach_ok","html":"<p>","sessionId":"s","epoch":"e","seq":5}"#.utf8))
        link.send(["type": "launch_claude", "channelId": "c"])
        link.handleLine(Data(#"{"type":"from-extension","message":{"type":"response","requestId":"r","response":{"type":"get_session_response","messages":[]}}}"#.utf8))
        #expect(frames.count == 1)
        link.handleLine(try JSONSerialization.data(withJSONObject: push(["ToolUse"])))
        #expect(frames.count == 1)
        #expect(link.resumePoint == nil)
        link.handleLine(Data(#"{"type":"from-extension","message":{"type":"io_message","n":1}}"#.utf8))
        #expect(frames.count == 2)
    }
}
