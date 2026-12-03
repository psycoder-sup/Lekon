import SwiftUI
import AppKit
import WebKit
import LekonAccount

/// The Turnstile check in a small sheet (docs/design/sync.md §7). The web view loads only `Turnstile.pageURL`, keeps no website data, and takes a
/// message only from that page's main frame. Its main frame never navigates anywhere else; a link the person clicks opens in their browser.
struct TurnstileSheet: View {
    let purpose: String
    let completion: (String?) -> Void
    @State var failure: Turnstile.Failure?
    @State var loadError: String?
    @State var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Checking that you're a person").font(.headline).foregroundStyle(Theme.ink)
            Text("Cloudflare Turnstile runs a quick check before Lekon can \(purpose). It usually needs nothing from you.")
                .font(.callout).foregroundStyle(Theme.inkSoft).fixedSize(horizontal: false, vertical: true)
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Theme.card)
                RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line)
                if let message = failure?.message ?? loadError {
                    Text(message).foregroundStyle(Theme.accentText).multilineTextAlignment(.center).padding()
                        .accessibilityIdentifier("account.turnstile.error")
                } else {
                    TurnstileWebView(onToken: { completion($0) }, onFailure: { failure = $0 }, onLoadError: { loadError = $0 })
                        .id(attempt)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .frame(height: 140)
            HStack {
                Spacer()
                Button("Cancel") { completion(nil) }.keyboardShortcut(.cancelAction).accessibilityIdentifier("account.turnstile.cancel")
                if failure?.canRetry ?? (loadError != nil) {
                    Button("Try Again") {
                        failure = nil
                        loadError = nil
                        attempt += 1
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("account.turnstile.retry")
                }
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(Theme.canvas)
    }
}

private struct TurnstileWebView: NSViewRepresentable {
    let onToken: (String) -> Void
    let onFailure: (Turnstile.Failure) -> Void
    let onLoadError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: Turnstile.messageHandlerName)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        view.load(URLRequest(url: Turnstile.pageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.parent = self }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: Turnstile.messageHandlerName)
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var parent: TurnstileWebView
        private var done = false
        init(_ parent: TurnstileWebView) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            // The web view's own address and the sending frame must both be the page.
            guard !done, let current = message.webView?.url, Turnstile.isPage(current),
                  let parsed = Turnstile.message(body: message.body, frameURL: message.frameInfo.request.url, isMainFrame: message.frameInfo.isMainFrame) else { return }
            switch parsed {
            case .token(let token):
                done = true
                parent.onToken(token)
            case .failure(let failure):
                parent.onFailure(failure)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            if action.targetFrame?.isMainFrame ?? true {
                if let url, Turnstile.isPage(url), action.navigationType != .linkActivated { return decisionHandler(.allow) }
                openInBrowser(url, clicked: action.navigationType == .linkActivated)
                return decisionHandler(.cancel)
            }
            // Turnstile draws its widget in a frame from challenges.cloudflare.com.
            if let url, url.scheme == "https", url.host == "challenges.cloudflare.com" || url.host?.hasSuffix(".challenges.cloudflare.com") == true { return decisionHandler(.allow) }
            if let url, url.scheme == "about" { return decisionHandler(.allow) }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            openInBrowser(action.request.url, clicked: action.navigationType == .linkActivated)
            return nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

        private func failed(_ error: Error) {
            guard !done, (error as NSError).code != NSURLErrorCancelled else { return }
            parent.onLoadError("The check could not load: \(error.localizedDescription)")
        }

        /// Only a link the person clicked, and only https, leaves for their browser.
        private func openInBrowser(_ url: URL?, clicked: Bool) {
            guard clicked, let url, url.scheme == "https" else { return }
            NSWorkspace.shared.open(url)
        }
    }
}
