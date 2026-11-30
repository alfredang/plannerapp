import SwiftUI
import SwiftData
import WebKit

/// A project folder's front page: where it stands, its stages, a Gantt timeline, a kanban of
/// the work, the important client emails and the project folders, drawn as an animated page.
/// Built from the folder's own items plus the agent's board file (`ProjectBoardStore`), so a
/// project with no board file still gets a board from its to-dos, appointments and pages.
struct ProjectBoardView: View {
    let list: PlannerList
    /// Active items in the folder and its sub-folders.
    let items: [PlannerItem]
    var onOpenItem: (PlannerItem) -> Void

    /// Checked-off to-dos are archived on the spot, so the Done column reads them from here.
    @Query(filter: #Predicate<PlannerItem> { $0.isArchived && $0.isDone })
    private var finished: [PlannerItem]
    @AppStorage(ATOStatus.storageKey) private var atoStored = ""
    @Environment(\.colorScheme) private var colorScheme
    @State private var loaded = ProjectBoardStore.Loaded()

    private var doneTasks: [PlannerItem] {
        let ids = list.subtreeIDs
        return finished
            .filter { $0.kind == .task && $0.list.map { ids.contains($0.id) } == true }
            .sorted { ($0.completedAt ?? $0.createdAt) > ($1.completedAt ?? $1.createdAt) }
            .prefix(15).map { $0 }
    }

    var body: some View {
        let input = ProjectBoardHTML.Input(
            name: list.name,
            path: Self.path(of: list),
            created: list.createdAt,
            loaded: loaded,
            items: items,
            finished: doneTasks,
            ato: ATOStatus.of(list, in: atoStored),
            dark: colorScheme == .dark,
            now: Date())
        let clickable = Dictionary((items + doneTasks).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        ProjectBoardWebView(html: ProjectBoardHTML.render(input),
                            folders: loaded.data?.folders ?? [],
                            onOpen: { id in clickable[id].map(onOpenItem) })
            .task(id: list.id) {
                // The agent rewrites the board file during the day: pick up changes every 15 s.
                let name = list.name, parent = list.parent?.name
                while !Task.isCancelled {
                    let fresh = await Task.detached(priority: .userInitiated) {
                        ProjectBoardStore.load(name: name, parent: parent)
                    }.value
                    if Task.isCancelled { return }
                    if fresh != loaded { loaded = fresh }
                    try? await Task.sleep(for: .seconds(15))
                }
            }
    }

    /// The folders above this one, below Projects ("SWDA ATO › AURINKO PLUS LLP").
    static func path(of list: PlannerList) -> [String] {
        var names: [String] = []
        var node = list.parent
        while let current = node, current.parent != nil {
            names.insert(current.name, at: 0)
            node = current.parent
        }
        return names
    }
}

private struct ProjectBoardWebView: NSViewRepresentable {
    let html: String
    let folders: [ProjectBoardData.Folder]
    var onOpen: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(context.coordinator, name: "projectBoard")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        view.setAccessibilityIdentifier("project.board")
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.folders = folders
        coordinator.onOpen = onOpen
        // Only a real change reloads, so the entrance animation doesn't replay on every redraw.
        guard coordinator.html != html else { return }
        let first = coordinator.html.isEmpty
        coordinator.html = html
        view.loadHTMLString(first ? html : html.replacingOccurrences(of: "<body>", with: "<body class=\"still\">"),
                            baseURL: nil)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "projectBoard")
        view.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var html = ""
        var folders: [ProjectBoardData.Folder] = []
        var onOpen: (String) -> Void = { _ in }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: String] else { return }
            if let id = body["open"], !id.isEmpty {
                onOpen(id)
            } else if let index = body["folder"].flatMap(Int.init), folders.indices.contains(index) {
                openFolder(folders[index])
            } else if let page = body["page"], !page.isEmpty {
                openPage(page)
            }
        }

        private func openFolder(_ folder: ProjectBoardData.Folder) {
            if let path = folder.path, !path.isEmpty {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
            } else if let page = folder.page {
                openPage(page)
            }
        }

        /// A workspace page (reports/…) opens in the panel's Browser tab, like an item's page.
        private func openPage(_ page: String) {
            guard let url = PageLink.url(for: page, workspace: HermesBridge.workspaceURL) else { return }
            if url.isFileURL {
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                Task { @MainActor in ItemPageViewer.show(url) }
            } else {
                NSWorkspace.shared.open(url)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // The board itself is the only page here; Gmail and web links open in the browser.
            let url = action.request.url
            switch url?.scheme?.lowercased() {
            case "about":
                decisionHandler(.allow)
            case "https", "http", "mailto":
                if action.navigationType == .linkActivated, let url { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
            default:
                decisionHandler(.cancel)
            }
        }
    }
}

// MARK: - Rendering

enum ProjectBoardHTML {
    struct Input {
        var name: String
        var path: [String]
        var created: Date
        var loaded: ProjectBoardStore.Loaded
        var items: [PlannerItem]
        var finished: [PlannerItem]
        var ato: ATOStatus?
        var dark: Bool
        var now: Date
    }

    private struct GanttRow {
        var label: String
        var detail: String
        var lane: String
        var start: Date
        var end: Date?
        var open: String?
    }

    private struct KanbanCard {
        var icon: String
        var title: String
        var detail: String
        var when: String
        var open: String?
        var chip: String?
        var chipClass: String?
    }

    static func render(_ input: Input) -> String {
        let data = input.loaded.data
        let tasks = input.items.filter { $0.kind == .task }
        let appointments = input.items.filter { $0.kind == .appointment }
            .sorted { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
        let pages = input.items.filter { $0.isPage }
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: input.now)
        let overdue = tasks.filter { ($0.date ?? .distantFuture) < startOfToday }

        // Where it stands.
        let health = (data?.health ?? (overdue.isEmpty ? "on-track" : "at-risk")).lowercased()
        let stages = data?.stages ?? []
        let doneStages = stages.filter { $0.state?.lowercased() == "done" }.count
        let progress: Double
        let progressLabel: String
        if !stages.isEmpty {
            progress = Double(doneStages) / Double(stages.count)
            progressLabel = "\(doneStages) of \(stages.count) stages"
        } else {
            let total = tasks.count + input.finished.count
            progress = total == 0 ? 0 : Double(input.finished.count) / Double(total)
            progressLabel = total == 0 ? "No to-dos yet" : "\(input.finished.count) of \(total) to-dos done"
        }

        // The next date: the agent's, else the nearest dated item still ahead.
        let upcoming = input.items.compactMap { item -> (Date, String)? in
            guard item.kind == .task || item.kind == .appointment, let date = item.date, date >= startOfToday else { return nil }
            return (date, item.title)
        }.min { $0.0 < $1.0 }
        let nextDate = ProjectBoardStore.date(data?.next?.date) ?? upcoming?.0
        let nextText = data?.next?.text ?? upcoming?.1

        let kickoff = ([input.created] + (data?.timeline ?? []).compactMap { ProjectBoardStore.date($0.start) }).min() ?? input.created
        let days = max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: kickoff), to: startOfToday).day ?? 0)
        let emails = (data?.emails ?? []).sorted { (ProjectBoardStore.date($0.date) ?? .distantPast) > (ProjectBoardStore.date($1.date) ?? .distantPast) }

        var html = head(input.dark, title: data?.title ?? input.name)
        html += "<body><main>"

        if let error = input.loaded.error {
            html += "<div class=\"warn anim\">⚠️ The board file can't be read, so this board shows Planner items only. \(esc(error))</div>"
        }

        // Hero
        var chips = "<span class=\"chip health \(attr(health))\"><i></i>\(esc(healthTitle(health)))</span>"
        if let status = data?.status, !status.isEmpty { chips += "<span class=\"chip\">\(esc(status))</span>" }
        if let waiting = data?.waitingOn, !waiting.isEmpty { chips += "<span class=\"chip soft\">⏳ Waiting on \(esc(waiting))</span>" }
        if let ato = input.ato { chips += "<span class=\"chip ato \(ato.rawValue)\">ATO · \(esc(ato.title))</span>" }
        if !overdue.isEmpty { chips += "<span class=\"chip bad\">\(overdue.count) overdue</span>" }
        let crumb = (input.path + [input.name]).map(esc).joined(separator: " <b>›</b> ")
        var updated = ""
        if let when = ProjectBoardStore.date(data?.updated) {
            updated = "Updated \(day(when, input.now))" + (data?.updatedBy.map { " by \(esc($0))" } ?? "")
        }
        html += """
        <header class="hero anim">
          <div class="glow"></div>
          <div class="crumb">\(crumb)</div>
          <h1>\(esc(data?.title ?? input.name))</h1>
          \(data?.subtitle.map { "<div class=\"subtitle\">\(esc($0))</div>" } ?? "")
          <div class="chips">\(chips)</div>
          \(updated.isEmpty ? "" : "<div class=\"updated\">\(updated)</div>")
        </header>
        """

        // KPI tiles
        let circumference = 2 * Double.pi * 34
        var tiles = """
        <div class="tile ring-tile anim" style="--i:1">
          <svg viewBox="0 0 80 80"><circle class="track" cx="40" cy="40" r="34"/>
          <circle class="ring" cx="40" cy="40" r="34" style="--full:\(fmt(circumference));stroke-dasharray:\(fmt(circumference));stroke-dashoffset:\(fmt(circumference * (1 - progress)))"/></svg>
          <div class="ring-num"><b data-count="\(Int((progress * 100).rounded()))">\(Int((progress * 100).rounded()))</b>%</div>
          <div class="tile-label">\(esc(progressLabel))</div>
        </div>
        """
        tiles += tile(2, value: "<span>Day </span><b data-count=\"\(days)\">\(days)</b>", label: "since the start, \(day(kickoff, input.now))")
        if let nextDate {
            let left = calendar.dateComponents([.day], from: startOfToday, to: calendar.startOfDay(for: nextDate)).day ?? 0
            let when = left == 0 ? "Today" : left == 1 ? "Tomorrow" : left > 0 ? "In \(left) days" : "\(-left) days ago"
            tiles += tile(3, value: "<b>\(esc(day(nextDate, input.now)))</b>", label: "Next · \(when)" + (nextText.map { "<small>\(esc($0))</small>" } ?? ""))
        } else {
            tiles += tile(3, value: "<b>Next</b>", label: nextText.map { "No date yet<small>\(esc($0))</small>" } ?? "No next step yet")
        }
        tiles += tile(4, value: "<b data-count=\"\(tasks.count)\">\(tasks.count)</b>", label: "open to-dos" + (overdue.isEmpty ? "" : "<small class=\"bad-text\">\(overdue.count) overdue</small>"))
        tiles += tile(5, value: "<b data-count=\"\(emails.count)\">\(emails.count)</b>", label: "important emails")
        for (n, fact) in (data?.facts ?? []).prefix(4).enumerated() {
            tiles += tile(6 + n, value: "<b>\(esc(fact.value ?? ""))</b>", label: esc(fact.label ?? "") + (fact.detail.map { "<small>\(esc($0))</small>" } ?? ""))
        }
        html += "<section class=\"tiles\">\(tiles)</section>"

        // Stages
        if !stages.isEmpty {
            let reached = stages.lastIndex { ["done", "current"].contains($0.state?.lowercased() ?? "") } ?? -1
            let fill = stages.count > 1 ? Double(max(reached, 0)) / Double(stages.count - 1) * 100 : 0
            var steps = ""
            for (n, stage) in stages.enumerated() {
                let state = (stage.state ?? "pending").lowercased()
                let mark = state == "done" ? "✓" : "\(n + 1)"
                steps += """
                <div class="step \(attr(state))" style="--i:\(n)"><div class="dot">\(mark)</div>
                <div class="step-name">\(esc(stage.name ?? ""))</div><div class="step-date">\(esc(stage.date ?? ""))</div></div>
                """
            }
            html += """
            <section class="card anim" style="--i:3"><h2><span>🧭</span>Where it stands</h2>
            <div class="stepper" style="--steps:\(stages.count)"><div class="rail"><div class="rail-fill" style="--fill:\(fmt(fill))%"></div></div>\(steps)</div>
            </section>
            """
        }

        // Summary and folders
        var summary = ""
        if let text = data?.summary, !text.isEmpty {
            summary += text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { "<p>\(esc($0))</p>" }.joined()
        } else {
            summary += "<p>\(tasks.count) open to-do\(tasks.count == 1 ? "" : "s"), \(appointments.count) appointment\(appointments.count == 1 ? "" : "s") and \(pages.count) page\(pages.count == 1 ? "" : "s") in this folder.</p>"
            summary += "<p class=\"muted\">Helm adds the summary, stages, timeline and important emails when it next updates this project.</p>"
        }
        if let nextText {
            summary += "<div class=\"next\"><span>➜ Next</span>\(esc(nextText))\(nextDate.map { " <em>\(esc(day($0, input.now)))</em>" } ?? "")</div>"
        }
        var links = ""
        for (n, folder) in (data?.folders ?? []).enumerated() {
            let label = esc(folder.label ?? folder.path ?? folder.url ?? "Folder")
            let detail = folder.detail.map { "<small>\(esc($0))</small>" } ?? ""
            if folder.path != nil || folder.page != nil {
                links += "<button class=\"link\" data-folder=\"\(n)\"><span>\(folder.path != nil ? "📂" : "📄")</span><div>\(label)\(detail)</div></button>"
            } else if let url = folder.url, isWeb(url) {
                links += "<a class=\"link\" href=\"\(attr(url))\"><span>🔗</span><div>\(label)\(detail)</div></a>"
            }
        }
        for page in pages {
            links += "<button class=\"link\" data-open=\"\(page.id.uuidString)\"><span>📄</span><div>\(esc(page.title))<small>Page</small></div></button>"
        }
        html += """
        <div class="split">
          <section class="card anim" style="--i:4"><h2><span>📝</span>Summary</h2>\(summary)</section>
          <section class="card anim" style="--i:5"><h2><span>📁</span>Folders and pages</h2>
          \(links.isEmpty ? "<p class=\"muted\">No folders or pages yet.</p>" : "<div class=\"links\">\(links)</div>")</section>
        </div>
        """

        // Gantt
        html += gantt(input: input, data: data, appointments: appointments, tasks: tasks, emails: emails)

        // Kanban
        html += kanban(input: input, data: data, tasks: tasks)

        // Emails
        var mail = ""
        for (n, email) in emails.enumerated() {
            let date = ProjectBoardStore.date(email.date)
            let hasTime = email.date?.count ?? 0 > 10
            let dir = (email.dir ?? "in").lowercased() == "out" ? "out" : "in"
            let subject = esc(email.subject ?? "(no subject)")
            let subjectHTML = email.url.map { isWeb($0) ? "<a href=\"\(attr($0))\">\(subject)</a>" : subject } ?? subject
            let who = [email.from, email.detail].compactMap { $0 }.filter { !$0.isEmpty }.map(esc).joined(separator: " · ")
            mail += """
            <div class="mail anim" style="--i:\(min(n, 12))">
              <div class="mail-date">\(date.map { esc(day($0, input.now)) } ?? "")\(hasTime ? date.map { "<small>\(esc($0.formatted(date: .omitted, time: .shortened)))</small>" } ?? "" : "")</div>
              <div class="mail-icon \(attr((email.type ?? "other").lowercased()))">\(mailIcon(email.type))</div>
              <div class="mail-body"><b>\(subjectHTML)</b><span>\(who)</span></div>
              <span class="dir \(dir)">\(dir == "out" ? "Sent" : "Received")</span>
            </div>
            """
        }
        if mail.isEmpty {
            mail = "<p class=\"muted\">No emails logged yet. Helm adds the important client emails here when it reads the mailbox.</p>"
        }
        if let note = data?.emailNote, !note.isEmpty { mail += "<div class=\"note\">⚠️ \(esc(note))</div>" }
        html += "<section class=\"card anim\" style=\"--i:8\"><h2><span>✉️</span>Important emails<em>\(emails.count)</em></h2><div class=\"mails\">\(mail)</div></section>"

        var foot = "Click a card to open it. Edit to-dos on the Items tab."
        if let file = input.loaded.file {
            foot += " Board file: projects/\(esc(file))" + (data?.updatedBy.map { ", kept by \(esc($0))." } ?? ".")
        } else {
            foot += " Built from this folder's items; ask Helm to add the timeline and emails."
        }
        if let sources = data?.sources, !sources.isEmpty { foot = "Sources: \(esc(sources))<br>" + foot }
        html += "<footer>\(foot)</footer></main>\(script)</body></html>"
        return html
    }

    // MARK: Gantt

    private static func gantt(input: Input, data: ProjectBoardData?, appointments: [PlannerItem],
                              tasks: [PlannerItem], emails: [ProjectBoardData.Email]) -> String {
        var rows: [GanttRow] = []
        for bar in data?.timeline ?? [] {
            guard let start = ProjectBoardStore.date(bar.start) else { continue }
            let lane = (bar.lane ?? "us").lowercased()
            rows.append(GanttRow(label: bar.title ?? "", detail: bar.detail ?? "", lane: lane,
                                 start: start, end: lane == "milestone" ? nil : ProjectBoardStore.date(bar.end) ?? start))
        }
        let known = Set(rows.map { $0.label.lowercased() })
        for item in appointments.prefix(12) where !known.contains(item.title.lowercased()) {
            guard let date = item.date else { continue }
            rows.append(GanttRow(label: "📅 " + item.title, detail: "Appointment", lane: "appt", start: date, end: nil,
                                 open: item.id.uuidString))
        }
        for item in tasks.prefix(12) where !known.contains(item.title.lowercased()) {
            guard let date = item.date else { continue }
            rows.append(GanttRow(label: "☐ " + item.title, detail: "To-do due", lane: "due", start: date, end: nil,
                                 open: item.id.uuidString))
        }
        let mailDates = emails.compactMap { ProjectBoardStore.date($0.date) }
        let all = rows.flatMap { [$0.start, $0.end ?? $0.start] } + mailDates
        guard !all.isEmpty else {
            return """
            <section class="card anim" style="--i:6"><h2><span>📊</span>Timeline</h2>
            <p class="muted">Nothing dated yet. Give a to-do a date or add an appointment, or ask Helm to add the plan.</p></section>
            """
        }
        rows.sort { $0.start < $1.start }
        // A long history of single dates reads better as one row of diamonds than a row each.
        var milestones: [GanttRow] = []
        if rows.filter({ $0.lane == "milestone" }).count > 6 {
            milestones = rows.filter { $0.lane == "milestone" }
            rows.removeAll { $0.lane == "milestone" }
        }

        let day: TimeInterval = 86_400
        var start = ProjectBoardStore.date(data?.timelineStart) ?? (all + [input.now]).min()!.addingTimeInterval(-5 * day)
        var end = ProjectBoardStore.date(data?.timelineEnd) ?? (all + [input.now]).max()!.addingTimeInterval(10 * day)
        if end.timeIntervalSince(start) < 21 * day { end = start.addingTimeInterval(21 * day) }
        start = Calendar.current.startOfDay(for: start)
        let span = end.timeIntervalSince(start)
        func pct(_ date: Date) -> Double { min(100, max(0, date.timeIntervalSince(start) / span * 100)) }

        var months = ""
        let calendar = Calendar.current
        var month = calendar.date(from: calendar.dateComponents([.year, .month], from: start))!
        while month < end {
            let showYear = calendar.component(.month, from: month) == 1 || month <= start
            let label = month.formatted(.dateTime.month(.abbreviated)) + (showYear ? " " + month.formatted(.dateTime.year()) : "")
            months += "<div class=\"g-month\" style=\"left:\(fmt(pct(month)))%\">\(esc(label))</div>"
            month = calendar.date(byAdding: .month, value: 1, to: month)!
        }
        let showToday = input.now >= start && input.now <= end
        let today = showToday ? "<div class=\"today\" style=\"left:\(fmt(pct(input.now)))%\"></div>" : ""
        var body = "<div class=\"g-row g-head\"><div class=\"g-label\"></div><div class=\"g-track\">\(months)"
            + (showToday ? "<div class=\"today\" style=\"left:\(fmt(pct(input.now)))%\"><span>Today</span></div>" : "")
            + "</div></div>"
        if !mailDates.isEmpty {
            let dots = emails.compactMap { email -> String? in
                guard let date = ProjectBoardStore.date(email.date) else { return nil }
                return "<div class=\"g-mail\" style=\"left:\(fmt(pct(date)))%\" title=\"\(attr(email.subject ?? ""))\"></div>"
            }.joined()
            body += "<div class=\"g-row\"><div class=\"g-label\">✉️ Important emails<small>\(mailDates.count) logged</small></div><div class=\"g-track\">\(dots)\(today)</div></div>"
        }
        if !milestones.isEmpty {
            let marks = milestones.enumerated().map { n, row in
                "<div class=\"diamond milestone\" style=\"left:\(fmt(pct(row.start)))%;--i:\(n)\" title=\"\(attr(short(row.start) + " · " + (row.detail.isEmpty ? row.label : row.detail)))\"></div>"
            }.joined()
            body += "<div class=\"g-row\"><div class=\"g-label\">◆ Milestones<small>\(milestones.count) events · hover for each</small></div><div class=\"g-track\">\(marks)\(today)</div></div>"
        }
        for (n, row) in rows.enumerated() {
            let open = row.open.map { " data-open=\"\($0)\"" } ?? ""
            let tip = attr(row.label + (row.detail.isEmpty ? "" : " · " + row.detail))
            let mark: String
            if let end = row.end {
                let left = pct(row.start)
                let width = max(pct(end.addingTimeInterval(day)) - left, 0.9)
                mark = "<div class=\"bar \(attr(row.lane))\" style=\"left:\(fmt(left))%;width:\(fmt(width))%;--i:\(n)\" title=\"\(tip)\"\(open)>\(width > 12 ? esc(row.detail.isEmpty ? row.label : row.detail) : "")</div>"
            } else {
                mark = "<div class=\"diamond \(attr(row.lane))\" style=\"left:\(fmt(pct(row.start)))%;--i:\(n)\" title=\"\(tip)\"\(open)></div>"
            }
            let when = row.end.map { end in end > row.start.addingTimeInterval(day / 2) ? "\(short(row.start))–\(short(end))" : short(row.start) } ?? short(row.start)
            body += "<div class=\"g-row\(row.open == nil ? "" : " clickable")\"\(open)><div class=\"g-label\">\(esc(row.label))<small>\(esc(when))\(row.detail.isEmpty ? "" : " · " + esc(row.detail))</small></div><div class=\"g-track\">\(mark)\(today)</div></div>"
        }
        let legend = [("us", "Us"), ("client", "Client"), ("external", "Regulator / third party"), ("milestone", "Milestone"),
                      ("appt", "Appointment"), ("due", "To-do due"), ("mail", "Email")]
            .filter { lane in lane.0 == "mail" ? !mailDates.isEmpty : (rows + milestones).contains { $0.lane == lane.0 } }
            .map { "<span><i class=\"\($0.0)\"></i>\($0.1)</span>" }.joined()
        let recent = milestones.suffix(6).reversed().map { row in
            "<li><em>\(esc(short(row.start)))</em>\(esc(row.detail.isEmpty ? row.label : row.detail))</li>"
        }.joined()
        return """
        <section class="card anim" style="--i:6"><h2><span>📊</span>Timeline</h2>
        <div class="legend">\(legend)</div><div class="gantt">\(body)</div>
        \(recent.isEmpty ? "" : "<h3>Latest milestones</h3><ul class=\"history\">\(recent)</ul>")</section>
        """
    }

    // MARK: Kanban

    private static func kanban(input: Input, data: ProjectBoardData?, tasks: [PlannerItem]) -> String {
        var columns: [String: [KanbanCard]] = ["next": [], "waiting": [], "confirm": [], "done": []]
        // An agent card for work that is also a Planner to-do shows once, as the real (clickable) item.
        let planned = Set((tasks + input.finished).map { simplified($0.title) })
        for card in data?.board ?? [] where !planned.contains(simplified(card.title ?? "")) {
            var column = (card.column ?? "next").lowercased()
            if columns[column] == nil { column = "next" }
            columns[column]!.append(KanbanCard(icon: card.icon ?? "", title: card.title ?? "", detail: card.detail ?? "",
                                               when: card.date ?? ""))
        }
        let startOfToday = Calendar.current.startOfDay(for: input.now)
        for task in tasks {
            let waiting = task.title.range(of: #"(?i)\b(await|awaiting|waiting|pending|chase)\b"#, options: .regularExpression) != nil
            let overdue = (task.date ?? .distantFuture) < startOfToday
            let priority = task.priority
            let chip = overdue ? "Overdue" : priority.title
            let chipClass = overdue ? "bad" : "prio-" + priority.title.lowercased()
            columns[waiting ? "waiting" : "next"]!.insert(KanbanCard(
                icon: task.isPinned ? "📌" : "☐", title: task.title,
                detail: PageLink.withoutLink(task.displayNotes).components(separatedBy: .newlines).first ?? "",
                when: task.date.map { "Due " + day($0, input.now) } ?? "",
                open: task.id.uuidString, chip: chip, chipClass: chipClass), at: 0)
        }
        for task in input.finished {
            columns["done"]!.insert(KanbanCard(icon: "✓", title: task.title, detail: "",
                                               when: task.completedAt.map { day($0, input.now) } ?? "",
                                               open: task.id.uuidString, chip: "Planner", chipClass: "soft"), at: 0)
        }
        let order = [("next", "Next", "🎯"), ("waiting", "Waiting on others", "⏳"), ("confirm", "To confirm", "❓"), ("done", "Done", "✅")]
        var html = ""
        var n = 0
        for (key, title, icon) in order {
            let cards = columns[key]!
            if key == "confirm" && cards.isEmpty { continue }
            var body = ""
            for card in cards {
                n += 1
                let open = card.open.map { " data-open=\"\($0)\"" } ?? ""
                body += """
                <div class="kcard\(card.open == nil ? "" : " clickable")" style="--i:\(min(n, 24))"\(open)>
                  <div class="ktitle">\(card.icon.isEmpty ? "" : "<span>\(esc(card.icon))</span>")\(esc(card.title))</div>
                  \(card.detail.isEmpty ? "" : "<div class=\"kdetail\">\(esc(card.detail))</div>")
                  <div class="kfoot">\(card.when.isEmpty ? "" : "<em>\(esc(card.when))</em>")\(card.chip.map { "<span class=\"chip mini \(card.chipClass ?? "")\">\(esc($0))</span>" } ?? "")</div>
                </div>
                """
            }
            if body.isEmpty { body = "<div class=\"kempty\">Nothing here</div>" }
            html += "<div class=\"kcol \(key)\"><div class=\"khead\"><span>\(icon)</span>\(title)<em>\(cards.count)</em></div><div class=\"kbody\">\(body)</div></div>"
        }
        return "<section class=\"card anim\" style=\"--i:7\"><h2><span>🗂️</span>Board</h2><div class=\"kanban\">\(html)</div></section>"
    }

    // MARK: Pieces

    /// Lower-case letters and digits only, for matching the same piece of work across sources.
    private static func simplified(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func tile(_ i: Int, value: String, label: String) -> String {
        "<div class=\"tile anim\" style=\"--i:\(i)\"><div class=\"tile-value\">\(value)</div><div class=\"tile-label\">\(label)</div></div>"
    }

    private static func healthTitle(_ health: String) -> String {
        switch health {
        case "on-track": return "On track"
        case "waiting": return "Waiting"
        case "action": return "Our move"
        case "at-risk": return "At risk"
        case "closed": return "Closed"
        case "blocked": return "Blocked"
        case "done": return "Done"
        default: return health.capitalized
        }
    }

    private static func mailIcon(_ type: String?) -> String {
        switch type?.lowercased() {
        case "client": return "💬"
        case "reply", "out": return "📤"
        case "meet": return "📝"
        case "gov": return "🏛️"
        case "pay": return "💰"
        case "inv": return "🧾"
        case "query": return "❓"
        default: return "✉️"
        }
    }

    /// "30 Nov", or "30 Nov 2025" outside the current year.
    private static func day(_ date: Date, _ now: Date) -> String {
        let sameYear = Calendar.current.component(.year, from: date) == Calendar.current.component(.year, from: now)
        return sameYear ? date.formatted(.dateTime.day().month(.abbreviated))
                        : date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    private static func short(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated)) }

    private static func fmt(_ value: Double) -> String { String(format: "%.2f", value) }

    private static func isWeb(_ link: String) -> Bool {
        let lower = link.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func attr(_ s: String) -> String { esc(s).replacingOccurrences(of: "\"", with: "&quot;") }

    private static let script = """
    <script>
    document.addEventListener('click', e => {
      const el = e.target.closest('[data-open],[data-folder],[data-page]');
      if (!el) return;
      e.preventDefault();
      window.webkit.messageHandlers.projectBoard.postMessage({
        open: el.dataset.open || '', folder: el.dataset.folder || '', page: el.dataset.page || '' });
    });
    if (!document.body.classList.contains('still') && !matchMedia('(prefers-reduced-motion: reduce)').matches) {
      document.querySelectorAll('[data-count]').forEach(el => {
        const target = +el.dataset.count, t0 = performance.now(), ms = 900;
        if (!target) return;
        const step = t => { const k = Math.min(1, (t - t0) / ms); el.textContent = Math.round(target * (1 - Math.pow(1 - k, 3)));
          if (k < 1) requestAnimationFrame(step); };
        el.textContent = 0; requestAnimationFrame(step);
      });
    }
    </script>
    """

    private static func head(_ dark: Bool, title: String) -> String {
        let palette = dark
            ? "--bg:#16161a;--card:#222227;--ink:#f2f2f7;--muted:#a1a1a6;--line:#34343a;--soft:#2c2c32;--accent:#8b88ff;--hero1:#2a2860;--hero2:#3b1f4f;"
            : "--bg:#f4f5fa;--card:#ffffff;--ink:#1d1d1f;--muted:#6e6e73;--line:#e6e6ec;--soft:#f2f2f7;--accent:#5856d6;--hero1:#e9e8ff;--hero2:#fbe9f3;"
        return """
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"><title>\(esc(title))</title>
        <style>
        :root { \(palette) --us:#5856d6; --client:#ff9500; --external:#30b0c7; --milestone:#af52de; --appt:#34c759; --due:#ff3b30; --mail:#007aff; }
        * { box-sizing:border-box; }
        body { margin:0; background:var(--bg); color:var(--ink); font:14px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; }
        main { max-width:1180px; margin:0 auto; padding:18px 22px 30px; }
        h1 { font-size:26px; line-height:1.2; margin:4px 0 2px; letter-spacing:-.02em; }
        h2 { font-size:15px; margin:0 0 14px; display:flex; align-items:center; gap:8px; }
        h2 span { font-size:17px; } h2 em { font-style:normal; font-size:12px; color:var(--muted); background:var(--soft); padding:1px 8px; border-radius:99px; }
        p { margin:0 0 8px; } a { color:var(--accent); text-decoration:none; } a:hover { text-decoration:underline; }
        small { display:block; color:var(--muted); font-size:11.5px; font-weight:400; }
        .muted { color:var(--muted); }
        button { font:inherit; color:inherit; text-align:left; border:0; background:none; cursor:pointer; padding:0; }
        .clickable, [data-open], [data-folder] { cursor:pointer; }

        @keyframes rise { from { opacity:0; transform:translateY(12px); } to { opacity:1; transform:none; } }
        @keyframes grow { from { transform:scaleX(0); } to { transform:scaleX(1); } }
        @keyframes pop { from { transform:translate(-50%,-50%) rotate(45deg) scale(0); } }
        @keyframes ring { from { stroke-dashoffset:var(--full); } }
        @keyframes fill { from { width:0; } }
        @keyframes pulse { 0%,100% { box-shadow:0 0 0 0 rgba(255,59,48,.45); } 50% { box-shadow:0 0 0 6px rgba(255,59,48,0); } }
        @keyframes drift { from { transform:translate(-10%,-10%) rotate(0deg); } to { transform:translate(10%,6%) rotate(25deg); } }
        @keyframes beat { 0%,100% { transform:scale(1); opacity:1; } 50% { transform:scale(1.35); opacity:.6; } }
        .anim { animation:rise .55s cubic-bezier(.2,.7,.2,1) both; animation-delay:calc(var(--i,0) * 45ms); }
        .still .anim, .still .bar, .still .diamond, .still .ring, .still .rail-fill, .still .kcard, .still .step, .still .g-mail { animation:none !important; }
        @media (prefers-reduced-motion: reduce) { *, *::before, *::after { animation:none !important; transition:none !important; } }

        .warn { background:#ff95001f; color:#c96f00; border-radius:12px; padding:10px 14px; margin-bottom:14px; font-size:13px; }
        .hero { position:relative; overflow:hidden; border-radius:20px; padding:22px 26px 20px; margin-bottom:16px;
                background:linear-gradient(120deg, var(--hero1), var(--hero2)); border:1px solid var(--line); }
        .hero .glow { position:absolute; inset:-60%; background:radial-gradient(circle at 30% 40%, color-mix(in srgb, var(--accent) 28%, transparent), transparent 45%),
                      radial-gradient(circle at 75% 60%, rgba(255,149,0,.18), transparent 40%); animation:drift 14s ease-in-out infinite alternate; pointer-events:none; }
        .hero > * { position:relative; }
        .crumb { font-size:12px; color:var(--muted); letter-spacing:.02em; } .crumb b { opacity:.5; margin:0 2px; }
        .subtitle { color:var(--muted); font-size:15px; }
        .chips { display:flex; flex-wrap:wrap; gap:6px; margin-top:12px; }
        .chip { display:inline-flex; align-items:center; gap:6px; font-size:12px; font-weight:600; padding:4px 11px; border-radius:99px;
                background:var(--card); border:1px solid var(--line); }
        .chip.soft { background:color-mix(in srgb, var(--card) 60%, transparent); }
        .chip.mini { font-size:10.5px; padding:1px 7px; }
        .chip.bad, .bad { background:#ff3b301f; color:#ff3b30; border-color:transparent; } .bad-text { color:#ff3b30; }
        .chip.health i { width:8px; height:8px; border-radius:50%; background:#2e9e5b; animation:beat 2.2s ease-in-out infinite; }
        .health.waiting i { background:#8b5a2b; } .health.action i { background:#d98e04; } .health.at-risk i, .health.blocked i { background:#d13b2e; }
        .health.done i { background:#5b8def; } .health.closed i { background:#8a94a0; animation:none; }
        .chip.ato.successful { color:#2e9e5b; } .chip.ato.ongoing { color:#8b5a2b; } .chip.ato.rejected { color:#d13b2e; }
        .prio-critical { background:#ff3b301f; color:#ff3b30; border-color:transparent; } .prio-high { background:#ff95001f; color:#ff9500; border-color:transparent; }
        .prio-medium { background:#007aff1f; color:#007aff; border-color:transparent; } .prio-low { background:#34c7591f; color:#34c759; border-color:transparent; }
        .updated { margin-top:10px; font-size:12px; color:var(--muted); }

        .tiles { display:grid; grid-template-columns:repeat(auto-fit, minmax(150px, 1fr)); gap:12px; margin-bottom:16px; }
        .tile { background:var(--card); border:1px solid var(--line); border-radius:16px; padding:14px 16px; min-height:96px; }
        .tile-value { font-size:26px; font-weight:700; letter-spacing:-.02em; line-height:1.15; }
        .tile-value span { font-size:14px; font-weight:600; color:var(--muted); }
        .tile-label { color:var(--muted); font-size:12.5px; margin-top:4px; }
        .tile-label small { color:var(--ink); font-size:12px; margin-top:2px; }
        .ring-tile { display:grid; grid-template-columns:64px 1fr; grid-template-rows:auto auto; column-gap:12px; align-items:center; }
        .ring-tile svg { width:64px; height:64px; grid-row:1 / 3; transform:rotate(-90deg); }
        .ring-tile circle { fill:none; stroke-width:8; } .ring-tile .track { stroke:var(--soft); }
        .ring-tile .ring { stroke:var(--accent); stroke-linecap:round; animation:ring 1.3s cubic-bezier(.2,.7,.2,1) .2s both; }
        .ring-num { font-size:24px; font-weight:700; } .ring-num b { font-weight:700; }

        .card { background:var(--card); border:1px solid var(--line); border-radius:18px; padding:18px 20px; margin-bottom:16px; }
        .split { display:grid; grid-template-columns:1.4fr 1fr; gap:16px; } .split .card { margin-bottom:16px; }
        @media (max-width:820px) { .split { grid-template-columns:1fr; } }
        .next { margin-top:10px; padding:10px 12px; border-radius:12px; background:color-mix(in srgb, var(--accent) 10%, transparent); }
        .next span { font-weight:700; color:var(--accent); margin-right:8px; } .next em { font-style:normal; color:var(--muted); }
        .links { display:grid; gap:6px; }
        .link { display:flex; gap:10px; align-items:center; padding:8px 10px; border-radius:12px; background:var(--soft); transition:transform .15s, background .15s; width:100%; }
        .link:hover { transform:translateX(3px); background:color-mix(in srgb, var(--accent) 12%, var(--soft)); text-decoration:none; }
        .link span { font-size:18px; } .link div { font-weight:600; color:var(--ink); font-size:13px; }

        .stepper { position:relative; display:grid; grid-template-columns:repeat(var(--steps), 1fr); padding-top:4px; }
        .rail { position:absolute; top:19px; left:calc(50% / var(--steps)); right:calc(50% / var(--steps)); height:4px; border-radius:4px; background:var(--soft); }
        .rail-fill { height:100%; width:var(--fill); border-radius:4px; background:linear-gradient(90deg, #34c759, var(--accent)); animation:fill 1.4s cubic-bezier(.2,.7,.2,1) .25s both; }
        .step { position:relative; text-align:center; animation:rise .5s both; animation-delay:calc(.2s + var(--i) * 90ms); }
        .dot { width:34px; height:34px; margin:0 auto 6px; border-radius:50%; display:grid; place-items:center; font-weight:700; font-size:13px;
               background:var(--card); border:2px solid var(--line); color:var(--muted); }
        .step.done .dot { background:#34c759; border-color:#34c759; color:#fff; }
        .step.current .dot { background:var(--accent); border-color:var(--accent); color:#fff; animation:pulse 2s infinite; box-shadow:0 0 0 0 color-mix(in srgb, var(--accent) 45%, transparent); }
        .step-name { font-size:12.5px; font-weight:600; } .step-date { font-size:11.5px; color:var(--muted); }
        .step.pending .step-name { color:var(--muted); }

        .legend { display:flex; flex-wrap:wrap; gap:14px; font-size:12px; color:var(--muted); margin:-6px 0 10px; }
        .legend i { display:inline-block; width:10px; height:10px; border-radius:3px; margin-right:5px; vertical-align:-1px; }
        .legend .us { background:var(--us); } .legend .client { background:var(--client); } .legend .external { background:var(--external); }
        .legend .milestone { background:var(--milestone); transform:rotate(45deg) scale(.8); }
        h3 { font-size:12px; text-transform:uppercase; letter-spacing:.05em; color:var(--muted); margin:16px 0 6px; }
        .history { list-style:none; margin:0; padding:0; display:grid; gap:4px; }
        .history li { display:grid; grid-template-columns:64px 1fr; gap:10px; font-size:13px; padding:5px 8px; border-radius:8px; background:var(--soft); }
        .history em { font-style:normal; font-weight:600; color:var(--milestone); } .legend .appt { background:var(--appt); transform:rotate(45deg) scale(.8); }
        .legend .due { background:var(--due); transform:rotate(45deg) scale(.8); } .legend .mail { background:var(--mail); border-radius:50%; }
        .gantt { overflow-x:auto; }
        .g-row { display:grid; grid-template-columns:230px 1fr; align-items:center; min-height:34px; border-top:1px solid var(--line); min-width:640px; }
        .g-row.clickable:hover { background:var(--soft); }
        .g-head { border-top:0; min-height:40px; } .g-head .g-track { min-height:40px; }
        .g-label { font-size:12.5px; font-weight:600; padding:4px 10px 4px 0; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
        .g-label small { white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
        .g-track { position:relative; height:100%; min-height:34px; }
        .g-month { position:absolute; top:4px; font-size:11px; color:var(--muted); border-left:1px solid var(--line); padding-left:5px; height:18px; }
        .today { position:absolute; top:0; bottom:0; width:2px; background:#ff3b30; opacity:.75; }
        .today span { position:absolute; top:22px; left:5px; font-size:10.5px; font-weight:700; color:#ff3b30; white-space:nowrap; }
        .bar { position:absolute; top:7px; height:20px; border-radius:6px; color:#fff; font-size:11px; font-weight:600; padding:2px 8px;
               white-space:nowrap; overflow:hidden; text-overflow:ellipsis; transform-origin:left center;
               animation:grow .9s cubic-bezier(.2,.7,.2,1) both; animation-delay:calc(.3s + var(--i) * 55ms); box-shadow:0 1px 2px rgba(0,0,0,.12); }
        .bar.us { background:var(--us); } .bar.client { background:var(--client); }
        .bar.external { background:repeating-linear-gradient(135deg, var(--external), var(--external) 8px, color-mix(in srgb, var(--external) 70%, #fff) 8px, color-mix(in srgb, var(--external) 70%, #fff) 16px); }
        .diamond { position:absolute; top:50%; width:14px; height:14px; transform:translate(-50%,-50%) rotate(45deg); border-radius:3px; background:var(--milestone);
                   animation:pop .5s cubic-bezier(.3,1.6,.5,1) both; animation-delay:calc(.4s + var(--i) * 55ms); box-shadow:0 0 0 3px var(--card); }
        .diamond.appt { background:var(--appt); } .diamond.due { background:var(--due); }
        .g-mail { position:absolute; top:50%; width:11px; height:11px; margin:-5.5px 0 0 -5.5px; border-radius:50%; background:var(--mail);
                  box-shadow:0 0 0 3px var(--card); animation:rise .5s both .5s; }

        .kanban { display:grid; grid-template-columns:repeat(auto-fit, minmax(175px, 1fr)); gap:10px; }
        .kcol { background:var(--soft); border-radius:14px; padding:10px; display:flex; flex-direction:column; min-height:120px; }
        .khead { display:flex; align-items:center; gap:6px; font-weight:700; font-size:13px; padding:2px 4px 10px; }
        .khead em { margin-left:auto; font-style:normal; font-size:11.5px; color:var(--muted); background:var(--card); padding:0 8px; border-radius:99px; }
        .kcol.next .khead { color:var(--accent); } .kcol.waiting .khead { color:#ff9500; } .kcol.confirm .khead { color:#af52de; } .kcol.done .khead { color:#34c759; }
        .kbody { display:grid; gap:8px; max-height:520px; overflow-y:auto; }
        .kcard { background:var(--card); border:1px solid var(--line); border-radius:11px; padding:9px 11px; box-shadow:0 1px 2px rgba(0,0,0,.04);
                 animation:rise .45s cubic-bezier(.2,.7,.2,1) both; animation-delay:calc(.35s + var(--i) * 35ms); transition:transform .15s, box-shadow .15s; }
        .kcard:hover { transform:translateY(-2px); box-shadow:0 6px 16px rgba(0,0,0,.08); }
        .kcol.done .kcard { opacity:.85; }
        .ktitle { font-weight:600; font-size:13px; display:flex; gap:6px; } .ktitle span { flex:none; }
        .kdetail { font-size:12px; color:var(--muted); margin-top:3px; display:-webkit-box; -webkit-line-clamp:3; -webkit-box-orient:vertical; overflow:hidden; }
        .kfoot { display:flex; align-items:center; gap:6px; margin-top:6px; } .kfoot em { font-style:normal; font-size:11.5px; color:var(--muted); margin-right:auto; }
        .kfoot:empty { display:none; }
        .kempty { color:var(--muted); font-size:12px; text-align:center; padding:14px 0; }

        .mails { display:grid; gap:2px; }
        .mail { display:grid; grid-template-columns:70px 34px 1fr auto; gap:12px; align-items:center; padding:9px 8px; border-radius:12px; }
        .mail:hover { background:var(--soft); }
        .mail-date { font-weight:600; font-size:12.5px; }
        .mail-icon { width:34px; height:34px; border-radius:10px; display:grid; place-items:center; font-size:16px; background:var(--soft); }
        .mail-icon.pay { background:#34c7591f; } .mail-icon.inv { background:#ff95001f; } .mail-icon.gov { background:#30b0c71f; }
        .mail-icon.meet { background:#af52de1f; } .mail-icon.client { background:#007aff1f; } .mail-icon.query { background:#ff3b301f; }
        .mail-body b { display:block; font-size:13px; } .mail-body span { font-size:12px; color:var(--muted); }
        .dir { font-size:11px; font-weight:700; padding:2px 9px; border-radius:99px; } .dir.in { background:#007aff1f; color:#007aff; } .dir.out { background:#34c7591f; color:#2e9e5b; }
        .note { margin-top:10px; padding:10px 12px; border-radius:12px; background:#ff95001a; font-size:12.5px; }
        footer { color:var(--muted); font-size:12px; text-align:center; margin-top:4px; }
        </style></head>
        """
    }
}
