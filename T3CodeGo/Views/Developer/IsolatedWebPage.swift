import SwiftUI
import WebKit
import T3ClientCore

/// 每次打开都使用独立的临时网站数据。规则编译成功后才允许发出首个请求。
@MainActor
struct IsolatedWebPage: UIViewRepresentable {
    let site: PreviewSite
    let report: (T3Error?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(site: site, report: report) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let page = WKWebView(frame: .zero, configuration: config)
        page.navigationDelegate = context.coordinator
        page.uiDelegate = context.coordinator
        page.allowsLinkPreview = false
        page.allowsBackForwardNavigationGestures = true
        page.accessibilityIdentifier = "preview.web"
        context.coordinator.load(page)
        return page
    }

    func updateUIView(_ page: WKWebView, context: Context) {}

    static func dismantleUIView(_ page: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        page.navigationDelegate = nil
        page.uiDelegate = nil
        page.stopLoading()
        page.configuration.userContentController.removeAllContentRuleLists()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let site: PreviewSite
        let report: (T3Error?) -> Void
        var active = true

        init(site: PreviewSite, report: @escaping (T3Error?) -> Void) {
            self.site = site
            self.report = report
        }

        func load(_ page: WKWebView) {
            let identifier = UUID().uuidString
            guard let store = WKContentRuleListStore.default(), let rules = try? site.contentRules else {
                DispatchQueue.main.async { [weak self] in self?.report(.previewLoad) }
                return
            }
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules) { [weak self, weak page] list, _ in
                store.removeContentRuleList(forIdentifier: identifier) { _ in }
                guard let self, self.active, let page else { return }
                guard let list else { self.report(.previewLoad); return }
                page.configuration.userContentController.add(list)
                #if DEBUG && targetEnvironment(simulator)
                if SimulatorCapture.requested == .tools {
                    page.loadHTMLString(DeveloperSample.html, baseURL: self.site.url)
                    return
                }
                #endif
                let request = URLRequest(url: self.site.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
                page.load(request)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard active, action.targetFrame != nil, !action.shouldPerformDownload, site.allows(action.request.url) else {
                if active { report(.previewOrigin) }
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard active, site.allows(response.response.url), response.canShowMIMEType else {
                if active { report(site.allows(response.response.url) ? .previewLoad : .previewOrigin) }
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                return (.performDefaultHandling, nil)
            }
            return (.cancelAuthenticationChallenge, nil)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if active { report(site.allows(webView.url) ? nil : .previewOrigin) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            failed(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if active { report(.previewLoad) } }

        private func failed(_ error: Error) {
            guard active, (error as NSError).code != NSURLErrorCancelled else { return }
            report((error as NSError).code == NSURLErrorAppTransportSecurityRequiresSecureConnection ? .transportSecurity : .previewLoad)
        }
    }
}
