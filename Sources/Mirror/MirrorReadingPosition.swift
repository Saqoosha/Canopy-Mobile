import Foundation
import WebKit
import os

private let logger = Logger(subsystem: "sh.saqoo.canopy-app", category: "MirrorReadingPosition")

/// Where the reader is in a conversation, carried from a page to the one that replaces it.
///
/// A page the Mac cannot resume is rebuilt, and a new page opens at its bottom. Rows carry the transcript's own ids,
/// so a row on screen can be found again in the new page.
struct MirrorReadingPosition {
    /// Every row of the old page, nearest to the reader first, as the page described them.
    fileprivate let rows: [[String: Any]]

    /// Nil at the bottom, where a new page opens anyway, and for a page that cannot answer.
    @MainActor
    init?(of webView: WKWebView) async {
        do {
            let answer = try await webView.evaluateJavaScript("window.__canopyReadingPosition?.() ?? null")
            guard let rows = answer as? [[String: Any]], !rows.isEmpty else { return nil }
            self.rows = rows
        } catch {
            logger.error("could not read the old page's position: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Scrolls `webView` to the same place, and returns once it has drawn there. The timer is for a page that is not
    /// on screen (the phone was just locked), where WebKit runs no animation frames.
    @MainActor
    func restore(in webView: WKWebView) async {
        do {
            let found = try await webView.callAsyncJavaScript(
                """
                const found = window.__canopyKeepReading?.(rows) ?? false;
                await new Promise(r => { requestAnimationFrame(() => requestAnimationFrame(r)); setTimeout(r, 300) });
                return found;
                """,
                arguments: ["rows": rows], in: nil, contentWorld: .page) as? Bool
            if found != true { logger.notice("the new page has no row of the old one; it opens at its bottom") }
        } catch {
            logger.error("could not restore the reading position: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The first row that starts on screen is the best one: a row cut off by the top edge can still grow in the new
    /// page, which would leave the text below it off by that much. After it come the rows below, then those above.
    /// A reader older than the turns the Mac replays is placed by a row far below, which leads to the new page's top.
    ///
    /// The new page's rows start short and grow for seconds on a slow link, some of them on screen above the reader's
    /// row, where WebKit's own correction does not help. So the row is put back on each growth until the reader acts.
    ///
    /// Sends a wheel event before each scroll: without input the Mac's `ScrollPreserveScript` puts the page back at its
    /// bottom, and the extension ignores a scroll that comes with a height change. Both only count input of the last
    /// 300 to 500 ms, and a busy page delivers its own scroll event later than that, so one is sent at once.
    static let script = """
    (() => {
      const rows = () => [...document.querySelectorAll('[data-transcript-message]')];
      const scroller = () => { let e = rows()[0]?.parentElement; while (e && !/auto|scroll/.test(getComputedStyle(e).overflowY)) e = e.parentElement; return e };
      const top = (r, s) => r.getBoundingClientRect().top - s.getBoundingClientRect().top;
      // Cancelled, or WebKit scrolls by the delta of a made-up wheel event too.
      window.__canopyMarkUserScroll = s => {
        s.addEventListener('wheel', e => e.preventDefault(), { once: true, passive: false });
        s.dispatchEvent(new WheelEvent('wheel', { deltaY: -200, bubbles: true, cancelable: true }));
      };
      window.__canopyReadingPosition = () => {
        const s = scroller();
        if (!s || s.scrollHeight - s.scrollTop - s.clientHeight < 50) return null;
        const all = rows().filter(r => r.dataset.rowId || r.dataset.bookmarkUuid)
          .map(r => ({ id: r.dataset.rowId ?? '', uuid: r.dataset.bookmarkUuid ?? '', top: top(r, s), height: r.offsetHeight }));
        let first = all.findIndex(r => r.top >= 0 && r.top < s.clientHeight);
        if (first < 0) first = Math.max(all.findIndex(r => r.top + r.height > 0), 0);
        return [...all.slice(first), ...all.slice(0, first).reverse()];
      };
      window.__canopyKeepReading = marks => {
        const s = scroller();
        if (!s) return false;
        const byId = new Map(), byUuid = new Map();
        for (const r of rows()) {
          if (!byId.has(r.dataset.rowId)) byId.set(r.dataset.rowId, r);
          byUuid.set(r.dataset.bookmarkUuid, byUuid.has(r.dataset.bookmarkUuid) ? null : r);
        }
        for (const m of marks) {
          const r = (m.id && byId.get(m.id)) || (m.uuid && byUuid.get(m.uuid));
          if (!r) continue;
          let placing = false;
          const place = () => {
            if (!r.isConnected) return;
            placing = true;
            window.__canopyMarkUserScroll(s);
            placing = false;
            s.scrollTop += top(r, s) - m.top;
            s.dispatchEvent(new Event('scroll'));
          };
          place();
          const growth = new ResizeObserver(place), acts = ['touchstart', 'wheel', 'keydown'];
          for (const c of s.children) growth.observe(c);
          const end = () => { if (placing) return; growth.disconnect(); acts.forEach(t => removeEventListener(t, end, true)) };
          acts.forEach(t => addEventListener(t, end, { capture: true, passive: true }));
          setTimeout(end, 30000);
          return true;
        }
        return false;
      };
    })()
    """
}
