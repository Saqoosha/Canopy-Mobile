import Foundation

/// Keeps back what changes the height of drawn rows while the conversation is being scrolled.
///
/// WebKit keeps the text still when a row above the screen grows, but a momentum scroll overwrites that correction
/// on its next frame, and the text jumps by the growth (measured on iOS 27.0 with a row grown by 145 px). On a slow
/// link rows grow for seconds after the conversation is drawn: those a mod can draw each ask the Mac how, and each
/// thumbnail is fetched on its own.
@MainActor
final class MirrorScrollHold {
    /// Well under the 25 s after which the page counts an unanswered row as overdue.
    nonisolated static let limit: Duration = .seconds(10)

    private let limit: Duration
    private(set) var isScrolling = false
    /// Whether a frame is among what waits, as opposed to thumbnails only.
    private(set) var holdsFrames = false
    private var waiting: [() -> Void] = []
    private var deadline: Task<Void, Never>?

    init(limit: Duration = MirrorScrollHold.limit) {
        self.limit = limit
    }

    /// Runs `work` now, or once the scroll has come to rest.
    func run(isFrame: Bool = false, _ work: @escaping () -> Void) {
        guard isScrolling else { return work() }
        waiting.append(work)
        if isFrame { holdsFrames = true }
    }

    /// Each new touch reports `true` again. It gets the whole limit, unless something already waits on the running one.
    func scrollingChanged(to scrolling: Bool) {
        guard scrolling else { return release() }
        guard waiting.isEmpty else { return }
        isScrolling = true
        deadline?.cancel()
        deadline = Task { [weak self, limit] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    /// Runs everything held, in order, and holds nothing until the page reports the next scroll.
    func release() {
        deadline?.cancel()
        deadline = nil
        isScrolling = false
        holdsFrames = false
        let held = waiting
        waiting = []
        held.forEach { $0() }
    }

    /// Whether a frame may wait: only the answer to one row's `engine_ui_render`, which the page matches by request id.
    /// Everything else keeps its order.
    nonisolated static func canWait(frame line: String) -> Bool {
        // The text alone is not proof: a transcript can quote it.
        guard line.contains("engine_ui_render_response"),
              let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let message = object["message"] as? [String: Any], message["type"] as? String == "response",
              let response = message["response"] as? [String: Any]
        else { return false }
        return response["type"] as? String == "engine_ui_render_response"
    }

    /// Whether an asset may wait: only a transcript thumbnail, never the page's own scripts and styles.
    nonisolated static func canWait(assetPath path: String) -> Bool {
        path.hasPrefix("img/")
    }

    /// Reports `true` when a finger starts moving and `false` once nothing has scrolled for 200 ms after it lifted.
    /// A touch that catches a moving page can end without a `touchend`, so a still finger also counts as rest after 1 s.
    ///
    /// Scrolls at the bottom do not count without a finger: the page makes those itself while an answer streams.
    nonisolated static let activityScript = """
    (() => {
      let on = false, touching = false, timer = 0;
      const report = v => { on = v; try { window.webkit.messageHandlers.canopyScroll.postMessage(v) } catch (x) {} };
      const rest = () => { touching = false; report(false) };
      // Two steps, so that after a stall the scroll events that waited with the timer are seen first.
      const beat = () => { clearTimeout(timer); timer = setTimeout(() => { timer = setTimeout(rest, 50) }, touching ? 950 : 150) };
      const atBottom = e => e.scrollHeight - e.scrollTop - e.clientHeight < 50;
      const quiet = { capture: true, passive: true };
      addEventListener('touchmove', () => { if (!touching) { touching = true; report(true) } beat() }, quiet);
      for (const t of ['touchend', 'touchcancel']) addEventListener(t, () => { touching = false; if (on) beat() }, quiet);
      addEventListener('scroll', e => { if (on && (touching || !atBottom(e.target.documentElement ?? e.target))) beat() }, quiet);
    })()
    """
}
