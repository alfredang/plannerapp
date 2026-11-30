// Regression tests for project boards (ProjectBoardStore + ProjectBoardHTML): an in-memory store and
// board files in a temporary workspace. Also writes the rendered boards so they can be looked at:
// pass a folder as the first argument. PLANNER_WORKSPACE=<Hermes workspace> also renders the real
// board files found there, matched by their own list and parent names (nothing is written to it).
// Run: xcrun swiftc -D DEBUG -parse-as-library PlannerApp/Models/{PlannerItem,PlannerList,FollowUpActions,PageLink,AppointmentComments,MeetingLink}.swift PlannerApp/Services/SmartParser.swift PlannerAppMac/Services/{ATOStatus,ProjectBoard}.swift PlannerAppMac/Views/ProjectBoardView.swift scripts/test-project-board.swift -o /tmp/planner-project-board-tests && /tmp/planner-project-board-tests /tmp/planner-boards
import Foundation
import SwiftData
import SwiftUI

/// The one thing the board needs from the Mac app's bridge.
enum HermesBridge {
    nonisolated(unsafe) static var workspaceURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("planner-board-test-" + UUID().uuidString)
}

enum ItemPageViewer {
    @MainActor static func show(_ url: URL) {}
}

@main
struct ProjectBoardTests {
    nonisolated(unsafe) static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition { failures += 1; print("FAIL: \(message)") }
    }

    @MainActor
    static func main() throws {
        let output = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
        if let output { try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        let container = try ModelContainer(for: PlannerItem.self, PlannerList.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext

        // Projects ▸ ATO ▸ Client A, plus a same-named folder under another project type.
        let projects = PlannerList(name: "Projects")
        let ato = PlannerList(name: "SWDA ATO", parent: projects)
        let client = PlannerList(name: "Client A", parent: ato)
        let wsq = PlannerList(name: "WSQ", parent: projects)
        let twin = PlannerList(name: "Client A", parent: wsq)
        let mine = PlannerList(name: "Errands")
        [projects, ato, client, wsq, twin, mine].forEach(context.insert)

        check(client.isProjectFolder, "a leaf under Projects is a project folder")
        check(!ato.isProjectFolder, "a folder with sub-folders is not a project folder")
        check(!projects.isProjectFolder, "the Projects root is not a project folder")
        check(!mine.isProjectFolder, "a list outside Projects is not a project folder")

        // Items
        let cal = Calendar.current
        let now = Date()
        func item(_ title: String, _ kind: PlannerKind, in list: PlannerList, days: Int? = nil, notes: String = "") -> PlannerItem {
            let item = PlannerItem(title: title, kind: kind, date: days.flatMap { cal.date(byAdding: .day, value: $0, to: now) })
            item.notes = notes
            item.list = list
            context.insert(item)
            return item
        }
        let chase = item("Await client <documents>", .task, in: client, days: -2)
        let draft = item("Draft the course proposal", .task, in: client, days: 5)
        let meeting = item("Kick-off call", .appointment, in: client, days: 3)
        let page = item("Client Overview", .page, in: client, notes: "Page: reports/x.html")
        let finished = item("Send invoice", .task, in: client, days: -10)
        finished.isDone = true
        finished.isArchived = true
        finished.completedAt = cal.date(byAdding: .day, value: -9, to: now)
        try context.save()

        // A board from items alone.
        let active = [chase, draft, meeting, page]
        var input = ProjectBoardHTML.Input(name: client.name, path: ProjectBoardView.path(of: client), created: client.createdAt,
                                           loaded: .init(), items: active, finished: [finished], ato: .ongoing,
                                           dark: false, now: now)
        check(input.path == ["SWDA ATO"], "breadcrumb stops below Projects, got \(input.path)")
        var html = ProjectBoardHTML.render(input)
        check(html.contains("Await client &lt;documents&gt;"), "titles are escaped")
        check(!html.contains("<documents>"), "no raw HTML from a title")
        check(html.contains("Waiting on others"), "kanban is drawn")
        check(html.contains("data-open=\"\(chase.id.uuidString)\""), "to-do cards open their item")
        check(html.contains("data-open=\"\(page.id.uuidString)\""), "pages are listed")
        check(html.contains("Overdue"), "an overdue to-do is flagged")
        check(html.contains("At risk"), "an overdue to-do puts the project at risk when the agent says nothing")
        check(html.contains("No emails logged yet"), "an empty email log says so")
        check(html.contains("Kick-off call"), "appointments go on the timeline")
        check(html.contains("ATO · Ongoing"), "ATO status chip")
        try output.map { try html.write(to: $0.appendingPathComponent("items-only.html"), atomically: true, encoding: .utf8) }

        // Board files: parent beats no parent, the twin's file isn't used, a bad file is reported.
        let dir = ProjectBoardStore.directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"list":"client a","title":"Loose"}"#.write(to: dir.appendingPathComponent("loose.json"), atomically: true, encoding: .utf8)
        try #"{"list":"Client A","parent":"WSQ","title":"Twin"}"#.write(to: dir.appendingPathComponent("twin.json"), atomically: true, encoding: .utf8)
        var loaded = ProjectBoardStore.load(name: "Client A", parent: "SWDA ATO")
        check(loaded.data?.title == "Loose", "a file without a parent matches any folder of that name, got \(loaded.data?.title ?? "nil")")
        let full = """
        {"list":"Client A","parent":"SWDA ATO","title":"Client A Pte Ltd","health":"waiting","status":"Submitted",
         "stages":[{"name":"Start","state":"done"},{"name":"Review","state":"current"},{"name":"Done","state":"pending"}],
         "timeline":[{"title":"Build pack","lane":"us","start":"2026-10-01","end":"2026-10-20"},{"title":"Submitted","lane":"milestone","start":"2026-10-21"}],
         "board":[{"column":"confirm","title":"Which course first?"},{"column":"done","title":"Paid","date":"1 Oct"}],
         "emails":[{"date":"2026-10-02 09:30","dir":"in","type":"client","subject":"Hello <b>","url":"https://mail.google.com/x"},
                   {"date":"2026-10-03","dir":"out","subject":"Reply","url":"javascript:alert(1)"}],
         "folders":[{"label":"Folder","path":"/tmp"},{"label":"Drive","url":"https://drive.google.com/x"}]}
        """
        try full.write(to: dir.appendingPathComponent("client-a.json"), atomically: true, encoding: .utf8)
        loaded = ProjectBoardStore.load(name: "Client A", parent: "SWDA ATO")
        check(loaded.data?.title == "Client A Pte Ltd", "a file naming the parent wins")
        check(ProjectBoardStore.load(name: "Client A", parent: "WSQ").data?.title == "Twin", "the twin gets its own file")
        input.loaded = loaded
        html = ProjectBoardHTML.render(input)
        check(html.contains("2 of 3 stages") == false && html.contains("1 of 3 stages"), "progress counts done stages")
        check(html.contains("To confirm"), "the To confirm column shows when it has cards")
        check(html.contains("Hello &lt;b&gt;"), "email subjects are escaped")
        check(!html.contains("javascript:"), "only web links become links")
        check(html.contains("data-folder=\"0\""), "folders open through the app")
        check(html.contains("href=\"https://drive.google.com/x\""), "web folders are links")
        check(html.contains("Build pack"), "agent timeline rows are drawn")
        try output.map { try html.write(to: $0.appendingPathComponent("with-board-file.html"), atomically: true, encoding: .utf8) }

        // An agent card that is also a Planner to-do shows once; a long history shares one row.
        let events = (1...8).map { #"{"title":"Event \#($0)","lane":"milestone","start":"2026-10-0\#($0)"}"# }.joined(separator: ",")
        try """
        {"list":"Client A","parent":"SWDA ATO","board":[{"column":"next","title":"Draft the course proposal!"}],"timeline":[\(events)]}
        """.write(to: dir.appendingPathComponent("client-a.json"), atomically: true, encoding: .utf8)
        input.loaded = ProjectBoardStore.load(name: "Client A", parent: "SWDA ATO")
        html = ProjectBoardHTML.render(input)
        check(!html.contains("Draft the course proposal!") && html.contains("Draft the course proposal"),
              "a to-do on both the board file and Planner shows once, as the Planner item")
        check(html.contains("8 events"), "eight milestones share one row")
        check(html.contains("Latest milestones"), "the latest milestones are listed under the chart")

        try #"{"list":"Client A","parent":"SWDA ATO","stages":"oops"}"#.write(to: dir.appendingPathComponent("zz-bad.json"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: dir.appendingPathComponent("zz-bad.json").path)
        loaded = ProjectBoardStore.load(name: "Client A", parent: "SWDA ATO")
        check(loaded.error?.contains("zz-bad.json") == true, "a newer unreadable file is reported, got \(loaded.error ?? "nil")")
        input.loaded = loaded
        check(ProjectBoardHTML.render(input).contains("can't be read"), "the board says the file can't be read")

        // Real board files, rendered with in-memory items only.
        if let real = ProcessInfo.processInfo.environment["PLANNER_WORKSPACE"], let output {
            HermesBridge.workspaceURL = URL(fileURLWithPath: real)
            let files = (try? FileManager.default.contentsOfDirectory(at: ProjectBoardStore.directory, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                guard let head = try? JSONDecoder().decode(ProjectBoardData.self, from: Data(contentsOf: file)), let name = head.list else { continue }
                for dark in [false, true] {
                    let board = ProjectBoardHTML.Input(name: name, path: head.parent.map { [$0] } ?? [], created: now,
                                                       loaded: ProjectBoardStore.load(name: name, parent: head.parent),
                                                       items: [], finished: [], ato: .ongoing, dark: dark, now: now)
                    let out = output.appendingPathComponent(file.deletingPathExtension().lastPathComponent + (dark ? "-dark" : "") + ".html")
                    try ProjectBoardHTML.render(board).write(to: out, atomically: true, encoding: .utf8)
                    print("rendered \(out.path)")
                }
            }
        }

        print(failures == 0 ? "All project board tests passed." : "\(failures) failure(s).")
        exit(failures == 0 ? 0 : 1)
    }
}
