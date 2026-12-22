import AppKit
import WebKit

// The window: a page from the app's own Resources/window folder, drawn by WebKit. It has no network and no storage.
// It asks for things by sending `{do: …}` and gets an answer back; what there is to show is pushed to it.

func windowFolderURL() -> URL? {
    [
        Bundle.main.resourceURL?.appendingPathComponent("window"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("window")
    ].compactMap { $0?.absoluteURL.standardizedFileURL }.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
}

@MainActor
final class AppWindow: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    typealias Answer = @MainActor (_ request: [String: Any]) async throws -> Any?

    let window: NSWindow
    private let web: WKWebView
    private let answer: Answer
    private var page: URL?
    private var isReady = false
    private var parts: [String: String] = [:]
    /// The latest parts on their way to the page.
    private var sending: Task<Void, Never>?
    private var whenReady: [@MainActor () -> Void] = []

    init(answer: @escaping Answer) {
        self.answer = answer
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.isTextInteractionEnabled = true
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1290, height: 820), configuration: configuration)
        window = NSWindow(
            contentRect: web.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "reviewer")
        web.navigationDelegate = self
        web.allowsMagnification = false
        web.underPageBackgroundColor = NSColor(srgbRed: 0.078, green: 0.078, blue: 0.086, alpha: 1)
        window.title = "AI Reviewer"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 860, height: 600)
        window.isReleasedWhenClosed = false
        window.backgroundColor = web.underPageBackgroundColor
        window.contentView = web
        load()
    }

    private func load() {
        guard let folder = windowFolderURL() else {
            fputs("The window's files are missing from the app.\n", stderr)
            return
        }
        isReady = false
        page = folder.appendingPathComponent("index.html")
        web.loadFileURL(page!, allowingReadAccessTo: folder)
    }

    /// Sends the window whichever parts are different from what it has.
    func show(_ latest: [String: String]) {
        let changed = latest.filter { parts[$0.key] != $0.value }
        parts.merge(changed) { _, new in new }
        if isReady, !changed.isEmpty {
            send(changed)
        }
    }

    private func send(_ parts: [String: String]) {
        sending = Task {
            _ = try? await evaluate(
                "show(Object.fromEntries(Object.entries(parts).map(([name, text]) => [name, JSON.parse(text)])))", ["parts": parts]
            )
        }
    }

    /// Runs a line of the page's own code, with values passed as data and never as code.
    func run(_ code: String, _ arguments: [String: Any] = [:]) {
        Task {
            _ = try? await evaluate(code, arguments)
        }
    }

    func evaluate(_ code: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await web.callAsyncJavaScript(code, arguments: arguments, contentWorld: .page)
    }

    func say(_ text: String) {
        run("say(text)", ["text": text])
    }

    func afterLoading(_ next: @escaping @MainActor () -> Void) {
        isReady ? next() : whenReady.append(next)
    }

    func picture(to url: URL) async throws {
        let image = try await web.takeSnapshot(configuration: nil)
        guard let data = image.tiffRepresentation, let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
            throw AIReviewerError.commandFailed("The window could not be drawn")
        }
        try png.write(to: url)
    }

    // MARK: What the page may do

    func userContentController(
        _ controller: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard message.frameInfo.isMainFrame, isThePage(message.frameInfo.request.url),
              let request = message.body as? [String: Any], let action = request["do"] as? String else {
            return (nil, "Not allowed")
        }
        switch action {
        case "ready":
            isReady = true
            if !parts.isEmpty {
                send(parts)
            }
            let waiting = whenReady
            whenReady = []
            waiting.forEach { $0() }
            return (nil, nil)
        case "drag":
            if let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseDragged {
                window.performDrag(with: event)
            }
            return (nil, nil)
        case "zoom":
            window.performZoom(nil)
            return (nil, nil)
        default:
            // The page has how things are now before it has the answer. The other way round, what one change led to
            // could arrive after the next change was made and undo that on the screen.
            do {
                let result = try await answer(request)
                await sending?.value
                return (result ?? NSNull(), nil)
            } catch {
                // The page shows a change before it is saved. This one was not, so it is told how things are.
                send(parts)
                await sending?.value
                if case AIReviewerError.invalidConfig(let message) = error {
                    return (nil, message)
                }
                return (nil, "\(error)")
            }
        }
    }

    private func isThePage(_ url: URL?) -> Bool {
        url?.isFileURL == true && url?.path == page?.path
    }

    /// The page never goes anywhere else: not to a link in a report, and not to a file dropped on it.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame == true && isThePage(action.request.url) ? .allow : .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load()
    }
}
