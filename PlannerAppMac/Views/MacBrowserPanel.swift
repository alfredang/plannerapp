import SwiftUI
import AppKit
import WebKit
import UniformTypeIdentifiers
import Combine

/// Planner's page viewer. `shared` keeps the agents' reports list and shows pages (reports,
/// item pages, `planner://browse`) in its own window (`PageWindow`), not in the agent panel.
/// Embedded copies show a page inside a pane (Goals and Ideas). All share one cookie store, so
/// a claude.ai sign-in works in each.
@MainActor
final class AgentBrowser: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let shared = AgentBrowser(isMain: true)

    /// A browser for a page shown inside a pane (Goals and Ideas): same rendering and Reply
    /// boxes, but it stays on its page, so links open in the page window instead.
    static func makeEmbedded() -> AgentBrowser { AgentBrowser(isMain: false, isEmbedded: true) }

    let id = UUID()

    /// Where agents drop report pages, plus an optional `index.json` manifest (newest first).
    nonisolated static var reportsURL: URL { HermesBridge.workspaceURL.appendingPathComponent("reports", isDirectory: true) }

    let webView: WKWebView
    @Published var addressText = ""
    @Published var pageTitle = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published private(set) var hasPage = false
    @Published private(set) var reports: [Report] = []

    struct Report: Identifiable, Decodable {
        var file: String
        var title: String?
        var agent: String?
        var date: String?
        var summary: String?
        var url: String?
        var modified: Int?
        var id: String { file }
        var displayTitle: String { ReportPresentation.title(title ?? file.replacingOccurrences(of: ".html", with: "")) }
    }

    private var observations: [NSKeyValueObservation] = []
    private var folderWatch: DispatchSourceFileSystemObject?

    /// Window title: the page's title, else its host or file name.
    var tabTitle: String {
        if !pageTitle.isEmpty { return pageTitle }
        guard hasPage, let url = webView.url else { return "Planner Pages" }
        return url.isFileURL ? url.lastPathComponent : (url.host ?? url.absoluteString)
    }

    private let isMain: Bool
    private let isEmbedded: Bool

    private init(isMain: Bool, isEmbedded: Bool = false) {
        self.isMain = isMain
        self.isEmbedded = isEmbedded
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // persistent: a claude.ai sign-in sticks
        config.preferences.javaScriptCanOpenWindowsAutomatically = true   // sign-in popups
        // Reply boxes on report cards: the page script posts Alfred's answer here and the
        // agents read it back on their next run (see `saveReply`). Script and handler live
        // in a private content world: sign-in popups reuse this configuration, and Google
        // stalls a sign-in that can see `window.webkit.messageHandlers` (an embedded app).
        config.userContentController.addUserScript(
            WKUserScript(source: Self.replyScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                         in: Self.replyWorld))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(ReplyHandlerProxy(self), contentWorld: Self.replyWorld, name: "reply")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // Present as Safari so sign-in pages (claude.ai, Google) don't reject an embedded view.
        webView.customUserAgent = Self.safariUserAgent
        observations = [
            webView.observe(\.canGoBack) { [weak self] v, _ in Task { @MainActor in self?.canGoBack = v.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] v, _ in Task { @MainActor in self?.canGoForward = v.canGoForward } },
            webView.observe(\.isLoading) { [weak self] v, _ in Task { @MainActor in self?.isLoading = v.isLoading } },
            webView.observe(\.title) { [weak self] v, _ in Task { @MainActor in self?.pageTitle = v.title ?? "" } },
            webView.observe(\.url) { [weak self] v, _ in
                Task { @MainActor in
                    // about:blank is what `clear()` leaves behind — not a page.
                    guard let self, let url = v.url, url.absoluteString != "about:blank" else { return }
                    self.hasPage = true
                    self.addressText = url.isFileURL ? url.path : url.absoluteString
                }
            },
        ]
        guard isMain else { return }
        try? FileManager.default.createDirectory(at: Self.reportsURL, withIntermediateDirectories: true)
        reloadReports()
        watchReportsFolder()
    }

    // MARK: - Replies to the agents

    /// One JSON object per line: {ts, page, item, text}. The Digital Workforce agents read
    /// this file at the start of every run and treat it as Alfred's answers.
    nonisolated static var repliesURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("DigitalWorkforce/replies/replies.jsonl")
    }

    /// The agents' immediate answers to those replies: {ts, page, item, replyTs, agent, text}.
    nonisolated static var answersURL: URL {
        repliesURL.deletingLastPathComponent().appendingPathComponent("answers.jsonl")
    }

    /// Runs the report's agent on one reply and prints its answer (see the script's header).
    nonisolated static var answerScriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("DigitalWorkforce/bin/answer-reply-worker.py")
    }

    /// Replies whose agent is still working, by reply ts.
    private var pendingAnswers: Set<String> = []

    private static func readJSONL(_ url: URL) -> [[String: String]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String]
        }
    }

    private static func appendJSONL(_ record: [String: String], to url: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(data); handle.write(Data("\n".utf8)); try? handle.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: url)
        }
    }

    /// "2026-10-10-oracle-updates.html" → "Oracle" — the agent that wrote the page.
    nonisolated static func agentName(forPage page: String) -> String {
        var name = (page as NSString).deletingPathExtension
        if name.range(of: #"^\d{4}-\d{2}-\d{2}-"#, options: .regularExpression) != nil {
            name = String(name.dropFirst(11))
        }
        return (name.split(separator: "-").first.map(String.init) ?? "agent").capitalized
    }

    /// The page's replies, each with its agent's answer (or `pending`) merged in.
    private func savedReplies(forPage page: String) -> [[String: String]] {
        let answers = Self.readJSONL(Self.answersURL).filter { $0["page"] == page }
        let agent = Self.agentName(forPage: page)
        return Self.readJSONL(Self.repliesURL).filter { $0["page"] == page }.map { reply in
            var r = reply
            r["agent"] = agent
            if let ts = reply["ts"] {
                if let a = answers.last(where: { $0["replyTs"] == ts }) {
                    r["answer"] = a["text"]
                    r["agent"] = a["agent"] ?? agent
                }
                else if pendingAnswers.contains(ts) { r["pending"] = "1" }
            }
            return r
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url, url.isFileURL, url.pathExtension.lowercased() == "html",
              let data = try? JSONSerialization.data(withJSONObject: savedReplies(forPage: url.lastPathComponent)),
              let json = String(data: data, encoding: .utf8) else { return }
        let agent = Self.agentName(forPage: url.lastPathComponent)
        webView.evaluateJavaScript("window.__plAgent = '\(agent)'; if (window.__plShow) window.__plShow(\(json));",
                                   in: nil, in: Self.replyWorld)
        resumeUnansweredReplies(forPage: url.lastPathComponent)
    }

    /// Recover recent replies after a restart; the worker prevents duplicate runs.
    private func resumeUnansweredReplies(forPage page: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallback = ISO8601DateFormatter()
        for reply in savedReplies(forPage: page) {
            guard reply["answer"] == nil, let ts = reply["ts"], !pendingAnswers.contains(ts),
                  let date = formatter.date(from: ts) ?? fallback.date(from: ts),
                  date > Date().addingTimeInterval(-86_400),
                  let item = reply["item"], let text = reply["text"] else { continue }
            let thread = savedReplies(forPage: page).filter { $0["item"] == item && $0["ts"] != ts }
                .map { "Alfred: \($0["text"] ?? "")" + ($0["answer"].map { "\nAgent: \($0)" } ?? "") }
                .joined(separator: "\n")
            askAgent(page: page, item: item, text: text, replyTs: ts, thread: thread)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: String],
              let page = body["page"], let item = body["item"],
              let text = body["text"]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        let ts = body["ts"] ?? ISO8601DateFormatter().string(from: Date())
        // The thread so far on this card, so a follow-up reads as a conversation.
        let thread = savedReplies(forPage: page).filter { $0["item"] == item }.map { r in
            "Alfred: \(r["text"] ?? "")" + (r["answer"].map { "\n\(r["agent"] ?? "Agent"): \($0)" } ?? "")
        }.joined(separator: "\n")
        Self.appendJSONL(["ts": ts, "page": page, "item": item, "text": text], to: Self.repliesURL)
        askAgent(page: page, item: item, text: text, replyTs: ts, thread: thread)
    }

    /// Runs the report's agent on the reply right away and shows its answer under it.
    private func askAgent(page: String, item: String, text: String, replyTs: String, thread: String) {
        let script = Self.answerScriptURL
        guard FileManager.default.fileExists(atPath: script.path) else {
            deliver(page: page, replyTs: replyTs, answer: nil,
                    note: "Saved. The agents will pick this up on their next run.")
            return
        }
        pendingAnswers.insert(replyTs)
        let agent = Self.agentName(forPage: page)
        deliver(page: page, replyTs: replyTs, answer: nil, note: "⏳ \(agent) is checking the next move…")
        Task.detached {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            task.arguments = [script.path, page, item, text, replyTs]
            var env = ProcessInfo.processInfo.environment
            env["THREAD"] = thread
            task.environment = env
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            var output = ""
            var didRun = false
            if (try? task.run()) != nil {
                didRun = true
                // A stuck agent run shouldn't leave the card "checking…" forever.
                let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: timeout)
                output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                task.waitUntilExit()
                timeout.cancel()
            }
            let answer = didRun && task.terminationStatus == 0 ? output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            await MainActor.run {
                self.pendingAnswers.remove(replyTs)
                if answer.isEmpty {
                    self.deliver(page: page, replyTs: replyTs, answer: nil,
                                 note: "\(agent) couldn't answer just now. Saved for the next run.")
                } else {
                    self.deliver(page: page, replyTs: replyTs, answer: answer, note: nil)
                }
            }
        }
    }

    /// Shows an answer (or a status note) under the reply, if that page is still open.
    private func deliver(page: String, replyTs: String, answer: String?, note: String?) {
        let agent = Self.readJSONL(Self.answersURL).last(where: { $0["page"] == page && $0["replyTs"] == replyTs })?["agent"]
            ?? Self.agentName(forPage: page)
        guard webView.url?.lastPathComponent == page,
              let data = try? JSONSerialization.data(withJSONObject: [
                  "ts": replyTs, "agent": agent, "answer": answer ?? "", "note": note ?? "",
              ]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("if (window.__plAnswer) window.__plAnswer(\(json));",
                                   in: nil, in: Self.replyWorld)
    }

    /// The isolated JavaScript world the reply script runs in (it shares the page's DOM,
    /// not its globals), so web pages never see Planner's message handler.
    private static let replyWorld = WKContentWorld.world(name: "PlannerReplies")

    /// Adds a reply thread under every card (`.item`) of a report page: Alfred's replies,
    /// each followed by the agent's answer once it arrives.
    private static let replyScript = """
    (function () {
      if (!location.pathname.endsWith('.html') || location.protocol !== 'file:') return;
      var page = location.pathname.split('/').pop();
      var st = document.createElement('style');
      st.textContent = '.pl-reply{grid-column:2;font:13px -apple-system,sans-serif;margin:0}.pl-link{color:#3949c8;cursor:pointer;font-weight:600;font-size:12px;background:none;border:0;padding:0}.pl-form{display:none;gap:6px;margin-top:4px}.pl-form.open{display:flex}.pl-form input{flex:1;min-width:0;padding:4px 8px;border:1px solid #c9ced6;border-radius:6px;font:inherit}.pl-form button{padding:4px 12px;border:0;border-radius:6px;background:#3949c8;color:#fff;font:600 12px -apple-system,sans-serif;cursor:pointer}.pl-saved{margin-top:3px;padding:3px 8px;border-radius:6px;background:#e8f4ec;color:#1d5c34;font-size:12px;white-space:pre-wrap}.pl-ans{margin-top:3px;padding:5px 8px;border-radius:6px;background:#eef0fb;color:#1f2a5c;font-size:12.5px;line-height:1.45;white-space:pre-wrap}.pl-ans b{color:#3949c8}.pl-wait{margin-top:3px;font-size:12px;color:#6b7280;font-style:italic}';
      document.head.appendChild(st);
      function key(el) { return (el.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 90); }
      function answerEl(agent, text) {
        var d = document.createElement('div'); d.className = 'pl-ans';
        var b = document.createElement('b'); b.textContent = agent + ': ';
        d.appendChild(b); d.appendChild(document.createTextNode(text)); return d;
      }
      function waitEl(text) { var d = document.createElement('div'); d.className = 'pl-wait'; d.textContent = text; return d; }
      window.__plAnswer = function (a) {
        var slot = document.querySelector('[data-pl-ts="' + a.ts + '"]'); if (!slot) return;
        slot.textContent = '';
        slot.appendChild(a.answer ? answerEl(a.agent, a.answer) : waitEl(a.note));
      };
      window.__plShow = function (saved) {
        document.querySelectorAll('.item').forEach(function (el) {
          if (el.querySelector('.pl-reply') || el.closest('.exec')) return;
          var k = key(el), box = document.createElement('div'); box.className = 'pl-reply';
          var link = document.createElement('button'); link.className = 'pl-link'; link.textContent = '💬 Reply';
          var form = document.createElement('div'); form.className = 'pl-form';
          var ta = document.createElement('input'); ta.placeholder = 'Reply or ask a follow-up…';
          var btn = document.createElement('button'); btn.textContent = 'Send';
          var out = document.createElement('div');
          link.onclick = function () { form.classList.toggle('open'); if (form.classList.contains('open')) ta.focus(); };
          function note(r) {
            var d = document.createElement('div'); d.className = 'pl-saved'; d.textContent = 'You: ' + r.text; out.appendChild(d);
            var slot = document.createElement('div'); slot.setAttribute('data-pl-ts', r.ts || ''); out.appendChild(slot);
            if (r.answer) slot.appendChild(answerEl(r.agent, r.answer));
            else if (r.pending) slot.appendChild(waitEl('⏳ ' + r.agent + ' is checking…'));
          }
          saved.filter(function (r) { return r.item === k; }).forEach(note);
          function send() {
            var t = ta.value.trim(); if (!t) return;
            var ts = new Date().toISOString();
            window.webkit.messageHandlers.reply.postMessage({ page: page, item: k, text: t, ts: ts });
            note({ text: t, ts: ts, pending: '1', agent: window.__plAgent || 'Agent' });
            ta.value = ''; form.classList.remove('open');
          }
          btn.onclick = send;
          ta.onkeydown = function (e) { if (e.key === 'Enter') send(); };
          form.appendChild(ta); form.appendChild(btn);
          box.appendChild(out); box.appendChild(link); box.appendChild(form); el.appendChild(box);
        });
      };
    })();
    """

    // MARK: - Opening

    /// Opens a URL (web or file) and brings the page window forward. `readAccess` widens what
    /// a local page may load or link to (default: its own folder).
    func open(_ url: URL, readAccess: URL? = nil) {
        if !isEmbedded { PageWindow.show(self) }
        if url.isFileURL {
            // Agent reports are often HTML fragments with no <meta charset>; WebKit then
            // reads local files as Latin-1 and emoji/dashes turn into "ðŸ…" mojibake.
            // Load those as UTF-8 explicitly.
            if ["html", "htm"].contains(url.pathExtension.lowercased()),
               let data = try? Data(contentsOf: url),
               !String(decoding: data.prefix(2048), as: UTF8.self).lowercased().contains("charset") {
                webView.load(data, mimeType: "text/html", characterEncodingName: "utf-8", baseURL: url)
            } else {
                webView.loadFileURL(url, allowingReadAccessTo: readAccess ?? url.deletingLastPathComponent())
            }
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func open(report: Report) {
        // Mac-only pages are listed as "../people/updates/<file>"; resolve the "..".
        open(Self.reportsURL.appendingPathComponent(report.file).standardizedFileURL)
    }

    /// Mac-only report pages (the Weekly HR Brief): personal data, so they live in the private
    /// `people/updates/` folder with their own index, which UpdatesSync never reads (no iCloud, no iPhone).
    nonisolated static var localUpdatesURL: URL {
        HermesBridge.workspaceURL.appendingPathComponent("people/updates", isDirectory: true)
    }

    private func localReports() -> [Report] {
        let dir = Self.localUpdatesURL
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
              let list = try? JSONDecoder().decode([Report].self, from: data) else { return [] }
        return list
            .filter { !$0.file.contains("/") && FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path) }
            .map { var r = $0; r.file = "../people/updates/" + $0.file; return r }
    }

    /// Address-bar input: a path (/…, ~/…), a URL, or a bare host.
    func open(typed raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.hasPrefix("/") || text.hasPrefix("~") {
            open(URL(fileURLWithPath: (text as NSString).expandingTildeInPath))
        } else if let url = URL(string: text), url.scheme != nil {
            open(url)
        } else if let url = URL(string: "https://" + text) {
            open(url)
        }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html, .pdf, .plainText, .image]
        panel.directoryURL = Self.reportsURL
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    // MARK: - Reports list

    /// From `index.json` when the agents keep one; otherwise the folder's HTML files,
    /// newest first.
    func reloadReports() {
        let dir = Self.reportsURL
        if let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
           let list = try? JSONDecoder().decode([Report].self, from: data) {
            reports = list.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.file).path) }
                + localReports()
            return
        }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        reports = files
            .filter { $0.pathExtension.lowercased() == "html" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .map { Report(file: $0.lastPathComponent) }
    }

    private func watchReportsFolder() {
        let fd = Darwin.open(Self.reportsURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            // Agents write the page and then the manifest; settle briefly before re-reading.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.reloadReports() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        folderWatch = source
    }

    /// Installed Safari's own user agent. A hard-coded old Safari version on a much newer
    /// WebKit reads as a spoofed browser to Google, which then piles on sign-in challenges.
    private static var safariUserAgent: String {
        let plist = NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist")
        let version = (plist?["CFBundleShortVersionString"] as? String) ?? "26.0"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(version) Safari/605.1.15"
    }

    // MARK: - Local links

    /// Clicked file:// links: folders open in Finder and documents (pdf, docx, xlsx…) in
    /// their default app. HTML files load here, with read access to their own folder —
    /// a page in reports/ may link to one anywhere (e.g. a client's working folder).
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else { return .allow }
        // Same page (an #anchor): let WebKit scroll.
        if url.path == webView.url?.path, url.isFileURL { return .allow }
        if isEmbedded {
            if !openOutside(url) { AgentBrowser.shared.open(url, readAccess: url.isFileURL ? HermesBridge.workspaceURL : nil) }
            return .cancel
        }
        guard url.isFileURL else { return .allow }
        if openOutside(url) { return .cancel }
        guard ["html", "htm"].contains(url.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: url.path) else { return .allow }
        open(url)
        return .cancel
    }

    /// Opens a local folder in Finder or a non-HTML file in its app. False when it's an
    /// HTML page (or not a local item), which the browser shows itself.
    @discardableResult
    func openOutside(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        if isDirectory.boolValue {
            NSWorkspace.shared.open(url)
            return true
        }
        guard !["html", "htm"].contains(url.pathExtension.lowercased()) else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    // MARK: - WKUIDelegate

    /// Sign-in popups (window.open), kept alive until they close themselves.
    private var popups: [NSWindow] = []

    /// target="_blank" links (e.g. an artifact) open in the page window. Script popups
    /// (Google / Microsoft sign-in) get a real window instead: the login hands its result
    /// back through `window.opener`, which a tab load would cut off.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.navigationType != .linkActivated else {
            if let url = navigationAction.request.url, !openOutside(url) { AgentBrowser.shared.open(url) }
            return nil
        }
        let size = NSSize(width: windowFeatures.width?.doubleValue ?? 520, height: windowFeatures.height?.doubleValue ?? 680)
        let popup = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        popup.customUserAgent = webView.customUserAgent
        popup.uiDelegate = self
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Sign in"
        window.contentView = popup
        window.center()
        window.makeKeyAndOrderFront(nil)
        popups.append(window)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.popups.removeAll { $0 === note.object as? NSWindow } }
        }
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.first { $0.contentView === webView }?.close()
    }
}

/// The page window's content: a compact toolbar over the shared web view, with the agents'
/// reports one click away.
struct MacBrowserPanel: View {
    @ObservedObject var browser: AgentBrowser
    /// The shared browser owns the reports list the menu and empty page show.
    @ObservedObject private var main = AgentBrowser.shared

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                BrowserWebView(webView: browser.webView)
                if !browser.hasPage { emptyState }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!browser.canGoBack).help("Back")
            Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!browser.canGoForward).help("Forward")
            Button {
                if browser.isLoading { browser.webView.stopLoading() } else { browser.webView.reload() }
            } label: { Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise") }
                .help(browser.isLoading ? "Stop" : "Reload")
            TextField("Search or enter a URL or file path", text: $browser.addressText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .onSubmit { browser.open(typed: browser.addressText) }
            reportsMenu
            Button {
                if let url = browser.webView.url { NSWorkspace.shared.open(url) }
            } label: { Image(systemName: "safari") }
                .disabled(!browser.hasPage).help("Open in Safari")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var reportsMenu: some View {
        Menu {
            if main.reports.isEmpty {
                Text("No reports yet")
            }
            ForEach(main.reports.prefix(30)) { report in
                Button(report.date.map { "\(report.displayTitle) — \($0)" } ?? report.displayTitle) {
                    browser.open(report: report)
                }
            }
            Divider()
            Button("Open File…") { browser.chooseFile() }
            Button("Show Reports Folder") { NSWorkspace.shared.open(AgentBrowser.reportsURL) }
        } label: {
            Image(systemName: "doc.richtext")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Agent reports")
    }

    private var emptyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Reports")
                    .font(.headline)
                if main.reports.isEmpty {
                    Text("Reports your agents publish appear here. Report links you click in the agent panel open in this window too.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(main.reports.prefix(20)) { report in
                    Button { browser.open(report: report) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.displayTitle).font(.callout.weight(.semibold))
                            if let line = [report.agent, report.date].compactMap({ $0 }).joined(separator: " · ").nonEmpty {
                                Text(line).font(.caption).foregroundStyle(.secondary)
                            }
                            if let summary = report.summary {
                                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Page windows: one per non-embedded `AgentBrowser` (in practice only `shared`), created
/// on first use and reused after closing. Replaces the agent panel's old Browser tab.
@MainActor
enum PageWindow {
    private static var windows: [UUID: NSWindow] = [:]
    private static var titleWatch: [UUID: AnyCancellable] = [:]

    static func show(_ browser: AgentBrowser) {
        let window = windows[browser.id] ?? make(for: browser)
        window.makeKeyAndOrderFront(nil)
    }

    private static func make(for browser: AgentBrowser) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: MacBrowserPanel(browser: browser).frame(minWidth: 480, minHeight: 360))
        window.setFrameAutosaveName("PlannerPageWindow")
        if !window.setFrameUsingName("PlannerPageWindow") { window.center() }
        window.title = browser.tabTitle
        titleWatch[browser.id] = browser.$pageTitle.receive(on: RunLoop.main).sink { [weak window, weak browser] _ in
            guard let window, let browser else { return }
            window.title = browser.tabTitle
        }
        windows[browser.id] = window
        return window
    }
}

/// Hosts the shared WKWebView. The view outlives the window (it's owned by `AgentBrowser`).
private struct BrowserWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}


/// WKUserContentController retains its handlers; this keeps the browser from retaining itself.
private final class ReplyHandlerProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}
