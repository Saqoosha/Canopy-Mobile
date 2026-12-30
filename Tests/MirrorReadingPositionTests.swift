import Foundation
import Testing
import WebKit
@testable import CanopyMobile

/// Against a real webview: the script's whole job is layout.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MirrorReadingPositionTests {
    /// A conversation of `ids`, each row `height` tall, in a 400 pt scroll area `offset` pt down the page. Like the
    /// Mac's script, it goes back to its bottom when a scroll leaves it with no wheel event in the last 500 ms.
    private func page(_ ids: [Int], height: Int, offset: Int = 0,
                      row: (Int) -> String = { "data-row-id='r\($0)' data-bookmark-uuid='u\($0)'" }) async -> WKWebView {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        webView.configuration.userContentController.addUserScript(
            WKUserScript(source: MirrorReadingPosition.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let rows = ids.map { "<div data-transcript-message \(row($0)) style='height:\(height)px'></div>" }
        await PageLoad.html("""
            <!doctype html><body style='margin:0'><div style='height:\(offset)px'></div>
            <div id=s style='height:400px;overflow-y:auto'><div>\(rows.joined())</div></div>
            <script>let input=-1e9,bottom=true;const end=()=>s.scrollHeight-s.clientHeight-s.scrollTop<=20;
            s.addEventListener('wheel',e=>{if(e.deltaY<0)input=performance.now()});
            s.addEventListener('scroll',()=>{if(bottom&&!end()&&performance.now()-input>500)s.scrollTop=s.scrollHeight;bottom=end()});
            s.scrollTop=s.scrollHeight</script>
            """, in: webView)
        return webView
    }

    private func number(_ js: String, in webView: WKWebView) async throws -> Double {
        try #require(try await webView.evaluateJavaScript(js) as? Double)
    }

    /// Where a row is in the scroll area, once the page has reacted to scrolls.
    private func top(ofRow id: Int, in webView: WKWebView) async throws -> Double {
        try await number("""
            s.dispatchEvent(new Event('scroll'));
            document.querySelectorAll('[data-transcript-message]')[\(id)].getBoundingClientRect().top - s.getBoundingClientRect().top
            """, in: webView)
    }

    /// Scrolls like a reader: the wheel event first, then the offset.
    private func read(at offset: Int, in webView: WKWebView) async throws {
        _ = try await webView.evaluateJavaScript("s.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));s.scrollTop=\(offset);s.dispatchEvent(new Event('scroll'))")
    }

    private func carry(from old: WKWebView, readAt offset: Int, to new: WKWebView) async throws {
        try await read(at: offset, in: old)
        let position = try #require(await MirrorReadingPosition(of: old))
        await position.restore(in: new)
    }

    @Test func theFirstRowThatStartsOnScreenStaysWhereItWas() async throws {
        let old = await page(Array(1...40), height: 100, offset: 30)
        // Shorter history, taller rows and another header, as after a rebuild.
        let new = await page(Array(11...45), height: 170, offset: 80)
        try await carry(from: old, readAt: 2030, to: new)
        #expect(try await top(ofRow: 22 - 1, in: old) == 70)
        #expect(try await top(ofRow: 22 - 11, in: new) == 70)
    }

    /// Rows start short in a rebuilt page, so some that belong above the screen grow on it.
    @Test func rowsGrowingOnScreenDoNotPushTheRowAway() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(1...40), height: 40)
        try await carry(from: old, readAt: 2030, to: new)
        try await grow(new, to: 100)
        #expect(try await top(ofRow: 22 - 1, in: new) == 70)
    }

    /// Near the end, a page of short rows cannot scroll far enough yet, and rests at its bottom until they grow.
    @Test func aRowNearTheEndIsReachedOnceTheRowsHaveGrown() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(1...40), height: 40)
        try await carry(from: old, readAt: 3300, to: new)
        try await Task.sleep(for: .milliseconds(700))
        try await grow(new, to: 100)
        #expect(try await top(ofRow: 34 - 1, in: new) == 0)
    }

    /// Blocks of one message can share its uuid, which then names no single row.
    @Test func aUuidSharedByRowsIsPassedOver() async throws {
        let old = await page(Array(1...40), height: 100) { "data-row-id='live\($0)' data-bookmark-uuid='u\($0)'" }
        let new = await page(Array(1...40), height: 100) { "data-row-id='r\($0)' data-bookmark-uuid='u\($0 == 21 ? 22 : $0)'" }
        try await carry(from: old, readAt: 2030, to: new)
        #expect(try await top(ofRow: 23 - 1, in: new) == 170)
    }

    @Test func aTouchEndsTheHoldOnTheRow() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(1...40), height: 40)
        try await carry(from: old, readAt: 2030, to: new)
        _ = try await new.evaluateJavaScript("s.dispatchEvent(new Event('touchstart',{bubbles:true}));s.scrollTop=0")
        try await grow(new, to: 100)
        #expect(try await number("s.scrollTop", in: new) < 100)
    }

    private func grow(_ webView: WKWebView, to height: Int) async throws {
        _ = try await webView.evaluateJavaScript(
            "document.querySelectorAll('[data-transcript-message]').forEach(r=>{r.style.height='\(height)px'})")
        try await Task.sleep(for: .milliseconds(300))
    }

    @Test func aRowTallerThanTheScreenKeepsItsOwnOffset() async throws {
        let old = await page(Array(1...10), height: 1000)
        let new = await page(Array(3...12), height: 1200)
        try await carry(from: old, readAt: 2300, to: new)
        #expect(try await top(ofRow: 0, in: new) == -300)
    }

    @Test func aPageNearItsBottomHasNoPosition() async throws {
        let page = await page(Array(1...40), height: 100)
        #expect(await MirrorReadingPosition(of: page) == nil)
        try await read(at: 3600 - 40, in: page)
        #expect(await MirrorReadingPosition(of: page) == nil)
        try await read(at: 3600 - 60, in: page)
        #expect(await MirrorReadingPosition(of: page) != nil)
    }

    @Test func aMissingRowGivesWayToTheNextOne() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(11...20) + Array(23...60), height: 100)
        try await carry(from: old, readAt: 2030, to: new)
        #expect(try await top(ofRow: 10, in: new) == 170)
    }

    @Test func rowsOlderThanTheNewPageLeadToItsTop() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(30...60), height: 100)
        try await carry(from: old, readAt: 230, to: new)
        #expect(try await number("s.scrollTop", in: new) == 0)
    }

    /// The newest rows can be named differently once replayed; the rows above them still place the reader.
    @Test func rowsBelowThatAreGoneFallBackToTheOnesAbove() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(1...36) + Array(101...110), height: 100)
        try await carry(from: old, readAt: 3530, to: new)
        #expect(try await top(ofRow: 36 - 1, in: new) == -30)
    }

    @Test func aPageThatSharesNoRowStaysAtItsBottom() async throws {
        let old = await page(Array(1...40), height: 100)
        let new = await page(Array(101...140), height: 100)
        try await carry(from: old, readAt: 2030, to: new)
        #expect(try await number("s.scrollTop", in: new) == 3600)
    }

    /// A reply streamed live has another row id than its replay, and the same message uuid.
    @Test func aRowIsFoundByItsMessageWhenItsRowIdChanged() async throws {
        let old = await page(Array(1...40), height: 100) { "data-row-id='live\($0)' data-bookmark-uuid='u\($0)'" }
        let new = await page(Array(1...40), height: 100)
        try await carry(from: old, readAt: 2030, to: new)
        #expect(try await top(ofRow: 21, in: new) == 70)
    }
}
