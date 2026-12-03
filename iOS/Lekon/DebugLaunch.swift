#if DEBUG
import Foundation
import LekonCore
import LekonMobile

/// Debug-only launch arguments for simulator screenshots: `-LekonDemo YES` opens a separate demo database, reseeded on every launch,
/// and `-LekonScreen <name>` opens one screen. A release build never compiles this, and the demo database never touches the real one.
enum DebugLaunch {
    static func demoStore() throws -> LekonStore? {
        guard UserDefaults.standard.bool(forKey: "LekonDemo") else { return nil }
        let folder = StoreLocation.userHome.appendingPathComponent("Library/Application Support/LekonDemo", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let url = folder.appendingPathComponent("lekon.sqlite")
        try seed(url)
        return try LekonStore.open(databaseURL: url, origin: PhoneStore.origin)
    }

    @MainActor static func openRequestedScreen(model: LekonModel) {
        guard let screen = UserDefaults.standard.string(forKey: "LekonScreen") else { return }
        let navigator = Navigator.shared
        switch screen {
        case "inbox": navigator.tab = .inbox
        case "clarify":
            navigator.tab = .inbox
            if let id = model.inbox.first?.id { navigator.paths[.inbox] = [.task(id)] }
        case "lists": navigator.tab = .lists
        case "waiting": navigator.tab = .lists; navigator.bucket = .waitingFor
        case "projects": navigator.tab = .projects
        case "project":
            navigator.tab = .projects
            if let id = model.projects.first(where: { !model.isStalled($0) })?.id { navigator.paths[.projects] = [.project(id)] }
        case "task":
            navigator.tab = .today
            if let id = model.today?.committed.first(where: { $0.status != .done })?.id { navigator.paths[.today] = [.task(id)] }
        case "capture": navigator.capturing = true
        default: navigator.tab = .today
        }
    }

    private static func seed(_ url: URL) throws {
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let before = try LekonStore.open(databaseURL: url, origin: PhoneStore.origin, now: { yesterday })
        let kitchen = try before.saveProject(title: "Kitchen renovation")
        let planning = try before.saveProject(title: "Q1 planning")
        _ = try before.saveProject(title: "Health")
        let phone = try before.saveContext(label: "Phone")
        let computer = try before.saveContext(label: "Computer")
        let errands = try before.saveContext(label: "Errands")
        func next(_ store: LekonStore, _ title: String, project: Project? = nil, tags: [Context] = [], due: String? = nil, minutes: Int? = nil) throws -> LekonTask {
            try store.clarify(try store.capture(Capture(title: title)).id, as: Clarification(disposition: .nextAction, project: project.map { .existing($0.id) }, tags: tags.map(\.id), due: due, estimateMinutes: minutes, duplicates: .allow))
        }
        let roadmap = try next(before, "Draft the Q1 roadmap outline", project: planning, tags: [computer], minutes: 45)
        let tiles = try next(before, "Call the tile supplier about samples", project: kitchen, tags: [phone])
        let electrician = try next(before, "Book the electrician", project: kitchen, tags: [phone])
        for task in [roadmap, tiles, electrician] { _ = try before.commitToday(task.id) }
        _ = try before.complete(electrician.id)

        let store = try LekonStore.open(databaseURL: url, origin: PhoneStore.origin)
        _ = try next(store, "Pay the contractor deposit", project: kitchen, due: DateResolver().day(yesterday))
        _ = try next(store, "Renew the parking permit", tags: [computer], due: "today")
        let budget = try next(store, "Review the budget spreadsheet", project: planning, tags: [computer], minutes: 30)
        let cleaning = try next(store, "Pick up dry cleaning", tags: [errands])
        _ = try store.commitToday(budget.id); _ = try store.commitToday(cleaning.id); _ = try store.complete(cleaning.id)
        _ = try next(store, "Email Dana the meeting notes", project: planning, tags: [computer], minutes: 10)
        _ = try next(store, "Order cabinet handles", project: kitchen, tags: [computer])
        _ = try store.clarify(try store.capture(Capture(title: "Quote from the plumber")).id, as: Clarification(disposition: .waitingFor("Marco"), project: .existing(kitchen.id), duplicates: .allow))
        _ = try store.clarify(try store.capture(Capture(title: "Dentist cleaning")).id, as: Clarification(disposition: .scheduled("next fri 10am"), project: .existing("Health"), duplicates: .allow))
        _ = try store.clarify(try store.capture(Capture(title: "Learn to bake sourdough")).id, as: Clarification(disposition: .someday, duplicates: .allow))
        _ = try store.capture(Capture(title: "Gift idea for Mom's birthday", notes: "She mentioned a pottery class."))
        _ = try store.capture(Capture(title: "Look into a standing desk"))
        _ = try store.capture(Capture(title: "Ask about the team offsite date"))
    }
}
#endif
