import SwiftUI
import WebKit

/// levihanlen.com/note, to see whether it opens with no signal. The site keeps itself on the
/// device with a service worker (life-nextjs app/offline), which a web view allows only for
/// the domains under WKAppBoundDomains in Info.plist, and only when told to stay on them.
struct NoteScreen: View {
    @State private var page = NotePage()

    var body: some View {
        VStack(spacing: 0) {
            PageView(view: page.view)
            HStack {
                Text(page.status).font(.footnote.monospaced()).foregroundStyle(Ink.dark)
                Spacer()
                Button("open again") { page.open() }.foregroundStyle(Ink.darkest).frame(minHeight: 44)
            }
            .padding(.horizontal, 16)
        }
        .task { page.open() }
    }
}

private struct PageView: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

@MainActor @Observable
final class NotePage: NSObject, WKNavigationDelegate {
    private(set) var status = ""
    @ObservationIgnored let view: WKWebView

    private static let address = URL(string: "https://www.levihanlen.com/note")!

    override init() {
        let setup = WKWebViewConfiguration()
        setup.limitsNavigationsToAppBoundDomains = true
        // For trying it without a signal in the simulator, which shares the Mac's: every
        // request goes to a port where nobody answers.
        if AudioHost.isSimulator, ProcessInfo.processInfo.environment["OFFLINE"] == "1" {
            setup.websiteDataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))]
        }
        view = WKWebView(frame: .zero, configuration: setup)
        super.init()
        view.navigationDelegate = self
        view.isOpaque = false
        view.backgroundColor = .black
        view.isInspectable = true
    }

    func open() {
        status = "opening"
        view.load(URLRequest(url: Self.address))
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        status = "open"
        // The page saves itself after it has loaded.
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(1))
                await look()
                if status.contains("saved") { return }
            }
        }
    }

    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

    private func failed(_ error: Error) { status = "didn't open: \(error.localizedDescription)" }

    private func look() async {
        let found = try? await view.callAsyncJavaScript("""
            if (!("serviceWorker" in navigator)) return "open, but no service workers here";
            const worker = (await navigator.serviceWorker.getRegistration())?.active;
            const keys = await caches.keys();
            const pages = keys.filter((key) => key.startsWith("apps:/note@"));
            let whole = false;
            for (const key of pages) whole ||= Boolean(await caches.match("/note", { cacheName: key, ignoreVary: true }));
            return `open${navigator.serviceWorker.controller ? " through the worker" : ""}, ` +
              (whole ? "saved for no signal" : worker ? "worker on, not saved yet" : "no worker yet");
            """, contentWorld: .page)
        if let found = found as? String { status = found }
    }
}
