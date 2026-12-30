import Foundation
import Testing
@testable import CanopyMobile

@MainActor
struct MirrorScrollHoldTests {
    @Test func workRunsAtOnceWhileNothingScrolls() {
        let hold = MirrorScrollHold()
        var ran = false
        hold.run { ran = true }
        #expect(ran)
        #expect(hold.isEmpty)
    }

    @Test func workDuringAScrollRunsInOrderOnceItRests() {
        let hold = MirrorScrollHold()
        var ran: [Int] = []
        hold.scrollingChanged(to: true)
        hold.run { ran.append(1) }
        hold.run { ran.append(2) }
        #expect(ran.isEmpty)
        #expect(!hold.isEmpty)
        hold.scrollingChanged(to: false)
        #expect(ran == [1, 2])
        #expect(!hold.isScrolling)
    }

    @Test func workReleasedByWorkIsNotRunTwice() {
        let hold = MirrorScrollHold()
        var count = 0
        hold.scrollingChanged(to: true)
        hold.run { count += 1; hold.release() }
        hold.release()
        #expect(count == 1)
    }

    private func frame(_ response: [String: Any], type: String = "response") throws -> String {
        let object: [String: Any] = ["type": "from-extension", "message": ["type": type, "requestId": "r", "response": response]]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test func onlyARowsRenderAnswerMayWait() throws {
        #expect(MirrorScrollHold.canWait(frame: try frame(["type": "engine_ui_render_response"])))
        #expect(!MirrorScrollHold.canWait(frame: try frame(["type": "engine_ui_attach_response"])))
        #expect(!MirrorScrollHold.canWait(frame: "not json engine_ui_render_response"))
    }

    @Test func aTranscriptThatQuotesTheAnswersNameKeepsItsOrder() throws {
        let quoting = try frame(["type": "get_session_response", "messages": ["engine_ui_render_response"]])
        #expect(!MirrorScrollHold.canWait(frame: quoting))
        let live = #"{"type":"from-extension","message":{"type":"io_message","message":{"text":"engine_ui_render_response"}}}"#
        #expect(!MirrorScrollHold.canWait(frame: live))
    }

    @Test func onlyThumbnailsWaitAmongTheAssets() {
        #expect(MirrorScrollHold.canWait(assetPath: "img/abc"))
        #expect(!MirrorScrollHold.canWait(assetPath: "webview/index.js"))
    }
}
