import AppKit
import PoscarCore
import SwiftUI
import WebKit

/// Owns the reading pane's web view and drives it with scripts (scrolling, expanding messages).
///
/// One web view serves every conversation, because starting a WebKit process for each takes
/// longer than showing the mail. It is emptied when a conversation closes.
@MainActor
final class ReaderController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var model: AppModel?
    private var loadedHTML = ""
    private var resizeTimer: Timer?
    private var hasRecovered = false

    private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        // WebKit does not render srcdoc iframes when content JavaScript is off, so it stays on.
        // Scripts are still blocked: the page CSP has no script-src and message frames are
        // sandboxed without allow-scripts. The app sizes frames via evaluateJavaScript.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.isElementFullscreenEnabled = false

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.autoresizingMask = [.width, .height]
        return webView
    }()

    /// Starts WebKit ahead of the first conversation.
    func install(model: AppModel) {
        self.model = model
        webView.loadHTMLString("", baseURL: nil)
    }

    func attach(to container: NSView) {
        webView.frame = container.bounds
        container.addSubview(webView)
        startResizeTimer()
        // Arrow keys and space scroll the open conversation.
        DispatchQueue.main.async { [webView] in webView.window?.makeFirstResponder(webView) }
    }

    func detach(from container: NSView) {
        // Another conversation may have taken the web view over already.
        guard webView.superview === container else { return }
        resizeTimer?.invalidate()
        webView.removeFromSuperview()
        loadedHTML = ""
        webView.loadHTMLString("", baseURL: nil)
        // Remote images must not recognize the reader by cookies from an earlier mail.
        webView.configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        ) {}
    }

    func load(_ html: String) {
        guard loadedHTML != html else { return }
        if loadedHTML.isEmpty { hideUntilSized() }
        loadedHTML = html
        hasRecovered = false
        webView.loadHTMLString(html, baseURL: nil)
    }

    func run(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
        resizeSoon()
    }

    private func resizeSoon() {
        for delay in [0.05, 0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.resize() }
        }
    }

    private func resize(then completion: (() -> Void)? = nil) {
        webView.evaluateJavaScript(ThreadRenderer.resizeScript) { _, _ in completion?() }
    }

    /// Message frames start at a fixed height; showing them before they are sized makes the page jump.
    private func hideUntilSized() {
        webView.alphaValue = 0
        // Slow remote images hold up the end of loading, but not the text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.reveal() }
    }

    private func reveal() {
        resize { [weak self] in self?.webView.alphaValue = 1 }
    }

    /// Images and fonts keep loading after the page finishes, so frame heights are re-checked.
    private func startResizeTimer() {
        resizeTimer?.invalidate()
        resizeTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.resize() }
        }
    }

    // MARK: - WebKit delegates

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !loadedHTML.isEmpty else { return }
        reveal()
        resizeSoon()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !loadedHTML.isEmpty else { return }
        guard !hasRecovered else {
            model?.showError("This conversation could not be displayed")
            return
        }
        hasRecovered = true
        webView.loadHTMLString(loadedHTML, baseURL: nil)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.scheme == ThreadRenderer.scheme {
            handleInternal(url)
            decisionHandler(.cancel)
            return
        }
        let isInitialLoad = url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc"
        if isInitialLoad && navigationAction.navigationType == .other {
            decisionHandler(.allow)
            return
        }
        if url.scheme == "data" && navigationAction.navigationType == .other {
            decisionHandler(.allow)
            return
        }
        openExternally(url)
        decisionHandler(.cancel)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url { openExternally(url) }
        return nil
    }

    private func openExternally(_ url: URL) {
        switch url.scheme?.lowercased() {
        case ThreadRenderer.scheme:
            // Links inside message frames arrive here because frames open links in a new window.
            handleInternal(url)
        case "mailto":
            model?.composeTo(url)
        case "http", "https":
            NSWorkspace.shared.open(url)
        default:
            break
        }
    }

    private func handleInternal(_ url: URL) {
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.host {
        case "toggle":
            if let index = parts.first.flatMap(Int.init) { model?.toggleMessage(at: index) }
        case "attachment":
            if parts.count == 2, let rowID = Int64(parts[0]), let attachmentID = Int(parts[1]) {
                model?.openAttachment(messageRowId: rowID, attachmentId: attachmentID)
            }
        case "save-attachment":
            if parts.count == 2, let rowID = Int64(parts[0]), let attachmentID = Int(parts[1]) {
                model?.saveAttachment(messageRowId: rowID, attachmentId: attachmentID)
            }
        case "quotes":
            if let index = parts.first.flatMap(Int.init) { model?.reader.run(ThreadRenderer.toggleQuotesScript(index: index)) }
        case "load-images":
            model?.perform(.loadImages)
        default:
            break
        }
    }
}

struct ReaderWebView: NSViewRepresentable {
    let html: String
    let reader: ReaderController

    func makeCoordinator() -> ReaderController { reader }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        reader.attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        reader.load(html)
    }

    static func dismantleNSView(_ container: NSView, coordinator: ReaderController) {
        coordinator.detach(from: container)
    }
}
