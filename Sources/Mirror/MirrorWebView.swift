import SafariServices
import SwiftUI
import WebKit
import os

private let logger = Logger(subsystem: "sh.saqoo.canopy-app", category: "MirrorWebView")

/// Serves the entry page and, through the link, the Mac extension's assets.
@MainActor
final class MirrorAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "canopy-asset"
    static let entryURL = URL(string: "canopy-asset://ext/__entry.html")!

    /// Set when the pooled webview is handed to an attach; nil while it waits in the pool.
    weak var link: MirrorLink?
    /// The attached page's hold on what changes row heights; a thumbnail waits in it.
    weak var hold: MirrorScrollHold?
    var entryHTML = ""
    var cache: MirrorAssetCache?
    private var live: Set<ObjectIdentifier> = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let key = ObjectIdentifier(task)
        live.insert(key)
        if url.path == "/__entry.html" {
            finish(task, key: key, data: Data(entryHTML.utf8), mime: "text/html", url: url)
            return
        }
        let path = String(url.path.drop { $0 == "/" })
        if let cached = cache?.load(path: path) {
            answer(path) { self.finish(task, key: key, data: cached.data, mime: cached.mime, url: url) }
            return
        }
        Task { @MainActor in
            do {
                guard let link else { throw MirrorLink.AssetError.closed }
                let asset = try await link.requestAsset(path: path)
                cache?.store(path: path, data: asset.data, mime: asset.mime)
                answer(path) { self.finish(task, key: key, data: asset.data, mime: asset.mime, url: url) }
            } catch {
                logger.error("asset \(path, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                guard live.remove(key) != nil else { return }
                task.didFailWithError(error)
            }
        }
    }

    private func answer(_ path: String, _ finish: @escaping () -> Void) {
        if let hold, MirrorScrollHold.canWait(assetPath: path) { hold.run(finish) } else { finish() }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        live.remove(ObjectIdentifier(task))
    }

    private func finish(_ task: any WKURLSchemeTask, key: ObjectIdentifier, data: Data, mime: String, url: URL) {
        // A stopped task raises an Objective-C exception on any further call.
        guard live.remove(key) != nil else { return }
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: mime.hasPrefix("text/") ? "utf-8" : nil))
        task.didReceive(data)
        task.didFinish()
    }
}

/// The webview of one attach, kept by its model so a session reopened from `MirrorSessionCache`
/// shows the same page, already filled, instead of loading and replaying it again.
@MainActor
final class MirrorPage {
    fileprivate var webView: WKWebView?
    fileprivate var coordinator: MirrorWebView.Coordinator?
    fileprivate var handler: MirrorAssetSchemeHandler?
    fileprivate var proxy: WeakMessageProxy?

    func openSignInPage(_ url: URL) {
        MirrorWebView.presentSignInPage(url, over: webView)
    }

    /// Unhooks the page from its link. Not done when the view leaves the screen: a parked page keeps receiving frames.
    func close() {
        _ = retire()
    }

    /// Unhooks the page like `close` but hands back its webview, still showing the last conversation it drew.
    func retire() -> RetiredMirrorPage? {
        // Held frames reach the page only now, and what it asks for in reply is lost, so it cannot be resumed.
        let wasHolding = coordinator?.hold.holdsFrames == true
        coordinator?.hold.release()
        // Frames still queued, or a reload since it loaded, mean the page does not hold what its link counted.
        let intact = coordinator.map { $0.pageIsReady && $0.queued.isEmpty && !$0.reloaded && !wasHolding } ?? false
        let kept = webView.map { RetiredMirrorPage(webView: $0, handler: handler, proxy: proxy, intact: intact) }
        if let webView {
            for name in MirrorWebView.handlerNames {
                webView.configuration.userContentController.removeScriptMessageHandler(forName: name)
            }
        }
        coordinator?.link?.onFrame = nil
        coordinator?.deliver = nil
        coordinator?.queued = []
        handler?.link = nil
        handler?.hold = nil
        webView = nil
        coordinator = nil
        handler = nil
        proxy = nil
        return kept
    }

    /// Takes a retired page back onto `link`, which resumed it: the page keeps what it drew and gets the frames it missed.
    func adopt(_ retired: RetiredMirrorPage, link: MirrorLink) {
        guard webView == nil, let handler = retired.handler, let proxy = retired.proxy else { return }
        let coordinator = MirrorWebView.Coordinator(link: link, pageIsReady: true)
        handler.link = link
        handler.hold = coordinator.hold
        proxy.target = coordinator
        let ucc = retired.webView.configuration.userContentController
        for name in MirrorWebView.handlerNames { ucc.add(proxy, name: name) }
        retired.webView.navigationDelegate = coordinator
        MirrorWebView.connect(link, to: retired.webView, coordinator: coordinator)
        self.webView = retired.webView
        self.coordinator = coordinator
        self.handler = handler
        self.proxy = proxy
    }

    /// Waits until this page can be shown in place of the one covering it; see `waitUntilDrawn(_:)`.
    func waitUntilDrawn() async {
        // The webview is made once the attached phase is drawn, a moment after the attach is reported.
        while webView == nil {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
        if let webView { await Self.waitUntilDrawn(webView) }
    }

    /// Returns once the conversation is drawn and stops growing (two equal heights 150 ms apart, or 3 s of growth), or
    /// once the page has shown something else for `patience`: an empty conversation, a sign-in step. A page still
    /// loading is waited for up to `limit`: uncovering it early shows a blank screen on a slow link, and one whose
    /// script never arrives would stay covered for good.
    static func waitUntilDrawn(_ webView: WKWebView, patience: Duration = .seconds(5),
                               limit: Duration = .seconds(60)) async {
        let start = ContinuousClock.now
        var last = 0
        var growing = 0
        var settledSince: ContinuousClock.Instant?
        while growing < 20, ContinuousClock.now - start < limit {
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
            // An error is a page being replaced (a web content crash reloads it), so it counts as loading.
            switch (try? await webView.evaluateJavaScript(pageState)) as? Int ?? 0 {
            case 0:
                settledSince = nil
            case ..<0:
                let since = settledSince ?? ContinuousClock.now
                settledSince = since
                if ContinuousClock.now - since >= patience { return }
            case let height:
                if height == last { return }
                last = height
                growing += 1
            }
        }
    }

    /// The conversation's height once a row is drawn, 0 while the page loads, -1 when it shows something else.
    private static let pageState = """
    (() => {
      if (document.querySelector('[data-transcript-message]')) return window.__canopyConversationHeight?.() ?? 1;
      return document.querySelector('[class*=loadingState_]') || !document.getElementById('root')?.childElementCount ? 0 : -1;
    })()
    """

    /// Puts this page where the reader was in `stale`, the page it is about to replace.
    func takeReadingPosition(from stale: RetiredMirrorPage) async {
        guard let webView, let position = await MirrorReadingPosition(of: stale.webView) else { return }
        await position.restore(in: webView)
    }
}

/// A page whose link is gone, with what it takes to put it on another link.
@MainActor
struct RetiredMirrorPage {
    let webView: WKWebView
    fileprivate let handler: MirrorAssetSchemeHandler?
    fileprivate let proxy: WeakMessageProxy?
    private let watcher: RetiredPageWatcher
    /// Where its link left it, set by its model; read through `resumePoint`.
    var linkPoint: MirrorResumePoint? = nil

    init(webView: WKWebView, handler: MirrorAssetSchemeHandler?, proxy: WeakMessageProxy?, intact: Bool) {
        self.webView = webView
        self.handler = handler
        self.proxy = proxy
        watcher = RetiredPageWatcher(intact: intact)
        webView.navigationDelegate = watcher
    }

    /// Nil once iOS has killed its web content while it waited, or when it did not hold what its link counted.
    var resumePoint: MirrorResumePoint? { watcher.intact ? linkPoint : nil }
}

/// The retired webview's navigation delegate: a killed web content process leaves a blank page that must not be resumed.
@MainActor
private final class RetiredPageWatcher: NSObject, WKNavigationDelegate {
    private(set) var intact: Bool

    init(intact: Bool) { self.intact = intact }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        intact = false
    }
}

/// A retired page shown over a reattach until the new page has drawn the conversation. Its link is gone, so it
/// takes no touches.
struct MirrorStalePageView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}

struct MirrorWebView: UIViewRepresentable {
    let link: MirrorLink
    let attached: MirrorLink.Attached
    let page: MirrorPage
    /// Settings › Composer. Off turns the page's Return-sends into a newline.
    let sendWithReturn: Bool
    /// Collapses the page's own title row, for screens whose navigation bar tracks the session's title.
    var hidesHeader = false

    static let handlerNames = ["vscodeHost", "consoleLog", "canopyLink", "canopyInputWidth", "canopySignIn", "canopyScroll"]

    /// Opens `url` in an in-app Safari sheet over the page, so the app stays in the foreground:
    /// a trip to Safari closes the socket and the return rebuilds the page, losing its code field.
    static func presentSignInPage(_ url: URL, over view: UIView?) {
        var top = view?.window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        // A parked page has no window; a sheet over another screen, or a trip to Safari, would be worse than nothing.
        guard let top else {
            NSLog("[MirrorWebView] sign-in page not opened: the page is not on screen")
            return
        }
        guard !(top is SFSafariViewController) else { return }
        let safari = SFSafariViewController(url: url)
        // A card, not full screen: covering the live view fires its `onDisappear`, which parks the session.
        safari.modalPresentationStyle = .pageSheet
        top.present(safari, animated: true)
    }

    /// Reports what the sign-in step's URL field and copy button hold, so a closed sheet can be reopened.
    static let signInReopenScript = #"""
    (function () {
      const post = (s) => {
        if (typeof s === "string" && s.startsWith("https://")) {
          try { window.webkit.messageHandlers.canopySignIn.postMessage(s); } catch (e) {}
        }
      };
      const clip = navigator.clipboard;
      if (clip && clip.writeText) {
        const write = clip.writeText.bind(clip);
        clip.writeText = (t) => { post(t); return write(t); };
      }
      document.addEventListener("click", (e) => {
        if (e.target && e.target.tagName === "INPUT") post(e.target.value);
      }, true);
    })();
    """#

    /// The rule in Canopy's canopy-overrides.css, which collapses the same row on the Mac.
    static let hideHeaderScript = "document.head.appendChild(Object.assign(document.createElement('style'),{textContent:'[class*=root_]>[class*=header_]:has([class*=titleGroup_]){height:0!important;min-height:0!important;padding:0!important;border:0!important;overflow:hidden!important}'}))"

    func makeCoordinator() -> Coordinator {
        if let kept = page.coordinator { return kept }
        let coordinator = Coordinator(link: link)
        page.coordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> WKWebView {
        if let kept = page.webView { return kept }
        let prepared = MirrorWebViewPool.take()
        prepared.handler.link = link
        prepared.handler.hold = context.coordinator.hold
        prepared.handler.entryHTML = attached.html
        prepared.handler.cache = MirrorAssetCache(version: attached.extensionVersion)
        prepared.proxy.target = context.coordinator
        let ucc = prepared.webView.configuration.userContentController
        ucc.addUserScript(WKUserScript(source: Self.sendWithReturnScript(sendWithReturn), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        context.coordinator.sendWithReturn = sendWithReturn
        ucc.addUserScript(WKUserScript(source: Self.signInReopenScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if hidesHeader {
            ucc.addUserScript(WKUserScript(source: Self.hideHeaderScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        for script in attached.userScripts {
            ucc.addUserScript(WKUserScript(
                source: script.source,
                injectionTime: script.atDocumentStart ? .atDocumentStart : .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }
        let webView = prepared.webView
        webView.navigationDelegate = context.coordinator
        Self.connect(link, to: webView, coordinator: context.coordinator)
        webView.load(URLRequest(url: MirrorAssetSchemeHandler.entryURL))
        page.webView = webView
        page.handler = prepared.handler
        page.proxy = prepared.proxy
        DispatchQueue.main.async { MirrorWebViewPool.warm() }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.sendWithReturn != sendWithReturn else { return }
        context.coordinator.sendWithReturn = sendWithReturn
        webView.evaluateJavaScript(Self.sendWithReturnScript(sendWithReturn))
    }

    /// Routes `link`'s frames into the page.
    static func connect(_ link: MirrorLink, to webView: WKWebView, coordinator: Coordinator) {
        link.onFrame = { [weak webView, weak coordinator] line in
            // The page cannot receive a postMessage until its own scripts run; frames that
            // arrive first wait for didFinish. Weak, or the coordinator's own `deliver`
            // would hold this closure and neither would ever be released.
            guard let coordinator else { return }
            guard coordinator.pageIsReady else {
                coordinator.queued.append(line)
                return
            }
            if coordinator.hold.isScrolling, MirrorScrollHold.canWait(frame: line) {
                coordinator.hold.run(isFrame: true) { post(line, to: webView) }
            } else {
                post(line, to: webView)
            }
        }
        coordinator.deliver = link.onFrame
    }

    private static func post(_ line: String, to webView: WKWebView?) {
        // As a string literal, not source: JSON allows U+2028/2029 where JavaScript source does not.
        guard let literal = try? JSONSerialization.data(withJSONObject: [line]),
              let array = String(data: literal, encoding: .utf8)
        else { return }
        webView?.evaluateJavaScript("window.postMessage(JSON.parse(\(array)[0]),'*')") { _, error in
            if let error { logger.error("deliver failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    fileprivate static func sendWithReturnScript(_ on: Bool) -> String {
        "window.__canopyReturnSends=\(on)"
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var link: MirrorLink?
        /// Frames that arrived before the page could receive them, in the order the Mac sent them.
        var queued: [String] = []
        private(set) var pageIsReady = false
        let hold = MirrorScrollHold()
        /// Nil until applied, so an adopted page gets the current setting on its first update.
        var sendWithReturn: Bool?
        var deliver: ((String) -> Void)?
        /// Navigated again after loading: a web content crash reload, which starts an empty page.
        private(set) var reloaded = false

        init(link: MirrorLink, pageIsReady: Bool = false) {
            self.link = link
            self.pageIsReady = pageIsReady
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            // A reload after a web content crash starts an empty page again; frames must wait for it too.
            // The old document's scroll went with it.
            if pageIsReady { reloaded = true; hold.release() }
            pageIsReady = false
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageIsReady = true
            // A reload re-runs the document-start script with the value from when the view opened.
            webView.evaluateJavaScript(MirrorWebView.sendWithReturnScript(sendWithReturn ?? false))
            let waiting = queued
            queued = []
            waiting.forEach { deliver?($0) }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            logger.error("web content process terminated; reloading")
            webView.reload()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            logger.error("entry page failed to load: \(error.localizedDescription, privacy: .public)")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "vscodeHost":
                if let body = message.body as? [String: Any] {
                    link?.send(body)
                }
            case "consoleLog":
                // The app's own `[canopy]` reports carry only file types, sizes and WebKit's error text, never names.
                if let text = message.body as? String, text.hasPrefix("[canopy] ") {
                    logger.notice("[js] \(text, privacy: .public)")
                } else {
                    logger.notice("[js] \(String(describing: message.body), privacy: .private)")
                }
            case "canopySignIn":
                if message.frameInfo.isMainFrame, let text = message.body as? String,
                   let url = link?.signInPageToReopen(text) {
                    MirrorWebView.presentSignInPage(url, over: message.webView)
                }
            case "canopyScroll":
                if message.frameInfo.isMainFrame, let scrolling = message.body as? Bool {
                    hold.scrollingChanged(to: scrolling)
                }
            case "canopyLink":
                if let text = message.body as? String, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()) {
                    UIApplication.shared.open(url)
                } else if message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                          body["type"] as? String == "openImage", let url = body["url"] as? String {
                    // The Mac's thumbnail script asks its host for a native window; here that is Quick Look.
                    guard let open = link?.onOpenImage else {
                        logger.error("openImage dropped: the page has no live link")
                        break
                    }
                    open(url, body["file"] as? String)
                } else if let body = message.body as? [String: Any] {
                    logger.error("canopyLink: unhandled message \((body["type"] as? String) ?? "?", privacy: .public)")
                }
            default:
                break
            }
        }
    }
}

/// One webview built and started ahead of a live attach, with its scheme and message handlers already registered, so a tap only fills in the page.
@MainActor
enum MirrorWebViewPool {
    struct Prepared {
        let webView: WKWebView
        let handler: MirrorAssetSchemeHandler
        let proxy: WeakMessageProxy
    }

    private static var spare: Prepared?

    static func warm() {
        guard spare == nil else { return }
        spare = make()
    }

    /// The pooled webview, or a fresh one when the pool is empty. Each is used for one attach only.
    static func take() -> Prepared {
        if let ready = spare {
            spare = nil
            return ready
        }
        return make()
    }

    private static func make() -> Prepared {
        let config = WKWebViewConfiguration()
        let handler = MirrorAssetSchemeHandler()
        config.setURLSchemeHandler(handler, forURLScheme: MirrorAssetSchemeHandler.scheme)
        let ucc = config.userContentController
        // iOS zooms into a focused input under 16px, pushing the composer off screen.
        ucc.addUserScript(WKUserScript(
            source: "document.querySelector('meta[name=viewport]')?.setAttribute('content','width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover')",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // The subagents pill wraps the composer toolbar onto a second row at phone width;
        // wider layouts (iPad) have room and keep it.
        // Matched by its data attribute: the class name carries a per-build hash.
        // Also at phone width: the composer sits 10px above the status bar instead of 16px. It is the
        // `inputContainer_` that follows `messageGradient_`; the other two `inputContainer_` classes are not offset.
        ucc.addUserScript(WKUserScript(
            source: "document.head.appendChild(Object.assign(document.createElement('style'),{textContent:'@media (max-width:600px){button[data-agents-dot]{display:none!important}[class*=messageGradient_]+[class*=inputContainer_]{bottom:10px!important}}'}))",
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // The page sends on a bare Enter, and the on-screen Return is one. With the setting
        // off, Return inserts the line break Shift+Enter would; Cmd+Return still sends.
        // Only the contenteditable composer — the page's plain inputs keep their own Enter,
        // and an open slash / @ menu (a listbox) keeps Return as its pick.
        // An Enter the page does handle drops the keyboard once it has sent: the page gives no
        // send signal, so "the composer emptied" stands in for one. A menu pick (slash, @) leaves
        // text behind and keeps the keyboard up.
        ucc.addUserScript(WKUserScript(
            source: """
            addEventListener('focusin',e=>{if(e.target.isContentEditable)e.target.enterKeyHint=window.__canopyReturnSends?'send':'enter'},true);
            addEventListener('keydown',e=>{const t=e.target;if(e.key!=='Enter'||e.shiftKey||e.altKey||e.isComposing||e.keyCode===229||!t.isContentEditable)return;if(!window.__canopyReturnSends&&!e.metaKey&&!e.ctrlKey&&!document.querySelector('[role=listbox]')){e.preventDefault();e.stopImmediatePropagation();document.execCommand('insertLineBreak');return}if(e.metaKey||e.ctrlKey||!t.textContent.trim())return;const sent=()=>{if(document.activeElement===t&&!t.textContent.trim())t.blur()};setTimeout(sent,50);setTimeout(sent,300)},true)
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        // The on-screen keyboard has no Tab, so the page's "Tab" pill next to a prompt suggestion
        // becomes the key: tapping it sends the composer the Tab keydown the page accepts the
        // suggestion on. The pill sits in a `pointer-events:none` overlay, so it opts back in.
        // pointerdown is cancelled so an open keyboard keeps its focus; no focus is taken otherwise.
        ucc.addUserScript(WKUserScript(
            source: """
            document.head.appendChild(Object.assign(document.createElement('style'),{textContent:'[data-suggestion] kbd{pointer-events:auto;cursor:pointer}'}));
            for(const t of ['pointerdown','mousedown'])addEventListener(t,e=>{if(e.target.closest?.('[data-suggestion] kbd'))e.preventDefault()},true);
            addEventListener('click',e=>{const k=e.target.closest?.('[data-suggestion] kbd');if(!k)return;const c=k.closest('[data-suggestion]').parentElement?.parentElement?.querySelector('[contenteditable]');if(!c)return;e.preventDefault();e.stopPropagation();c.dispatchEvent(new KeyboardEvent('keydown',{key:'Tab',code:'Tab',keyCode:9,bubbles:true,cancelable:true}))},true)
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // The page attaches only JPEG, PNG, GIF and WebP images and drops anything else silently; a photo from
        // the iPhone library arrives as HEIC. Before the page sees the pick, HEIC files become JPEG (long edge 2048).
        // A failure is reported through `consoleLog` and the pick goes through as it was.
        ucc.addUserScript(WKUserScript(
            source: """
            (() => {
              const heic = f => /^image\\/hei[cf]/i.test(f.type) || /\\.hei[cf]$/i.test(f.name);
              const report = m => { try { window.webkit.messageHandlers.consoleLog.postMessage('[canopy] ' + m) } catch (x) {} };
              const jpeg = async f => {
                const b = await createImageBitmap(f, { imageOrientation: 'from-image' }).catch(x => x instanceof TypeError ? createImageBitmap(f) : Promise.reject(x));
                const k = Math.min(1, 2048 / Math.max(b.width, b.height));
                const c = document.createElement('canvas');
                c.width = Math.round(b.width * k); c.height = Math.round(b.height * k);
                try {
                  c.getContext('2d').drawImage(b, 0, 0, c.width, c.height);
                  const j = await new Promise((r, x) => c.toBlob(v => v ? r(v) : x(Error('toBlob returned null')), 'image/jpeg', 0.9));
                  return new File([j], f.name.replace(/\\.[^.]*$/, '') + '.jpg', { type: 'image/jpeg' });
                } finally { b.close(); c.width = c.height = 0 }
              };
              let again = false;
              const pass = i => { again = true; try { i.dispatchEvent(new Event('change', { bubbles: true })) } finally { again = false } };
              addEventListener('change', async e => {
                const i = e.target;
                if (again || !(i instanceof HTMLInputElement) || i.type !== 'file' || ![...(i.files || [])].some(heic)) return;
                e.stopImmediatePropagation();
                try {
                  const d = new DataTransfer();
                  for (const f of i.files) {
                    if (heic(f)) {
                      try { d.items.add(await jpeg(f)); continue }
                      catch (x) { report('HEIC to JPEG failed (' + f.type + ', ' + f.size + ' B): ' + (x && x.message || x)) }
                    }
                    d.items.add(f);
                  }
                  i.files = d.files;
                } catch (x) { report('HEIC conversion aborted, passing the pick through: ' + (x && x.message || x)) }
                pass(i);
              }, true);
            })()
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        // Used by `MirrorPageWebView` when the page leaves and re-enters the window: a scroll area
        // within 8 px of its bottom goes back to its bottom, any other to where it was. Re-applied when
        // those areas resize, for a second or until a touch. Also the status bar tap: the tallest
        // scroll area (currently the conversation) goes to its top. It is marked as the user's scroll;
        // see `MirrorReadingPosition.script`.
        ucc.addUserScript(WKUserScript(
            source: """
            (()=>{let saved=[];window.__canopySaveScroll=()=>{saved=[...document.querySelectorAll('*')].filter(e=>e.scrollHeight>e.clientHeight+1&&/auto|scroll/.test(getComputedStyle(e).overflowY)).map(e=>({e,top:e.scrollTop,bottom:e.scrollHeight-e.scrollTop-e.clientHeight<8}))};window.__canopyRestoreScroll=()=>{const live=saved.filter(s=>s.e.isConnected);const apply=()=>live.forEach(s=>{s.e.scrollTop=s.bottom?s.e.scrollHeight:s.top});apply();const ro=new ResizeObserver(apply);live.forEach(s=>ro.observe(s.e));const stop=()=>{ro.disconnect();clearTimeout(t);removeEventListener('touchstart',stop,true)};const t=setTimeout(stop,1000);addEventListener('touchstart',stop,true)};window.__canopyScrollToTop=()=>{const c=conversation();if(!c)return;window.__canopyMarkUserScroll?.(c);c.scrollTo({top:0,behavior:'smooth'})};window.__canopyConversationHeight=()=>conversation()?.scrollHeight??document.body.scrollHeight;function conversation(){return [...document.querySelectorAll('*')].filter(e=>e.scrollHeight>e.clientHeight+1&&/auto|scroll/.test(getComputedStyle(e).overflowY)).sort((a,b)=>b.clientHeight-a.clientHeight)[0]}})()
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
        ucc.addUserScript(WKUserScript(source: MirrorScrollHold.activityScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: MirrorReadingPosition.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let proxy = WeakMessageProxy()
        for name in MirrorWebView.handlerNames {
            ucc.add(proxy, name: name)
        }
        let webView = MirrorPageWebView(frame: .zero, configuration: config)
        webView.isInspectable = true
        webView.loadHTMLString("<!doctype html><title></title>", baseURL: nil)
        return Prepared(webView: webView, handler: handler, proxy: proxy)
    }
}

/// Keeps the page's scroll position across leaving the window (a page parked by `MirrorSessionCache` does), and
/// makes a status bar tap scroll the conversation to its top.
///
/// Without the first, a page pinned to its bottom came back about a bar's height short of it. Likely cause, inferred
/// from the fix working: out of the window the webview loses the navigation bar's inset and clamps its scroll areas.
/// Saved in `willMove(toWindow:)`, before the removal; SwiftUI's `onDisappear` saved it and still drifted.
final class MirrorPageWebView: WKWebView {
    /// The status bar tap's target. The page scrolls inside its own elements, never the webview's scroll view, so
    /// a tap on that one does nothing. This stand-in forwards the tap; a second `scrollsToTop` view in the window
    /// would disable it.
    private let scrollToTopCatcher = UIScrollView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let scrollToTopForwarder = ScrollToTopForwarder()

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        scrollView.scrollsToTop = false
        scrollToTopForwarder.webView = self
        scrollToTopCatcher.delegate = scrollToTopForwarder
        scrollToTopCatcher.scrollsToTop = true
        // 1 pt down, so it is not already at its top; the forwarder returns false, so it stays there.
        scrollToTopCatcher.contentSize = CGSize(width: 1, height: 3)
        scrollToTopCatcher.contentOffset = CGPoint(x: 0, y: 1)
        scrollToTopCatcher.showsVerticalScrollIndicator = false
        // As wide as the webview: at 1 pt wide it was the window's only candidate yet never asked (logged on device),
        // at full width it is. Probably UIKit only considers a scroll view spanning the tap's x; not documented.
        scrollToTopCatcher.autoresizingMask = [.flexibleWidth]
        addSubview(scrollToTopCatcher)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A separate object: WKWebView is its own scroll view's delegate, and its handlers must not see the catcher.
    private final class ScrollToTopForwarder: NSObject, UIScrollViewDelegate {
        weak var webView: WKWebView?

        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            webView?.evaluateJavaScript("window.__canopyScrollToTop?.()")
            return false
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil, window != nil {
            evaluateJavaScript("window.__canopySaveScroll?.()")
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            evaluateJavaScript("window.__canopyRestoreScroll?.()")
        }
    }
}

/// `WKUserContentController` retains its handlers; a weak proxy keeps the coordinator collectable.
@MainActor
final class WeakMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
