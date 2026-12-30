import Foundation

/// Keeps back what changes the height of drawn rows while the conversation is being scrolled.
///
/// WebKit keeps the text still when a row above the screen grows, but a momentum scroll overwrites that correction
/// on its next frame, and the text jumps by the growth (measured on iOS 27.0 with a row grown by 145 px). On a slow
/// link rows grow for seconds after the conversation is drawn: each asks the Mac how its mods draw it, and each
/// thumbnail is fetched on its own.
@MainActor
final class MirrorScrollHold {
    /// Well under the 25 s after which the page counts an unanswered row as overdue.
    nonisolated static let limit: Duration = .seconds(10)

    private(set) var isScrolling = false
    private var waiting: [() -> Void] = []
    private var deadline: Task<Void, Never>?

    var isEmpty: Bool { waiting.isEmpty }

    /// Runs `work` now, or once the scroll has come to rest.
    func run(_ work: @escaping () -> Void) {
        if isScrolling { waiting.append(work) } else { work() }
    }

    func scrollingChanged(to scrolling: Bool) {
        guard scrolling else { return release() }
        guard !isScrolling else { return }
        isScrolling = true
        deadline = Task { [weak self] in
            try? await Task.sleep(for: Self.limit)
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    /// Runs everything held, in order, and holds nothing until the page reports the next scroll.
    func release() {
        deadline?.cancel()
        deadline = nil
        isScrolling = false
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

    /// Reports `true` when a finger starts moving and `false` once nothing has scrolled for 150 ms after it lifted.
    /// A touch that catches a moving page can end without a `touchend`, so a still finger also counts as rest after 1 s.
    nonisolated static let activityScript = """
    (() => {
      let on = false, touching = false, timer = 0;
      const report = v => { if (v !== on) { on = v; try { window.webkit.messageHandlers.canopyScroll.postMessage(v) } catch (x) {} } };
      const beat = () => { clearTimeout(timer); timer = setTimeout(() => { touching = false; report(false) }, touching ? 1000 : 150) };
      const quiet = { capture: true, passive: true };
      addEventListener('touchmove', () => { touching = true; report(true); beat() }, quiet);
      for (const t of ['touchend', 'touchcancel']) addEventListener(t, () => { touching = false; if (on) beat() }, quiet);
      addEventListener('scroll', () => { if (on) beat() }, quiet);
    })()
    """
}
