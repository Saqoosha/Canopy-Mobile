import Foundation
import Testing
import WebKit
@testable import CanopyMobile

/// When a rebuilt page may be shown, and which page is kept when it never was.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MirrorPageSwapTests {
    private func page(_ root: String, script: String = "") async -> WKWebView {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        await PageLoad.html("<!doctype html><body><div id=root>\(root)</div><script>\(script)</script>", in: webView)
        return webView
    }

    private func hasRow(_ webView: WKWebView) async throws -> Bool {
        try await webView.evaluateJavaScript("!!document.querySelector('[data-transcript-message]')") as? Bool ?? false
    }

    @Test func aLoadingPageIsWaitedForPastThePatience() async throws {
        let page = await page("<div class=loadingState_x>Loading</div>", script: """
            setTimeout(()=>{root.innerHTML='<div data-transcript-message>row</div>'},1500)
            """)
        await MirrorPage.waitUntilDrawn(page, patience: .milliseconds(300))
        #expect(try await hasRow(page))
    }

    @Test func aPageWhoseScriptHasNotRunCountsAsLoading() async throws {
        let page = await page("", script: "setTimeout(()=>{root.innerHTML='<div data-transcript-message>row</div>'},1500)")
        await MirrorPage.waitUntilDrawn(page, patience: .milliseconds(300))
        #expect(try await hasRow(page))
    }

    /// An empty conversation or a sign-in step must not stay under the old page.
    @Test func aPageWithNoConversationIsShownAfterThePatience() async throws {
        let page = await page("<div class=emptyState_x>Ask Claude</div>")
        await MirrorPage.waitUntilDrawn(page, patience: .milliseconds(300))
        #expect(try await !hasRow(page))
    }

    /// The page's script never arrived; the old page must not block the screen for good.
    @Test func aPageThatNeverLoadsIsShownAtTheLimit() async throws {
        let page = await page("<div class=loadingState_x>Loading</div>")
        await MirrorPage.waitUntilDrawn(page, limit: .milliseconds(500))
        #expect(try await !hasRow(page))
    }

    @Test func leavingEndsTheWait() async {
        let page = await page("<div class=loadingState_x>Loading</div>")
        let wait = Task { await MirrorPage.waitUntilDrawn(page) }
        wait.cancel()
        await wait.value
    }

    /// A model whose attach failed while `reading` still covered its own page.
    private func failedModel(covering reading: WKWebView, key: MirrorSessionCache.Key) -> MirrorLiveModel {
        let model = MirrorLiveModel()
        // No port, so it fails at once without a connection.
        model.start(target: MirrorTarget(address: "mac", token: "t"), sessionId: key.sessionId,
                    stalePage: RetiredMirrorPage(webView: reading, handler: nil, proxy: nil, intact: true))
        return model
    }

    /// The link dropped, or the screen closed, before the rebuilt page was uncovered.
    @Test func thePageStillCoveringIsTheOneKept() async {
        let key = MirrorSessionCache.Key(address: "mac:1", sessionId: UUID().uuidString)
        let reading = await page("<div data-transcript-message>row</div>")
        MirrorSessionCache.park(failedModel(covering: reading, key: key), key: key)
        #expect(MirrorSessionCache.takeStalePage(for: key)?.webView === reading)
    }

    /// Back from the background, the new view starts before the old one leaves.
    @Test func aReattachFindsThePageOfTheViewItReplaces() async {
        let key = MirrorSessionCache.Key(address: "mac:1", sessionId: UUID().uuidString)
        let reading = await page("<div data-transcript-message>row</div>")
        let old = failedModel(covering: reading, key: key)
        MirrorSessionCache.replaceOnScreen(with: old, key: key)
        MirrorSessionCache.replaceOnScreen(with: MirrorLiveModel(), key: key)
        #expect(MirrorSessionCache.takeStalePage(for: key)?.webView === reading)
        // The old view leaves late, with nothing left to keep.
        MirrorSessionCache.park(old, key: key)
        #expect(MirrorSessionCache.takeStalePage(for: key) == nil)
    }
}
