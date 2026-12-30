import Foundation
import Testing
@testable import CanopyMobile

struct MirrorRowHooksTests {
    private func frame(_ message: [String: Any]) -> [String: Any] { ["type": "from-extension", "message": message] }

    /// The page's own question answered.
    private func state(_ hooked: [String]) -> [String: Any] {
        frame(["type": "response", "requestId": "page-1",
               "response": ["type": "engine_ui_state_response", "available": true, "hooked": hooked] as [String: Any]])
    }

    /// The Mac's word that the names changed.
    private func push(_ hooked: [String]?) -> [String: Any] {
        var request: [String: Any] = ["type": "engine_surface_state", "available": hooked != nil]
        request["hooked"] = hooked
        return frame(["type": "request", "requestId": "mac-1", "channelId": "own", "request": request])
    }

    /// What the extension kept from an earlier session, with the empty channel it really has.
    private func kept(_ word: [String]) -> [String: Any] {
        frame(["type": "request", "requestId": "mac-2", "channelId": "", "request": ["type": "engine_hooks_kept", "word": word] as [String: Any]])
    }

    private func answer(_ id: String?, _ flags: [String: Any], type: String = "engine_ui_render_response", seq: Int = 0) -> [String: Any] {
        var frame = frame(["type": "response", "requestId": id ?? "", "response": flags.merging(["type": type]) { $1 }])
        frame["seq"] = seq
        return frame
    }

    private let builtIns: [String: Any] = ["hooked": true, "hookedByBuiltIns": true, "rewritten": false]
    private let installed: [String: Any] = ["hooked": true, "rewritten": false]

    private func names(_ frame: [String: Any]?) -> [String]? {
        let message = frame?["message"] as? [String: Any]
        let body = (message?["response"] ?? message?["request"]) as? [String: Any]
        return (body?["hooked"] ?? body?["word"]) as? [String]
    }

    /// The questions a frame raised, as kind → request id.
    private func questions(_ verdict: MirrorRowHooks.Verdict, on channel: String = "page") throws -> [String: String] {
        guard case .hold(let questions) = verdict else { Issue.record("not held: \(verdict)"); return [:] }
        return Dictionary(uniqueKeysWithValues: try questions.map {
            let request = try #require($0["request"] as? [String: Any])
            #expect(request["type"] as? String == "engine_ui_render")
            #expect(request["instanceId"] is String && request["props"] is [String: Any])
            #expect($0["channelId"] as? String == channel)
            return (try #require(request["component"] as? String), try #require($0["requestId"] as? String))
        })
    }

    private func released(_ verdict: MirrorRowHooks.Verdict) throws -> (frames: [[String: Any]], settled: [String]?, failed: [String]) {
        guard case .release(let frames, let settled, let failed) = verdict else {
            Issue.record("not released: \(verdict)")
            return ([], nil, [])
        }
        return (frames, settled, failed)
    }

    private func isConsumed(_ verdict: MirrorRowHooks.Verdict) -> Bool {
        if case .consumed = verdict { true } else { false }
    }

    @Test func rowsOnlyBuiltInsHookAreNotNamedToThePage() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["Pane", "ToolUse", "ToolGroup"]), channelId: "page"))
        #expect(Set(asked.keys) == ["ToolUse", "ToolGroup"])
        #expect(isConsumed(hooks.admit(answer(asked["ToolUse"], builtIns), channelId: "page")))
        #expect(hooks.isWaiting)
        let end = try released(hooks.admit(answer(asked["ToolGroup"], builtIns), channelId: "page"))
        #expect(end.frames.count == 1)
        #expect(names(end.frames.first) == ["Pane"])
        #expect(end.settled == ["Pane"])
        #expect(!hooks.isWaiting)
    }

    /// Such a mod may be there to hide text, so its rows still wait for it.
    @Test func rowsAnInstalledModDrawsStayNamed() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["ToolUse", "ToolGroup"]), channelId: "page"))
        _ = hooks.admit(answer(asked["ToolUse"], installed), channelId: "page")
        let end = try released(hooks.admit(answer(asked["ToolGroup"], builtIns), channelId: "page"))
        #expect(names(end.frames.first) == ["ToolUse"])
        #expect(end.settled == ["ToolUse"])
    }

    @Test func aBuiltInThatRewritesRowsStaysNamedAndAKindNothingHooksDoesNot() throws {
        for (flags, left) in [(["hooked": true, "hookedByBuiltIns": true, "rewritten": true], ["ToolUse"]),
                              (["hooked": false], [])] as [([String: Any], [String])] {
            var hooks = MirrorRowHooks()
            let asked = try questions(hooks.admit(state(["ToolUse"]), channelId: "page"))
            #expect(names(try released(hooks.admit(answer(asked["ToolUse"], flags), channelId: "page")).frames.first) == left)
        }
    }

    /// Flags on anything but a real answer prove nothing, and there is nothing to remember.
    @Test func anErrorOrAnUnsentAnswerLeavesTheKindNamed() throws {
        for type in ["error", "engine_ui_render_unsent_response"] {
            var hooks = MirrorRowHooks()
            let asked = try questions(hooks.admit(state(["ToolUse"]), channelId: "page"))
            let end = try released(hooks.admit(answer(asked["ToolUse"], builtIns, type: type), channelId: "page"))
            #expect(names(end.frames.first) == ["ToolUse"])
            #expect(end.settled == nil)
            #expect(end.failed == ["ToolUse"])
        }
    }

    /// The kept names belong to no channel. They name the built-ins' kinds too and would hold the rows again, but they
    /// can be old, so they are not what to remember.
    @Test func theKeptNamesAreClearedOnThePagesChannelButNotRemembered() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(kept(["ToolUse", "Pane"]), channelId: "page"))
        let end = try released(hooks.admit(answer(asked["ToolUse"], builtIns), channelId: "page"))
        #expect(names(end.frames.first) == ["Pane"])
        #expect(end.settled == nil)
        #expect(end.failed.isEmpty)
    }

    @Test func aFrameWithAChannelIsAskedAboutThere() throws {
        var hooks = MirrorRowHooks()
        #expect(try questions(hooks.admit(push(["ToolUse"]), channelId: "page"), on: "own").count == 1)
    }

    @Test func everyKindOfRowIsAskedAbout() throws {
        var hooks = MirrorRowHooks()
        let all = ["UserMessage", "AssistantMessage", "ToolUse", "ToolResult", "ToolGroup", "CommandOutput", "AgentRow"]
        #expect(try questions(hooks.admit(state(all), channelId: "page")).keys.sorted() == all.sorted())
    }

    /// A newer frame delivered past a held one would be undone by it.
    @Test func aNewerFrameWaitsBehindAHeldOneAndIsTheOneRemembered() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["ToolUse", "UserMessage"]), channelId: "page"))
        #expect(try questions(hooks.admit(push(["ToolUse", "Pane"]), channelId: "page"), on: "own").isEmpty)
        #expect(try questions(hooks.admit(push(nil), channelId: "page"), on: "own").isEmpty)
        _ = hooks.admit(answer(asked["ToolUse"], builtIns), channelId: "page")
        let end = try released(hooks.admit(answer(asked["UserMessage"], installed), channelId: "page"))
        #expect(end.frames.map(names) == [["UserMessage"], ["Pane"], nil])
        #expect(end.settled == ["Pane"])
    }

    /// The page may not have named its channel yet; the frame waits all the same, and a kind it adds stays named.
    @Test func aFrameWithNoChannelStillWaitsBehindAHeldOne() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(push(["ToolUse"]), channelId: nil), on: "own")
        #expect(try questions(hooks.admit(state([]), channelId: nil)).isEmpty)
        #expect(try questions(hooks.admit(state(["ToolUse", "AgentRow"]), channelId: nil)).isEmpty)
        let end = try released(hooks.admit(answer(asked["ToolUse"], builtIns), channelId: nil))
        #expect(end.frames.map(names) == [[], [], ["AgentRow"]])
    }

    @Test func anAnswerAfterTheReleaseIsSwallowedAndTheNextFrameAsksAgain() throws {
        var hooks = MirrorRowHooks()
        let asked = try questions(hooks.admit(state(["ToolUse"]), channelId: "page"))
        #expect(hooks.release().map(names) == [["ToolUse"]])
        #expect(isConsumed(hooks.admit(answer(asked["ToolUse"], builtIns), channelId: "page")))
        #expect(try questions(hooks.admit(state(["ToolUse"]), channelId: "page")).count == 1)
    }

    @Test func framesWithNothingToAskPassThrough() throws {
        var hooks = MirrorRowHooks()
        let end = try released(hooks.admit(state(["Pane", "AbovePrompt"]), channelId: "page"))
        #expect(end.frames.map(names) == [["Pane", "AbovePrompt"]])
        #expect(end.settled == ["Pane", "AbovePrompt"])
        for other in [push(nil), kept([]), frame(["type": "io_message"])] {
            guard case .deliver = hooks.admit(other, channelId: "page") else { Issue.record("not delivered: \(other)"); continue }
        }
        // Before the page has a channel there is nowhere to ask.
        guard case .deliver = hooks.admit(state(["ToolUse"]), channelId: nil) else { Issue.record("held without a channel"); return }
    }
}

/// The gate as `MirrorLink` drives it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
final class MirrorRowHooksLinkTests {
    private let suite = "MirrorRowHooksTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private var frames: [String] = []

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private let init1 = #"{"type":"from-extension","message":{"type":"response","requestId":"i","response":{"type":"init_response","state":{"defaultCwd":"/a","settings":{"enabledPlugins":{"p":true}}}}}}"#
    private let names = #"{"type":"from-extension","seq":6,"message":{"type":"response","requestId":"page-1","response":{"type":"engine_ui_state_response","available":true,"hooked":["ToolUse","Pane"]}}}"#

    private func link(resumed: Bool = false, limit: Duration = .seconds(30)) -> MirrorLink {
        let point = MirrorResumePoint(epoch: "e", seq: 5, channelId: "page")
        let link = MirrorLink(host: "127.0.0.1", port: 1, sessionId: "s", token: "t", resumeFrom: resumed ? point : nil,
                              rowHooksLimit: limit, defaults: defaults)
        link.handleLine(Data(#"{"type":"attach_ok","html":"<p>","sessionId":"s","epoch":"e","seq":5,"resumed":\#(resumed)}"#.utf8))
        frames = []
        link.onFrame = { [unowned self] in frames.append($0) }
        link.send(["type": "launch_claude", "channelId": "page"])
        link.send(["type": "request", "requestId": "page-1", "request": ["type": "engine_ui_state"]])
        return link
    }

    private func feed(_ link: MirrorLink, _ line: String) { link.handleLine(Data(line.utf8)) }

    private func answer(_ link: MirrorLink, seq: Int = 9) throws {
        let id = try #require(link.rowHooks.asked.keys.first)
        feed(link, #"{"type":"from-extension","seq":\#(seq),"message":{"type":"response","requestId":"\#(id)","response":{"type":"engine_ui_render_response","hooked":true,"hookedByBuiltIns":true,"rewritten":false}}}"#)
    }

    @Test func thePageGetsOnlyTheClearedNamesAndItsRequestIsSettled() throws {
        let link = link()
        feed(link, names)
        #expect(frames.isEmpty)
        // The question is the link's own, so the page is not waiting on it.
        #expect(link.tracker.pendingRequests == ["page-1"])
        try answer(link)
        #expect(frames.count == 1)
        #expect(frames.first?.contains("Pane") == true && frames.first?.contains("ToolUse") == false)
        #expect(link.tracker.pendingRequests.isEmpty)
        #expect(link.tracker.seq == 9)
    }

    @Test func aPageCannotResumeWhileItsFramesAreHeld() throws {
        let link = link(resumed: true)
        feed(link, #"{"type":"from-extension","message":{"type":"response","requestId":"page-1","response":{}}}"#)
        #expect(link.resumePoint != nil)
        feed(link, #"{"type":"from-extension","seq":7,"message":{"type":"request","requestId":"m","channelId":"page","request":{"type":"engine_surface_state","available":true,"hooked":["ToolUse"]}}}"#)
        #expect(link.resumePoint == nil)
        try answer(link)
        #expect(link.resumePoint?.seq == 9)
    }

    @Test func aMacThatNeverAnswersHoldsEachRoundOnlyToTheLimit() async throws {
        let link = link(limit: .milliseconds(50))
        for round in 1...2 {
            feed(link, names)
            while frames.count < round { try await Task.sleep(for: .milliseconds(10)) }
            #expect(frames.last?.contains("ToolUse") == true)
            #expect(!link.rowHooks.isWaiting)
        }
    }

    @Test func aClosedLinkGivesThePageNothingMore() async throws {
        let link = link(limit: .milliseconds(50))
        feed(link, names)
        link.close()
        try await Task.sleep(for: .milliseconds(300))
        #expect(frames.isEmpty)
    }

    @Test func theSettledNamesComeAheadOfTheNextPagesFirstFrame() throws {
        let first = link()
        feed(first, init1)
        feed(first, names)
        try answer(first)

        let next = link()
        feed(next, init1)
        #expect(frames.count == 2)
        #expect(frames.first?.contains("engine_hooks_kept") == true)
        #expect(frames.first?.contains("Pane") == true && frames.first?.contains("ToolUse") == false)
        feed(next, #"{"type":"from-extension","message":{"type":"io_message","n":1}}"#)
        #expect(frames.count == 3)
    }

    /// A mod that hides text may have come with the change, so the rows wait for the Mac's word again.
    @Test func otherPluginsOrAnotherFolderStartWithNothingRemembered() throws {
        let first = link()
        feed(first, init1)
        feed(first, names)
        try answer(first)
        for change in [init1.replacingOccurrences(of: #""p":true"#, with: #""p":true,"q":true"#),
                       init1.replacingOccurrences(of: "/a", with: "/b")] {
            let next = link()
            feed(next, change)
            #expect(frames.count == 1)
            #expect(frames.first?.contains("engine_hooks_kept") == false)
        }
    }

    /// An older session on the same Mac keeps receiving frames, and must not put its answer back over a newer one.
    @Test func onlyANewAnswerIsRemembered() throws {
        let link = link()
        feed(link, init1)
        feed(link, names)
        try answer(link)
        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(init1.utf8)) as? [String: Any])
        let place = try #require(MirrorRowHooksMemory.Place(address: "127.0.0.1:1", extensionVersion: nil, frame: decoded))
        #expect(MirrorRowHooksMemory.names(at: place, in: defaults) == ["Pane"])
        MirrorRowHooksMemory.remember(["ToolUse"], at: place, in: defaults)
        feed(link, #"{"type":"from-extension","message":{"type":"io_message","n":1}}"#)
        #expect(MirrorRowHooksMemory.names(at: place, in: defaults) == ["ToolUse"])
    }
}
