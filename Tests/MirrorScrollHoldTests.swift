import Foundation
import Testing
import WebKit
@testable import CanopyMobile

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MirrorScrollHoldTests {
    @Test func workRunsAtOnceWhileNothingScrolls() {
        let hold = MirrorScrollHold()
        var ran = false
        hold.run(isFrame: true) { ran = true }
        #expect(ran)
        #expect(!hold.holdsFrames)
    }

    @Test func workDuringAScrollRunsInOrderOnceItRests() {
        let hold = MirrorScrollHold()
        var ran: [Int] = []
        hold.scrollingChanged(to: true)
        hold.run { ran.append(1) }
        hold.run { ran.append(2) }
        #expect(ran.isEmpty)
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

    /// A thumbnail alone must not cost the page its resume.
    @Test func onlyFramesCountAsHeldFrames() {
        let hold = MirrorScrollHold()
        hold.scrollingChanged(to: true)
        hold.run {}
        #expect(!hold.holdsFrames)
        hold.run(isFrame: true) {}
        #expect(hold.holdsFrames)
        hold.release()
        #expect(!hold.holdsFrames)
    }

    @Test func aScrollThatNeverReportsRestIsReleasedAtTheLimit() async {
        let hold = MirrorScrollHold(limit: .milliseconds(50))
        hold.scrollingChanged(to: true)
        await withCheckedContinuation { released in hold.run { released.resume() } }
        #expect(!hold.isScrolling)
    }

    @Test func aNewTouchGetsTheWholeLimit() async throws {
        let hold = MirrorScrollHold(limit: .seconds(2))
        hold.scrollingChanged(to: true)
        try await Task.sleep(for: .milliseconds(1200))
        hold.scrollingChanged(to: true)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(hold.isScrolling)
    }

    @Test func heldWorkIsNotKeptLongerByAnotherTouch() async throws {
        let hold = MirrorScrollHold(limit: .seconds(1))
        var ran = false
        hold.scrollingChanged(to: true)
        hold.run { ran = true }
        try await Task.sleep(for: .milliseconds(700))
        hold.scrollingChanged(to: true)
        try await Task.sleep(for: .milliseconds(600))
        #expect(ran)
    }

    private func frame(_ response: [String: Any], type: String = "response") throws -> String {
        let object: [String: Any] = ["type": "from-extension", "message": ["type": type, "requestId": "r", "response": response]]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test func onlyARowsRenderAnswerMayWait() throws {
        #expect(MirrorScrollHold.canWait(frame: try frame(["type": "engine_ui_render_response"])))
        #expect(!MirrorScrollHold.canWait(frame: try frame(["type": "engine_ui_render_response"], type: "request")))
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

    // MARK: In a page from the pool, whose script and handler are the ones a live page has

    private func pooledPage() async -> (webView: WKWebView, coordinator: MirrorWebView.Coordinator, link: MirrorLink) {
        let prepared = MirrorWebViewPool.take()
        // A pooled webview has no size yet, and WebKit slows the timers of a page that shows nothing.
        prepared.webView.frame = CGRect(x: 0, y: 0, width: 390, height: 400)
        let link = MirrorLink(host: "127.0.0.1", port: 9, sessionId: "s", token: "t")
        let coordinator = MirrorWebView.Coordinator(link: link, pageIsReady: true)
        prepared.proxy.target = coordinator
        MirrorWebView.connect(link, to: prepared.webView, coordinator: coordinator)
        await PageLoad.html("""
            <!doctype html><body style='margin:0'><div id=s style='height:200px;overflow-y:auto'><div style='height:2000px'></div></div>
            """, in: prepared.webView)
        return (prepared.webView, coordinator, link)
    }

    private func dispatch(_ js: String, in webView: WKWebView) async throws {
        _ = try await webView.evaluateJavaScript("(()=>{const fire=(t,e=s)=>e.dispatchEvent(new Event(t,{bubbles:true}));\(js)})();0")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aFingerHoldsRowAnswersUntilThePageRests() async throws {
        let (webView, coordinator, link) = await pooledPage()
        try await dispatch("fire('touchmove')", in: webView)
        try await waitUntil { coordinator.hold.isScrolling }
        link.onFrame?(try frame(["type": "engine_ui_attach_response"]))
        #expect(!coordinator.hold.holdsFrames)
        link.onFrame?(try frame(["type": "engine_ui_render_response"]))
        #expect(coordinator.hold.holdsFrames)
        try await dispatch("fire('touchend')", in: webView)
        try await waitUntil { !coordinator.hold.isScrolling }
        #expect(!coordinator.hold.holdsFrames)
    }

    @Test func aScrollWithNoFingerHoldsNothing() async throws {
        let (webView, coordinator, _) = await pooledPage()
        try await dispatch("s.scrollTop=300;fire('scroll')", in: webView)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!coordinator.hold.isScrolling)
    }

    /// The page scrolls itself at the bottom while an answer streams; that must not keep a nudge alive.
    @Test func aPageFollowingItsBottomCountsAsRest() async throws {
        let (webView, coordinator, _) = await pooledPage()
        try await dispatch("s.scrollTop=5000;fire('touchmove');fire('touchend');setInterval(()=>fire('scroll'),30)", in: webView)
        try await waitUntil { coordinator.hold.isScrolling }
        try await waitUntil { !coordinator.hold.isScrolling }
    }

    @Test func momentumAwayFromTheBottomKeepsTheHold() async throws {
        let (webView, coordinator, _) = await pooledPage()
        try await dispatch("s.scrollTop=300;fire('touchmove');fire('touchend');setInterval(()=>fire('scroll'),30)", in: webView)
        try await waitUntil { coordinator.hold.isScrolling }
        try await Task.sleep(for: .milliseconds(800))
        #expect(coordinator.hold.isScrolling)
    }
}
