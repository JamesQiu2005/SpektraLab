import Foundation

enum CameraClock {
    struct Shot: Codable, Equatable, Sendable {
        let id: String
        let time: String
    }
    struct Change: Codable, Equatable, Sendable {
        let id: String
        let before: String
        let after: String
    }
    struct Plan: Codable, Equatable, Sendable {
        let reference: Shot
        let seconds: Int
        let changes: [Change]
    }
    enum Failure: Error { case invalid, stale, incomplete }
    static func plan(reference: Shot, anchor: Shot, targets: [Shot]) throws -> Plan {
        // Camera times have no zone. A fixed calendar keeps the Mac's own
        // daylight-saving gaps and repeated hours out of the subtraction.
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.calendar = Calendar(identifier: .gregorian)
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        func date(_ text: String) throws -> Date {
            guard text.utf8.count == 19, let d = clock.date(from: text), clock.string(from: d) == text
            else { throw Failure.invalid }
            return d
        }
        guard targets.contains(anchor), !targets.contains(where: { $0.id == reference.id }) else { throw Failure.invalid }
        let seconds = try date(reference.time).timeIntervalSince(date(anchor.time))
        guard seconds != 0 else { throw Failure.invalid }
        var seen: [String: String] = [:]
        var changes: [Change] = []
        for row in targets {
            if let time = seen[row.id] {
                guard time == row.time else { throw Failure.invalid }
                continue
            }
            let shifted = try date(row.time).addingTimeInterval(seconds)
            let value = clock.string(from: shifted)
            guard try date(value) == shifted else { throw Failure.invalid }
            changes.append(Change(id: row.id, before: row.time, after: value))
            seen[row.id] = row.time
        }
        return Plan(reference: reference, seconds: Int(seconds), changes: changes)
    }

    // images.describe can accept some items and reject others. Persist the
    // inverse first. A reopen can then recover even after an interrupted write.
    struct History: Codable, Equatable {
        var entries: [Plan] = []

        static func load(_ file: URL) throws -> Self {
            guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        }

        func save(_ file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self).write(to: file, options: .atomic)
        }
    }

    @MainActor
    static func apply(_ plan: Plan, undo: Bool, file: URL,
                      read: ([String]) async throws -> [String: String],
                      write: ([Shot]) async throws -> Void) async throws {
        var history = try History.load(file)
        let ids = plan.changes.map(\.id)
        let current = try await read(ids + (undo ? [] : [plan.reference.id]))
        if undo {
            guard history.entries.last == plan else { throw Failure.stale }
        } else {
            guard current[plan.reference.id] == plan.reference.time else { throw Failure.stale }
        }
        let updates: [Shot] = try plan.changes.compactMap { item in
            if undo && current[item.id] == item.before { return nil }
            guard current[item.id] == (undo ? item.after : item.before) else { throw Failure.stale }
            return Shot(id: item.id, time: undo ? item.before : item.after)
        }
        if !undo {
            history.entries.append(plan)
            try history.save(file)
        }
        do {
            if !updates.isEmpty { try await write(updates) }
            let actual = try await read(ids)
            guard plan.changes.allSatisfy({ actual[$0.id] == (undo ? $0.before : $0.after) }) else {
                throw Failure.incomplete
            }
        } catch {
            // Keep the journal if the library is unavailable or the rollback
            // fails. Undo itself is retryable and never overwrites a third value.
            if !undo, let partial = try? await read(ids) {
                let restore = plan.changes.compactMap { item in
                    partial[item.id] == item.after ? Shot(id: item.id, time: item.before) : nil
                }
                if !restore.isEmpty { try? await write(restore) }
                if let check = try? await read(ids), plan.changes.allSatisfy({ check[$0.id] == $0.before }) {
                    history.entries.removeLast()
                    try history.save(file)
                }
            }
            throw error
        }
        if undo {
            history.entries.removeLast()
            try history.save(file)
        }
    }
}
