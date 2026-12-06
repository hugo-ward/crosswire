// Crosswire.app: a native macOS window around the local Crosswire server.
// Starts server.py if it isn't already running and stops it on quit (only if this app started it).
// Articles open in a reading pane on the right, in a clean reader view pulled from the paper's own page
// (⇧⌘R shows the original page). Sign in to each paper once inside the pane; the login is kept between launches.
import Cocoa
import UserNotifications
import WebKit

let serverURL = URL(string: "http://127.0.0.1:8765/")!
let projectDir = (NSHomeDirectory() as NSString).appendingPathComponent("Developer/newsreader")
// Present as Safari so the papers serve their normal pages and allow sign-in.
let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

func isLocal(_ url: URL) -> Bool {
    url.scheme == "about" || url.host == "127.0.0.1" || url.host == "localhost"
}

func symbolButton(_ name: String, _ tip: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let b = NSButton(image: NSImage(systemSymbolName: name, accessibilityDescription: tip)!, target: target, action: action)
    b.bezelStyle = .texturedRounded
    b.isBordered = false
    b.toolTip = tip
    return b
}

// MARK: - Reading pane
//
// Two web views share the pane. `pageView` loads the paper's real page (with your saved sign-in), and
// `readerView` shows the article text pulled out of it, typeset like the rest of Crosswire. If the
// article can't be extracted (a paywall you aren't signed in to, a page that isn't an article), the
// pane shows the original page so you can sign in or read it as-is. ⇧⌘R switches between the two.

let readerScripts: (lib: String, extract: String)? = {
    guard let lib = Bundle.main.url(forResource: "Readability", withExtension: "js"),
          let ex = Bundle.main.url(forResource: "extract", withExtension: "js"),
          let l = try? String(contentsOf: lib, encoding: .utf8),
          let e = try? String(contentsOf: ex, encoding: .utf8) else { return nil }
    return (l, e)
}()

func htmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
     .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

let readerCSS = """
:root { --bg: #fffdf9; --ink: #1d1b18; --muted: #6f6a62; --line: #e4ded4; --accent: #8a3b12;
  --serif: "Iowan Old Style", "Charter", Georgia, ui-serif, serif;
  --sans: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; }
@media (prefers-color-scheme: dark) {
  :root { --bg: #1f1d1a; --ink: #ece7df; --muted: #9a9389; --line: #34302b; --accent: #e39b6b; } }
html { background: var(--bg); }
body { margin: 0; color: var(--ink); font: 19px/1.62 var(--serif); -webkit-font-smoothing: antialiased; }
.cw-page { max-width: 680px; margin: 0 auto; padding: 44px 32px 80px; }
.site { font: 700 12px/1 var(--sans); letter-spacing: .08em; text-transform: uppercase; color: var(--accent); }
h1 { font: 700 34px/1.18 var(--serif); letter-spacing: -0.012em; margin: 12px 0 14px; }
.meta { font: 14px/1.4 var(--sans); color: var(--muted); padding-bottom: 22px; border-bottom: 1px solid var(--line); margin-bottom: 26px; }
.meta b { color: var(--ink); font-weight: 600; }
#body h1, #body h2, #body h3 { font-family: var(--serif); line-height: 1.25; margin: 1.6em 0 .5em; }
#body h1 { font-size: 26px; } #body h2 { font-size: 23px; } #body h3 { font-size: 20px; }
#body p { margin: 0 0 1.05em; }
#body a { color: inherit; text-decoration-color: color-mix(in srgb, var(--accent) 55%, transparent); text-underline-offset: 2px; }
#body a:hover { color: var(--accent); }
#body img, #body video, #body svg, #body picture { max-width: 100%; height: auto; border-radius: 4px; }
#body figure { margin: 1.6em 0; }
#body figcaption, #body figure small { font: 13px/1.45 var(--sans); color: var(--muted); margin-top: 6px; display: block; }
#body blockquote { margin: 1.4em 0; padding: 0 0 0 20px; border-left: 3px solid var(--accent); color: var(--muted); font-style: italic; }
#body ul, #body ol { padding-left: 1.3em; } #body li { margin-bottom: .4em; }
#body pre, #body code { font: 14px/1.5 ui-monospace, Menlo, monospace; }
#body pre { background: color-mix(in srgb, var(--line) 45%, transparent); padding: 12px 14px; border-radius: 6px; overflow-x: auto; }
#body table { border-collapse: collapse; font: 14px/1.4 var(--sans); width: 100%; }
#body td, #body th { border-bottom: 1px solid var(--line); padding: 6px 8px; text-align: left; }
#body hr { border: 0; border-top: 1px solid var(--line); margin: 2em 0; }
footer { margin-top: 44px; padding-top: 18px; border-top: 1px solid var(--line); font: 13px/1.4 var(--sans); color: var(--muted); }
.short { font: 14px/1.45 var(--sans); color: var(--muted); background: color-mix(in srgb, var(--line) 45%, transparent);
  border-radius: 8px; padding: 10px 14px; margin-bottom: 26px; }
.short a, footer a { color: var(--accent); text-decoration: none; font-weight: 600; }
.wait { display: flex; align-items: center; justify-content: center; height: 100vh; font: 14px var(--sans); color: var(--muted); }
"""

final class ReaderController: NSViewController, WKNavigationDelegate, WKUIDelegate {
    var pageView: WKWebView!     // the paper's own page
    var readerView: WKWebView!   // the extracted article
    let titleLabel = NSTextField(labelWithString: "")
    var backButton: NSButton!
    var forwardButton: NSButton!
    var readerButton: NSButton!
    var popups: [NSWindow] = []
    var onClose: (() -> Void)?

    /// The user's choice: show articles in reader view when possible.
    var readerOn = UserDefaults.standard.object(forKey: "readerView") as? Bool ?? true {
        didSet { UserDefaults.standard.set(readerOn, forKey: "readerView"); updateChrome() }
    }
    var showingReader = false
    var article: [String: Any]? = nil  // the extract on screen
    var note = ""                      // why we fell back to the original page
    var token = 0                      // bumps on every new page, so stale extraction attempts stop
    var waitingForPage = false         // reader view wants the next page load extracted
    var signInWatch = false            // showing a paywalled original: switch to reader view once you've signed in

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()  // persistent cookies = stay signed in
        if let s = readerScripts {
            // Readability lives in its own script world: invisible to the page, immune to its CSP
            config.userContentController.addUserScript(
                WKUserScript(source: s.lib, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        pageView = WKWebView(frame: .zero, configuration: config)
        pageView.customUserAgent = safariUA
        pageView.navigationDelegate = self
        pageView.uiDelegate = self
        pageView.allowsBackForwardNavigationGestures = true

        let rconfig = WKWebViewConfiguration()
        rconfig.websiteDataStore = .default()  // images load with the same cookies as the page
        rconfig.defaultWebpagePreferences.allowsContentJavaScript = false  // extracted HTML never runs scripts
        readerView = WKWebView(frame: .zero, configuration: rconfig)
        readerView.navigationDelegate = self
        readerView.uiDelegate = self
        readerView.pageZoom = CGFloat(UserDefaults.standard.object(forKey: "readerZoom") as? Double ?? 1.0)
        readerView.isHidden = true

        backButton = symbolButton("chevron.left", "Back (⌘[)", self, #selector(goBack))
        forwardButton = symbolButton("chevron.right", "Forward (⌘])", self, #selector(goForward))
        readerButton = symbolButton("doc.plaintext", "Reader View (⇧⌘R)", self, #selector(toggleReader))
        let browser = symbolButton("safari", "Open in Browser (⇧⌘O)", self, #selector(openInBrowser))
        let close = symbolButton("xmark", "Close Article (Esc)", self, #selector(closeReader))
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.init(1), for: .horizontal)  // the title takes the spare width, buttons stay at the edges

        let bar = NSStackView(views: [backButton, forwardButton, titleLabel, readerButton, browser, close])
        bar.orientation = .horizontal
        bar.distribution = .fill
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.setHuggingPriority(.defaultLow, for: .horizontal)

        let content = NSView()
        for v in [pageView!, readerView!] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: content.topAnchor),
                                         v.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                                         v.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                                         v.trailingAnchor.constraint(equalTo: content.trailingAnchor)])
        }

        content.setContentHuggingPriority(.init(1), for: .vertical)  // the article takes all the height below the bar
        let divider = NSBox(); divider.boxType = .separator
        let root = NSStackView(views: [bar, divider, content])
        root.orientation = .vertical
        root.spacing = 0
        root.alignment = .leading
        for v in [bar, divider, content] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        bar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        view = root
        updateChrome()
    }

    // MARK: Opening pages

    /// `reader: false` opens the page as-is (sign-in pages), without changing the reader view setting.
    func open(_ url: URL, reader: Bool = true) {
        _ = view
        beginPage(reader: reader)
        pageView.load(URLRequest(url: url))
    }

    /// A new page is coming into `pageView`: in reader mode, cover it with a loading screen and extract it once it loads.
    func beginPage(reader: Bool = true) {
        token += 1
        article = nil
        note = ""
        signInWatch = false
        waitingForPage = reader && readerOn && readerScripts != nil
        if waitingForPage {
            readerView.loadHTMLString("<html><head><style>\(readerCSS)</style></head><body><div class=wait>Loading…</div></body></html>",
                                      baseURL: nil)
            show(reader: true)
            // heavy pages (ads, trackers) can take a long time to report "finished"; start trying after 4 s
            let t = token
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self = self, self.token == t, self.waitingForPage else { return }
                self.extract(t, attempt: 1, early: true)
            }
        } else {
            show(reader: false)
        }
    }

    func show(reader: Bool) {
        showingReader = reader
        readerView.isHidden = !reader
        pageView.isHidden = reader
        updateChrome()
    }

    // MARK: Extraction

    /// `early`: the page hasn't finished loading yet, so only take a usable article; otherwise wait for the load.
    func extract(_ t: Int, attempt: Int, early: Bool = false) {
        guard t == token, let s = readerScripts else { return }
        waitingForPage = false
        pageView.evaluateJavaScript(s.extract, in: nil, in: .defaultClient) { [weak self] result in
            guard let self = self, t == self.token else { return }
            var a: [String: Any]? = nil
            if case .success(let v) = result, let json = v as? String {
                a = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            }
            let status = a?["status"] as? String ?? "none"
            if early && status != "ok" {
                // not readable yet: keep trying every 2 s while the page is still loading, and once more when it finishes
                self.waitingForPage = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if t == self.token, self.waitingForPage, self.pageView.isLoading { self.extract(t, attempt: 1, early: true) }
                }
                return
            }
            switch status {
            case "ok":
                self.render(a!, t)
            case "pending" where attempt < 8, "none" where attempt < 4:
                // still loading, or the site is confirming your subscription: look again shortly
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.extract(t, attempt: attempt + 1) }
            default:
                self.note = status == "none" ? "" : "Sign in to read this in reader view"
                self.signInWatch = status != "none"
                self.show(reader: false)
            }
        }
    }

    /// While a paywalled article shows as the original page, every page load in the sign-in flow checks whether
    /// the full article is now readable, and if so switches to reader view; otherwise the page stays as it is.
    func afterSignIn(_ t: Int) {
        guard let s = readerScripts else { return }
        for delay in [0.0, 2.0] {  // NYT confirms access a moment after loading
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, t == self.token, self.signInWatch, !self.showingReader else { return }
                self.pageView.evaluateJavaScript(s.extract, in: nil, in: .defaultClient) { r in
                    guard t == self.token, self.signInWatch, case .success(let v) = r, let json = v as? String,
                          let a = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                          a["status"] as? String == "ok" else { return }
                    self.signInWatch = false
                    self.note = ""
                    self.render(a, t)
                }
            }
        }
    }

    func render(_ a: [String: Any], _ t: Int) {
        let words = a["words"] as? Int ?? 0
        if let old = article {
            // already showing this article: only swap in the body if the page has since loaded more of it
            if words > (old["words"] as? Int ?? 0) + 40, let body = a["content"] as? String,
               let js = try? JSONSerialization.data(withJSONObject: [body]),
               let arr = String(data: js, encoding: .utf8) {
                article = a
                readerView.evaluateJavaScript("document.getElementById('body').innerHTML = \(arr)[0]")
            }
            return
        }
        do {
            article = a
            let s = { (k: String) in htmlEscape(a[k] as? String ?? "") }
            let mins = max(1, Int((Double(words) / 230).rounded()))
            let meta = [s("byline").isEmpty ? "" : "<b>\(s("byline"))</b>", s("date"), "\(mins) min read"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            let site = s("site").isEmpty ? htmlEscape(pageView.url?.host?.replacingOccurrences(of: "www.", with: "") ?? "") : s("site")
            let html = """
            <!doctype html><html lang="\(s("lang"))" dir="\(s("dir").isEmpty ? "auto" : s("dir"))"><head><meta charset="utf-8">
            <title>\(s("title"))</title><style>\(readerCSS)</style></head><body><div class="cw-page">
            <div class="site">\(site)</div><h1>\(s("title"))</h1><div class="meta">\(meta)</div>
            \(words < 150 ? "<div class=\"short\">This may be only a preview. If it stops short, <a href=\"crosswire:original\">view the original page</a> and sign in.</div>" : "")
            <article id="body">\(a["content"] as? String ?? "")</article>
            <footer>Reader view of the page at \(site). <a href="crosswire:original">View original page →</a></footer>
            </div></body></html>
            """
            readerView.loadHTMLString(html, baseURL: pageView.url)
            show(reader: true)
        }
        // sites that confirm your subscription after loading (NYT) fill in the rest of the text later
        for delay in [2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.token == t, self.showingReader, let s = readerScripts else { return }
                self.pageView.evaluateJavaScript(s.extract, in: nil, in: .defaultClient) { r in
                    guard self.token == t, case .success(let v) = r, let json = v as? String,
                          let a = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                          a["status"] as? String == "ok" else { return }
                    self.render(a, t)
                }
            }
        }
    }

    // MARK: Toolbar

    func updateChrome() {
        guard backButton != nil else { return }
        backButton.isEnabled = pageView.canGoBack
        forwardButton.isEnabled = pageView.canGoForward
        readerButton.isEnabled = readerScripts != nil
        readerButton.contentTintColor = showingReader ? .controlAccentColor : nil
        readerButton.toolTip = showingReader ? "Show Original Page (⇧⌘R)" : "Reader View (⇧⌘R)"
        let host = pageView.url?.host?.replacingOccurrences(of: "www.", with: "") ?? ""
        let title = (showingReader ? article?["title"] as? String : nil) ?? pageView.title ?? ""
        if pageView.isLoading && title.isEmpty && article == nil {
            titleLabel.stringValue = "Loading \(host)…"
        } else {
            titleLabel.stringValue = [host, title, showingReader ? "" : note].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    @objc func goBack() { if pageView.canGoBack { beginPage(); pageView.goBack() } }
    @objc func goForward() { if pageView.canGoForward { beginPage(); pageView.goForward() } }
    @objc func openInBrowser() { if let u = pageView.url { NSWorkspace.shared.open(u) } }
    @objc func closeReader() {
        token += 1
        signInWatch = false
        waitingForPage = false
        article = nil
        pageView.loadHTMLString("", baseURL: nil)
        readerView.loadHTMLString("", baseURL: nil)
        onClose?()
    }

    /// ⇧⌘R: switch this article between reader view and the original page, and remember the choice.
    @objc func toggleReader() {
        guard readerScripts != nil else { return }
        signInWatch = false
        if showingReader {
            readerOn = false
            token += 1
            show(reader: false)
        } else {
            readerOn = true
            note = ""
            if article != nil { show(reader: true) }  // already extracted
            else if pageView.url != nil, !pageView.isLoading { extract(token, attempt: 1) }
            else { waitingForPage = true }
        }
    }

    func zoom(_ factor: CGFloat?) {
        readerView.pageZoom = factor.map { min(2.0, max(0.7, readerView.pageZoom * $0)) } ?? 1.0
        UserDefaults.standard.set(Double(readerView.pageZoom), forKey: "readerZoom")
    }

    // MARK: Navigation

    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard w === readerView, let url = action.request.url else { return decisionHandler(.allow) }
        if url.scheme == "crosswire" {  // the "View original page" link
            token += 1
            show(reader: false)
            return decisionHandler(.cancel)
        }
        if action.navigationType == .linkActivated {
            // same-page anchors (footnotes) scroll; any other link opens in the pane
            if url.fragment != nil, url.absoluteString.split(separator: "#").first == pageView.url?.absoluteString.split(separator: "#").first {
                return decisionHandler(.allow)
            }
            open(url)
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { updateChrome() }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) { updateChrome() }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        if w === pageView, waitingForPage { extract(token, attempt: 1) }
        else if w === pageView, signInWatch, !showingReader { afterSignIn(token) }
        updateChrome()
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { pageFailed(w, e) }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { pageFailed(w, e) }
    func pageFailed(_ w: WKWebView, _ e: Error) {
        // a load replaced by the next one isn't a failure; a real one shows the page's own error, not endless "Loading…"
        let err = e as NSError
        let replaced = (err.domain == NSURLErrorDomain && err.code == NSURLErrorCancelled)
                       || (err.domain == "WebKitErrorDomain" && err.code == 102)
        if w === pageView, waitingForPage, !replaced { waitingForPage = false; show(reader: false) }
        updateChrome()
    }

    // Links that want a new window: real popups (e.g. "Sign in with Google/Apple") get a small
    // window so the sign-in flow can finish; plain target=_blank links stay in the pane.
    func webView(_ w: WKWebView, createWebViewWith config: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let isPopup = windowFeatures.width != nil || windowFeatures.height != nil
        if !isPopup || w === readerView {
            if let u = action.request.url { open(u) }
            return nil
        }
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: config)
        popup.customUserAgent = safariUA
        popup.uiDelegate = self
        let win = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
                           backing: .buffered, defer: false)
        win.contentView = popup
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        popups.append(win)
        return popup
    }

    func webViewDidClose(_ w: WKWebView) {
        popups.removeAll { win in
            if win.contentView === w { win.close(); return true }
            return false
        }
    }

    override func observeValue(forKeyPath k: String?, of o: Any?, change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) { updateChrome() }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate,
                         UNUserNotificationCenterDelegate {
    var window: NSWindow!
    var listView: WKWebView!
    let reader = ReaderController()
    let split = NSSplitViewController()
    var readerItem: NSSplitViewItem!
    var server: Process?
    var lastNotification: Int? = nil
    var notificationsAllowed = false

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        listView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        listView.navigationDelegate = self
        listView.uiDelegate = self

        let listVC = NSViewController(); listVC.view = listView
        let listItem = NSSplitViewItem(viewController: listVC)
        listItem.minimumThickness = 420
        readerItem = NSSplitViewItem(viewController: reader)
        readerItem.minimumThickness = 460
        readerItem.canCollapse = true
        readerItem.isCollapsed = true
        split.addSplitViewItem(listItem)
        split.addSplitViewItem(readerItem)
        split.splitView.dividerStyle = .thin
        split.splitView.autosaveName = "CrosswireSplit"
        reader.onClose = { [weak self] in self?.setReader(open: false) }
        _ = reader.view
        reader.pageView.addObserver(reader, forKeyPath: "title", options: .new, context: nil)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 920),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Crosswire"
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1440, height: 920))
        window.center()
        window.setFrameAutosaveName("CrosswireMain")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        showMessage("Starting Crosswire…")
        DispatchQueue.global().async {
            if !self.serverIsUp() { self.startServer() }
            for _ in 0..<60 {  // wait up to ~15 s for the server
                if self.serverIsUp() {
                    DispatchQueue.main.async {
                        self.listView.load(URLRequest(url: serverURL))
                        self.startNotifications()
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            DispatchQueue.main.async {
                self.showMessage("Couldn't start the server. Check \(projectDir)/server.log")
            }
        }
    }

    func setReader(open: Bool) {
        guard readerItem.isCollapsed == open else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            readerItem.animator().isCollapsed = !open
        }
        if open {
            // give the article ~58% of the window the first time it opens
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                let w = self.split.splitView.bounds.width
                if self.reader.view.frame.width < 480 {
                    self.split.splitView.setPosition(w * 0.42, ofDividerAt: 0)
                }
            }
        }
    }

    func showArticle(_ url: URL) {
        reader.open(url)
        setReader(open: true)
    }

    func serverIsUp() -> Bool {
        var req = URLRequest(url: serverURL.appendingPathComponent("api/status"))
        req.timeoutInterval = 1
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            ok = (resp as? HTTPURLResponse)?.statusCode == 200
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return ok
    }

    func startServer() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["server.py"]
        p.currentDirectoryURL = URL(fileURLWithPath: projectDir)
        let logPath = (projectDir as NSString).appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let log = FileHandle(forWritingAtPath: logPath) {
            p.standardOutput = log
            p.standardError = log
        }
        do { try p.run(); server = p } catch { NSLog("Crosswire: failed to start server: \(error)") }
    }

    func applicationWillTerminate(_ note: Notification) { server?.terminate() }

    // MARK: Notifications
    // The server queues breaking stories and new coverage of followed topics; the app polls and shows them.

    func startNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { ok, err in
            self.notificationsAllowed = ok
            NSLog("Crosswire: notification permission \(ok ? "granted" : "not granted") \(err.map { "\($0)" } ?? "")")
        }
        pollNotifications()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in self.pollNotifications() }
    }

    func pollNotifications() {
        var comps = URLComponents(url: serverURL.appendingPathComponent("api/notifications"), resolvingAgainstBaseURL: false)!
        if let last = lastNotification { comps.queryItems = [URLQueryItem(name: "after", value: String(last))] }
        URLSession.shared.dataTask(with: comps.url!) { data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let items = obj["items"] as? [[String: Any]] ?? []
            DispatchQueue.main.async {
                if self.lastNotification == nil {  // first poll: start from now, don't replay old alerts
                    self.lastNotification = obj["latest"] as? Int ?? 0
                    return
                }
                for item in items {
                    if let id = item["id"] as? Int { self.lastNotification = max(self.lastNotification ?? 0, id) }
                    self.show(title: item["title"] as? String ?? "Crosswire", body: item["body"] as? String ?? "",
                              url: item["url"] as? String)
                }
            }
        }.resume()
    }

    func show(title: String, body: String, url: String?) {
        if notificationsAllowed {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            if let url = url { content.userInfo = ["url": url] }
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } else {  // notifications not allowed for the app: fall back to a plain system notification
            let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            NSAppleScript(source: "display notification \"\(esc(body))\" with title \"\(esc(title))\"")?.executeAndReturnError(nil)
        }
    }

    // show banners even while Crosswire is in front
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    // clicking a notification opens that article in the reading pane
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if let s = r.notification.request.content.userInfo["url"] as? String, let u = URL(string: s) { showArticle(u) }
        reloadList(nil)
        done()
    }

    // MARK: Server restart (picks up code changes; the server also restarts itself when its files change)

    @objc func restartServer(_ sender: Any?) {
        showMessage("Restarting the server…")
        var req = URLRequest(url: serverURL.appendingPathComponent("api/restart"))
        req.httpMethod = "POST"
        URLSession.shared.dataTask(with: req) { _, _, _ in
            Thread.sleep(forTimeInterval: 1.0)
            for _ in 0..<60 {
                if self.serverIsUp() { DispatchQueue.main.async { self.reloadList(nil) }; return }
                Thread.sleep(forTimeInterval: 0.25)
            }
            DispatchQueue.main.async { self.showMessage("The server didn't come back. Check \(projectDir)/server.log") }
        }.resume()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func showMessage(_ text: String) {
        listView.loadHTMLString("""
        <html><body style="font:15px -apple-system;color:#888;display:flex;align-items:center;justify-content:center;height:100vh;margin:0">
        \(text)</body></html>
        """, baseURL: nil)
    }

    // Story list: article links go to the reading pane instead of leaving the app.
    func webView(_ w: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, !isLocal(url) {
            showArticle(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ w: WKWebView, createWebViewWith config: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { showArticle(url) }
        return nil
    }

    @objc func reloadList(_ sender: Any?) { listView.load(URLRequest(url: serverURL)) }
    @objc func testNotification(_ sender: Any?) {
        UNUserNotificationCenter.current().getNotificationSettings { st in
            NSLog("Crosswire: notification settings auth=\(st.authorizationStatus.rawValue) alert=\(st.alertSetting.rawValue)")
        }
        show(title: "Crosswire", body: "Notifications are working. Big breaking news will show up like this.", url: nil)
    }
    @objc func closeArticle(_ sender: Any?) { if !readerItem.isCollapsed { reader.closeReader() } }
    @objc func articleBack(_ sender: Any?) { reader.goBack() }
    @objc func articleForward(_ sender: Any?) { reader.goForward() }
    @objc func articleInBrowser(_ sender: Any?) { reader.openInBrowser() }
    @objc func articleReader(_ sender: Any?) { reader.toggleReader() }
    // Sign in to a paper inside the pane: the login is stored with the pane, separately from your browser's.
    @objc func signIn(_ sender: NSMenuItem) {
        guard let u = sender.representedObject as? URL else { return }
        reader.open(u, reader: false)
        setReader(open: true)
    }
    @objc func textBigger(_ sender: Any?) { reader.zoom(1.1) }
    @objc func textSmaller(_ sender: Any?) { reader.zoom(1 / 1.1) }
    @objc func textActual(_ sender: Any?) { reader.zoom(nil) }

    func buildMenu() {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(); main.addItem(holder)
            let m = NSMenu(title: title); items.forEach { m.addItem($0) }
            holder.submenu = m
            if title == "Window" { NSApp.windowsMenu = m }
        }
        func item(_ t: String, _ a: Selector?, _ k: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        menu("Crosswire", [item("Hide Crosswire", #selector(NSApplication.hide(_:)), "h"), .separator(),
                           item("Quit Crosswire", #selector(NSApplication.terminate(_:)), "q")])
        menu("Edit", [item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]),
                      .separator(), item("Cut", #selector(NSText.cut(_:)), "x"),
                      item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"),
                      item("Select All", #selector(NSText.selectAll(_:)), "a")])
        menu("View", [item("Reload Stories", #selector(reloadList(_:)), "r"),
                      item("Send Test Notification", #selector(testNotification(_:)), ""),
                      item("Restart Server", #selector(restartServer(_:)), "r", [.command, .option])])
        menu("Article", [item("Back", #selector(articleBack(_:)), "["),
                         item("Forward", #selector(articleForward(_:)), "]"),
                         item("Reader View / Original Page", #selector(articleReader(_:)), "r", [.command, .shift]),
                         item("Open in Browser", #selector(articleInBrowser(_:)), "o", [.command, .shift]),
                         .separator(),
                         item("Bigger Text", #selector(textBigger(_:)), "+"),
                         item("Smaller Text", #selector(textSmaller(_:)), "-"),
                         item("Actual Size", #selector(textActual(_:)), "0"),
                         .separator(),
                         item("Close Article", #selector(closeArticle(_:)), "\u{1b}", [])])
        let papers = [("Financial Times", "https://accounts.ft.com/login"),
                      ("The Wall Street Journal", "https://www.wsj.com/client/login"),
                      ("The New York Times", "https://myaccount.nytimes.com/auth/login")]
        menu("Accounts", papers.map { name, url in
            let i = item("Sign In to \(name)…", #selector(signIn(_:)), "")
            i.representedObject = URL(string: url)
            return i
        })
        menu("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                        item("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
