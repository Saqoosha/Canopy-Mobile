import UIKit
import WebKit

/// Loads HTML into a webview and waits for it, for tests of what the app runs inside a page.
@MainActor
final class PageLoad: NSObject, WKNavigationDelegate {
    private var done: CheckedContinuation<Void, Never>?
    private static var window: UIWindow?

    /// On screen when the test host has a scene: WebKit slows timers and runs no animation frames in a hidden page.
    private static func show(_ webView: WKWebView) {
        if window == nil, let scene = UIApplication.shared.connectedScenes.lazy.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window?.isHidden = false
        }
        window?.addSubview(webView)
    }

    static func html(_ html: String, in webView: WKWebView) async {
        show(webView)
        let load = PageLoad()
        webView.navigationDelegate = load
        await withCheckedContinuation { done in
            load.done = done
            webView.loadHTMLString(html, baseURL: nil)
        }
        withExtendedLifetime(load) {}
    }

    private func finish() { done?.resume(); done = nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A pooled webview still finishes its own blank page first.
        Task {
            let count = try? await webView.evaluateJavaScript("document.body?.childElementCount ?? 0") as? Int
            if (count ?? 0) > 0 { finish() }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish() }
}
