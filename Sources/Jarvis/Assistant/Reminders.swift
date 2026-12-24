import Foundation

/// Things to say later. They survive a restart, and what came due while the Mac slept is said when it wakes.
final class Reminders {
    struct Reminder: Codable, Equatable {
        let id: Int
        let text: String
        let date: Date
    }

    var onDue: ((Reminder) async -> Void)?

    private(set) var pending: [Reminder] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: "reminders") }
    }
    private var waiting: Task<Void, Never>?

    func start() {
        if let data = UserDefaults.standard.data(forKey: "reminders"), let saved = try? JSONDecoder().decode([Reminder].self, from: data) { pending = saved }
        wait()
    }

    func add(_ text: String, at date: Date) -> Reminder {
        let reminder = Reminder(id: (pending.map(\.id).max() ?? 0) + 1, text: text, date: date)
        pending = (pending + [reminder]).sorted { $0.date < $1.date }
        wait()
        return reminder
    }

    /// Without a number, all of them.
    func cancel(_ id: Int?) -> Int {
        let before = pending.count
        pending.removeAll { id == nil || $0.id == id }
        wait()
        return before - pending.count
    }

    private func wait() {
        waiting?.cancel()
        waiting = Task { [weak self] in
            while !Task.isCancelled, let next = self?.pending.first {
                // The clock can be set, and the Mac can sleep, so look again now and then instead of trusting one long wait.
                let left = next.date.timeIntervalSinceNow
                if left > 0 {
                    try? await Task.sleep(for: .seconds(min(left, 30)))
                    continue
                }
                self?.pending.removeAll { $0 == next }
                await self?.onDue?(next)
            }
        }
    }
}
