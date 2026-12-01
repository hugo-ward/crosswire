// Crosswire.app: a native macOS window around the local Crosswire server.
// Starts server.py if it isn't already running and stops it on quit (only if this app started it).
// Articles open in a reading pane on the right, showing the paper's own page. Sign in to each paper
// once inside the pane; the login is kept between launches.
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

final class ReaderController: NSViewController, WKNavigationDelegate, WKUIDelegate {
    var webView: WKWebView!
    let titleLabel = NSTextField(labelWithString: "")
    var backButton: NSButton!
    var forwardButton: NSButton!
    var popups: [NSWindow] = []
    var onClose: (() -> Void)?

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()  // persistent cookies = stay signed in
        webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = safariUA
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true

        backButton = symbolButton("chevron.left", "Back (⌘[)", self, #selector(goBack))
        forwardButton = symbolButton("chevron.right", "Forward (⌘])", self, #selector(goForward))
        let browser = symbolButton("safari", "Open in Browser (⇧⌘O)", self, #selector(openInBrowser))
        let close = symbolButton("xmark", "Close Article (Esc)", self, #selector(closeReader))
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bar = NSStackView(views: [backButton, forwardButton, titleLabel, browser, close])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.setHuggingPriority(.defaultLow, for: .horizontal)

        let divider = NSBox(); divider.boxType = .separator
        let root = NSStackView(views: [bar, divider, webView])
        root.orientation = .vertical
        root.spacing = 0
        root.alignment = .leading
        for v in [bar, divider, webView!] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        bar.heightAnchor.constraint(equalToConstant: 34).isActive = true
        view = root
        updateChrome()
    }

    func open(_ url: URL) {
        _ = view
        webView.load(URLRequest(url: url))
    }

    func updateChrome() {
        backButton.isEnabled = webView.canGoBack
        forwardButton.isEnabled = webView.canGoForward
        let host = webView.url?.host?.replacingOccurrences(of: "www.", with: "") ?? ""
        let title = webView.title ?? ""
        titleLabel.stringValue = webView.isLoading && title.isEmpty ? "Loading \(host)…"
                                 : [host, title].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @objc func goBack() { webView.goBack() }
    @objc func goForward() { webView.goForward() }
    @objc func openInBrowser() { if let u = webView.url { NSWorkspace.shared.open(u) } }
    @objc func closeReader() {
        webView.loadHTMLString("", baseURL: nil)
        onClose?()
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { updateChrome() }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) { updateChrome() }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { updateChrome() }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { updateChrome() }

    // Links that want a new window: real popups (e.g. "Sign in with Google/Apple") get a small
    // window so the sign-in flow can finish; plain target=_blank links stay in the pane.
    func webView(_ w: WKWebView, createWebViewWith config: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let isPopup = windowFeatures.width != nil || windowFeatures.height != nil
        if !isPopup {
            if let u = action.request.url { w.load(URLRequest(url: u)) }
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
        reader.webView.addObserver(reader, forKeyPath: "title", options: .new, context: nil)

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
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in self.notificationsAllowed = ok }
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
    @objc func closeArticle(_ sender: Any?) { if !readerItem.isCollapsed { reader.closeReader() } }
    @objc func articleBack(_ sender: Any?) { reader.goBack() }
    @objc func articleForward(_ sender: Any?) { reader.goForward() }
    @objc func articleInBrowser(_ sender: Any?) { reader.openInBrowser() }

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
                      item("Restart Server", #selector(restartServer(_:)), "r", [.command, .option])])
        menu("Article", [item("Back", #selector(articleBack(_:)), "["),
                         item("Forward", #selector(articleForward(_:)), "]"),
                         item("Open in Browser", #selector(articleInBrowser(_:)), "o", [.command, .shift]),
                         .separator(),
                         item("Close Article", #selector(closeArticle(_:)), "\u{1b}", [])])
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
