import Foundation
import WebKit

/// Where the reader is in a conversation, carried from a page to the one that replaces it.
///
/// A page the Mac cannot resume is rebuilt, and a new page opens at its bottom. Rows carry the transcript's own ids,
/// so the row at the top of the screen can be found again in the new page.
struct MirrorReadingPosition {
    /// The rows around the reader, best first, as the page described them. More than one, since a row can be missing
    /// from the new page.
    fileprivate let rows: [[String: Any]]

    /// Nil at the bottom, where a new page opens anyway, and for a page that cannot answer.
    @MainActor
    init?(of webView: WKWebView) async {
        guard let rows = try? await webView.evaluateJavaScript("window.__canopyReadingPosition?.() ?? null") as? [[String: Any]],
              !rows.isEmpty else { return nil }
        self.rows = rows
    }

    /// Scrolls `webView` to the same place, and returns once it has drawn there. The timer is for a page that is not
    /// on screen (the phone was just locked), where WebKit runs no animation frames.
    @MainActor
    func restore(in webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript(
            """
            window.__canopyKeepReading?.(rows);
            await new Promise(r => { requestAnimationFrame(() => requestAnimationFrame(r)); setTimeout(r, 300) });
            """,
            arguments: ["rows": rows], in: nil, contentWorld: .page)
    }

    /// A new page follows its bottom until the reader scrolls away, and it takes that from a wheel or touch event, not
    /// from the scroll itself; so does the Mac's own script, which otherwise puts the page back at the bottom.
    ///
    /// The first row that starts on screen is the best one: a row cut off by the top edge can still grow in the new
    /// page, which would leave the text below it off by that much.
    ///
    /// A row the new page lacks is older than the turns the Mac replays, so the nearest place is the new page's top.
    static let script = """
    (() => {
      const rows = () => [...document.querySelectorAll('[data-transcript-message]')];
      const scroller = () => { let e = rows()[0]?.parentElement; while (e && !/auto|scroll/.test(getComputedStyle(e).overflowY)) e = e.parentElement; return e };
      const top = (r, s) => r.getBoundingClientRect().top - s.getBoundingClientRect().top;
      window.__canopyReadingPosition = () => {
        const s = scroller();
        if (!s || s.scrollHeight - s.scrollTop - s.clientHeight < 50) return null;
        const near = rows().filter(r => (r.dataset.rowId || r.dataset.bookmarkUuid) && top(r, s) + r.offsetHeight > 8).slice(0, 8);
        const first = near.findIndex(r => top(r, s) >= 0 && top(r, s) < s.clientHeight);
        return [...near.slice(Math.max(first, 0)), ...near.slice(0, Math.max(first, 0))]
          .map(r => ({ id: r.dataset.rowId ?? '', uuid: r.dataset.bookmarkUuid ?? '', top: top(r, s) }));
      };
      window.__canopyKeepReading = marks => {
        const s = scroller();
        if (!s) return;
        const all = rows();
        s.dispatchEvent(new WheelEvent('wheel', { deltaY: -200, bubbles: true }));
        for (const m of marks) {
          const r = all.find(r => (m.id && r.dataset.rowId === m.id) || (m.uuid && r.dataset.bookmarkUuid === m.uuid));
          if (r) { s.scrollTop += top(r, s) - m.top; return }
        }
        s.scrollTop = 0;
      };
    })()
    """
}
