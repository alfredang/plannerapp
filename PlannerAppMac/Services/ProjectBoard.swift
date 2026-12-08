import Foundation

/// What an agent (Helm) knows about one project that Planner items can't hold: where it stands,
/// its stages, a Gantt timeline, a kanban of the work, the important client emails and the
/// project folders. One JSON file per project in `<workspace>/projects/`, matched to its
/// Planner folder by list name (and parent, when two folders share a name). Mac only, kept
/// out of iCloud and this public repo: client names and emails live only in the workspace.
///
/// Every field is optional, so an agent can start with a summary and add the rest later. The
/// board view merges it with the folder's own to-dos, appointments and pages.
struct ProjectBoardData: Codable, Equatable {
    var list: String?
    var parent: String?
    var title: String?
    var subtitle: String?
    var updated: String?
    var updatedBy: String?
    /// One line: "Waiting for SWDA review".
    var status: String?
    /// on-track | waiting | action | at-risk | blocked | done | closed (Helm's set)
    var health: String?
    var waitingOn: String?
    var next: Next?
    var summary: String?
    var facts: [Fact]?
    var stages: [Stage]?
    /// Optional fixed range for the Gantt chart (yyyy-MM-dd); otherwise it fits the data.
    var timelineStart: String?
    var timelineEnd: String?
    var timeline: [Bar]?
    var board: [Card]?
    var emails: [Email]?
    /// A caution under the emails ("No client email since 5 Nov…").
    var emailNote: String?
    var folders: [Folder]?
    var sources: String?

    struct Next: Codable, Equatable { var date: String?; var text: String? }
    struct Fact: Codable, Equatable { var label: String?; var value: String?; var detail: String? }
    /// state: done | current | pending
    struct Stage: Codable, Equatable { var name: String?; var date: String?; var state: String? }
    /// lane: us | client | external | milestone. A milestone needs only `start`.
    struct Bar: Codable, Equatable {
        var title: String?; var lane: String?; var start: String?; var end: String?; var detail: String?
    }
    /// column: next | waiting | confirm | done
    struct Card: Codable, Equatable {
        var column: String?; var title: String?; var detail: String?; var date: String?; var icon: String?
    }
    /// dir: in | out. type: client | reply | meet | gov | pay | inv | other (sets the icon).
    struct Email: Codable, Equatable {
        var date: String?; var dir: String?; var type: String?; var from: String?
        var subject: String?; var detail: String?; var url: String?
    }
    /// `path` opens in Finder; `url` opens in the browser; `page` (reports/…) opens in the page window.
    struct Folder: Codable, Equatable {
        var label: String?; var detail: String?; var path: String?; var url: String?; var page: String?
    }
}

enum ProjectBoardStore {
    static var directory: URL { HermesBridge.workspaceURL.appendingPathComponent("projects", isDirectory: true) }

    struct Loaded: Equatable {
        var data: ProjectBoardData?
        var file: String?
        /// A file that names this folder but can't be read, so the agent's mistake is visible.
        var error: String?
        var modified: Date?
    }

    /// The board file for the folder `name` under `parent`. A file naming a parent beats one
    /// that doesn't; among equals, the newest wins. Reads files, so call it off the main thread.
    static func load(name: String, parent: String?) -> Loaded {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return Loaded() }
        var best: (score: Int, date: Date, loaded: Loaded)?
        for file in files where file.pathExtension.lowercased() == "json" {
            guard let raw = try? Data(contentsOf: file) else { continue }
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            // Match on the names first, so one bad file doesn't hide another folder's board.
            guard let head = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let list = head["list"] as? String, same(list, name) else { continue }
            let fileParent = head["parent"] as? String
            if let fileParent, let parent, !same(fileParent, parent) { continue }
            let score = fileParent == nil ? 1 : 2
            var loaded = Loaded(file: file.lastPathComponent, modified: date)
            do { loaded.data = try JSONDecoder().decode(ProjectBoardData.self, from: raw) }
            catch { loaded.error = "\(file.lastPathComponent): \(describe(error))" }
            if best == nil || score > best!.score || (score == best!.score && date > best!.date) {
                best = (score, date, loaded)
            }
        }
        return best?.loaded ?? Loaded()
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(b.trimmingCharacters(in: .whitespaces)) == .orderedSame
    }

    private static func describe(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
            let path = c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return (path.isEmpty ? "" : path + ": ") + c.debugDescription
        case .keyNotFound(let key, _):
            return "missing \(key.stringValue)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Dates in board files: yyyy-MM-dd, optionally with a time ("yyyy-MM-dd HH:mm" or ISO 8601).
    static func date(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        for format in formats {
            if let date = format.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private static let formats: [DateFormatter] = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"].map {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = $0
        return f
    }
}

extension PlannerList {
    /// A single project: a folder under the Projects list with no sub-folders. Its pane opens
    /// on the project board instead of a list of items.
    var isProjectFolder: Bool {
        guard (children ?? []).isEmpty else { return false }
        var node = parent
        while let current = node {
            if current.parent == nil {
                return current.name.caseInsensitiveCompare("Projects") == .orderedSame
            }
            node = current.parent
        }
        return false
    }
}
