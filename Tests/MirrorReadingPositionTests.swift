import Foundation
import Testing
import WebKit
@testable import CanopyMobile

/// Against a real webview: the script's whole job is layout.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MirrorReadingPositionTests {
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    }

    /// A conversation of `ids`, each row `height` tall, in a 400 pt scroll area that a page keeps at its bottom
    /// until a wheel event says the reader left it.
    private func page(_ ids: [Int], height: Int) async -> WKWebView {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: MirrorReadingPosition.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let rows = ids.map { "<div data-transcript-message data-row-id='r\($0)' data-bookmark-uuid='u\($0)' style='height:\(height)px'></div>" }
        let loaded = Loaded()
        webView.navigationDelegate = loaded
        await withCheckedContinuation { done in
            loaded.done = done
            webView.loadHTMLString("""
            <!doctype html><body style='margin:0'><div id=s style='height:400px;overflow-y:auto'>\(rows.joined())</div>
            <script>let away=false;s.addEventListener('wheel',e=>{away=e.deltaY<0});
            s.addEventListener('scroll',()=>{if(!away)s.scrollTop=s.scrollHeight});s.scrollTop=s.scrollHeight</script>
            """, baseURL: nil)
        }
        return webView
    }

    private func number(_ js: String, in webView: WKWebView) async throws -> Double {
        try #require(try await webView.evaluateJavaScript(js) as? Double)
    }

    private func top(ofRow id: String, in webView: WKWebView) async throws -> Double {
        try await number("document.querySelector('[data-row-id=\(id)]').getBoundingClientRect().top", in: webView)
    }

    /// Scrolls like a reader: the wheel event first, then the offset.
    private func read(at offset: Int, in webView: WKWebView) async throws {
        _ = try await webView.evaluateJavaScript("s.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));s.scrollTop=\(offset)")
    }

    @Test func theFirstRowThatStartsOnScreenStaysWhereItWas() async throws {
        let old = await page(Array(1...40), height: 100)
        try await read(at: 2030, in: old)
        let position = try #require(await MirrorReadingPosition(of: old))
        // Shorter history and taller rows, as after a rebuild.
        let new = await page(Array(11...45), height: 170)
        await position.restore(in: new)
        #expect(try await top(ofRow: "r22", in: old) == 70)
        #expect(try await top(ofRow: "r22", in: new) == 70)
    }

    @Test func aRowTallerThanTheScreenKeepsItsOwnOffset() async throws {
        let old = await page(Array(1...10), height: 1000)
        try await read(at: 2300, in: old)
        let position = try #require(await MirrorReadingPosition(of: old))
        let new = await page(Array(3...12), height: 1000)
        await position.restore(in: new)
        #expect(try await top(ofRow: "r3", in: new) == -300)
    }

    @Test func aPageAtItsBottomHasNoPosition() async {
        let page = await page(Array(1...40), height: 100)
        #expect(await MirrorReadingPosition(of: page) == nil)
    }

    @Test func aMissingRowGivesWayToTheNextOne() async throws {
        let old = await page(Array(1...40), height: 100)
        try await read(at: 2030, in: old)
        let position = try #require(await MirrorReadingPosition(of: old))
        let new = await page(Array(11...20) + Array(23...60), height: 100)
        await position.restore(in: new)
        #expect(try await top(ofRow: "r23", in: new) == 170)
    }

    @Test func rowsOlderThanTheNewPageLeadToItsTop() async throws {
        let old = await page(Array(1...40), height: 100)
        try await read(at: 230, in: old)
        let position = try #require(await MirrorReadingPosition(of: old))
        let new = await page(Array(30...60), height: 100)
        await position.restore(in: new)
        #expect(try await number("s.scrollTop", in: new) == 0)
    }
}
