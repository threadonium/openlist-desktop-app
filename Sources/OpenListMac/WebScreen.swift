import AppKit
import SwiftUI
import WebKit

@MainActor
struct WebSession {
    let id = UUID()
    var token = ""
    let dataStore = WKWebsiteDataStore.nonPersistent()

    func bootstrapScript(for base: URL, language: AppLanguage) -> WKUserScript? {
        guard let data = try? JSONEncoder().encode([base.absoluteString, token, language.webCode]) else { return nil }
        let arguments = String(decoding: data, as: UTF8.self)
        let script = #"""
            (() => {
                const [address, token, lang] = \#(arguments);
                const base = new URL(address);
                const root = base.pathname.replace(/\/+$/, "");
                if (location.origin !== base.origin ||
                    (root && location.pathname !== root && !location.pathname.startsWith(root + "/"))) return;
                localStorage.setItem("lang", lang);
                if (!token) return;
                const key = "openlist-mac-session-initialized";
                if (localStorage.getItem(key)) return;
                localStorage.setItem("token", token);
                localStorage.setItem(key, "1");
            })();
            """#
        return WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}

struct WebScreen: View {
    @ObservedObject var model: AppModel
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.chinese
    @ViewState private var reload = 0
    @ViewState private var navigation = 0
    @ViewState private var loading = false
    @ViewState private var pageError: String?

    private var url: URL? { model.baseURL?.appendingPathComponent(model.webRoute) }

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: "高级管理", detail: model.baseURL?.absoluteString) {
                if loading { ProgressView().controlSize(.small) }
                if model.available, model.account == nil {
                    Button("登录") { model.showLogin = true }
                }
                Button("主页") { model.webRoute = ""; navigation += 1 }.disabled(!model.available)
                Button("管理") { model.webRoute = "@manage"; navigation += 1 }.disabled(!model.available)
                Button { reload += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly).help("刷新网页").disabled(!model.available)
                Button { if let url { NSWorkspace.shared.open(url) } } label: {
                    Label("在浏览器中打开", systemImage: "arrow.up.right.square")
                }.labelStyle(.iconOnly).help("在浏览器中打开").disabled(!model.available)
            }
            Divider()
            if let pageError {
                Text(L(pageError)).font(.callout).foregroundStyle(.secondary)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.available, let base = model.baseURL, let url {
                EmbeddedOpenList(url: url, base: base, session: model.webSession, language: language, navigation: navigation,
                                 revision: reload, loading: $loading, error: $pageError)
                    .id(model.webSession.id)
            } else {
                ContentUnavailableView("OpenList 离线", systemImage: "wifi.slash")
            }
        }
    }
}

private struct EmbeddedOpenList: NSViewRepresentable {
    let url: URL
    let base: URL
    let session: WebSession
    let language: AppLanguage
    let navigation: Int
    let revision: Int
    @Binding var loading: Bool
    @Binding var error: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.dataStore
        if let script = session.bootstrapScript(for: base, language: language) {
            configuration.userContentController.addUserScript(script)
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let changedURL = coordinator.parent.url != url || coordinator.parent.navigation != navigation
        let changedRevision = coordinator.parent.revision != revision
        let changedScript = coordinator.parent.language != language || coordinator.parent.base != base
        coordinator.parent = self
        if changedScript {
            let controller = view.configuration.userContentController
            controller.removeAllUserScripts()
            if let script = session.bootstrapScript(for: base, language: language) { controller.addUserScript(script) }
        }
        if !coordinator.loaded || changedURL {
            coordinator.loaded = true
            view.load(URLRequest(url: url))
        } else if changedRevision || changedScript {
            view.reload()
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        var parent: EmbeddedOpenList
        var loaded = false

        init(_ parent: EmbeddedOpenList) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.shouldPerformDownload { return .download }
            if ["blob", "data", "about"].contains(url.scheme ?? "") { return .allow }
            if action.targetFrame?.isMainFrame == false { return .allow }
            if sameOrigin(url) {
                if action.targetFrame == nil {
                    webView.load(action.request)
                    return .cancel
                }
                return .allow
            }
            if ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            return .cancel
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            let attachment = (response.response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") == true
            return response.canShowMIMEType && !attachment ? .allow : .download
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                      suggestedFilename: String) async -> URL? {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedFilename
            guard await panel.begin() == .OK else { return nil }
            guard let url = panel.url, !FileManager.default.fileExists(atPath: url.path) else {
                parent.error = "请为网页下载选择一个新文件名。"
                return nil
            }
            return url
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            parent.error = error.localizedDescription
        }

        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = parameters.allowsDirectories
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            return await panel.begin() == .OK ? panel.urls : nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
            parent.error = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.loading = false }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
            if (error as NSError).code != NSURLErrorCancelled { parent.error = error.localizedDescription }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
            parent.error = error.localizedDescription
        }

        private func sameOrigin(_ url: URL) -> Bool {
            url.scheme == parent.url.scheme && url.host == parent.url.host && url.port == parent.url.port
        }
    }
}
