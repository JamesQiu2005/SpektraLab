import Foundation

@main
struct CameraClockTest {
    @MainActor static func main() async throws {
        let a = CameraClock.Shot(id: "A", time: "2025-01-01T00:00:37")
        let b = CameraClock.Shot(id: "B", time: "2024-12-31T23:59:00")
        let c = CameraClock.Shot(id: "C", time: "2024-12-31T23:59:05")
        let plan = try CameraClock.plan(reference: a, anchor: b, targets: [b,c,c])
        guard plan.seconds == 97, plan.changes.map(\.after) == [a.time, "2025-01-01T00:00:42"],
              plan.changes.map(\.before) == [b.time, c.time] else { fatalError("midnight, variant or direction") }
        let reverse = try CameraClock.plan(reference: b, anchor: a, targets: [a])
        guard reverse.seconds == -97, reverse.changes.first?.after == b.time else { fatalError("reverse") }
        for invalid in ["", "2025-02-29T09:00:00", "2025-01-01T00:00:00Z"] {
            let bad = CameraClock.Shot(id: "D", time: invalid)
            guard (try? CameraClock.plan(reference: a, anchor: b, targets: [b,bad])) == nil else { fatalError("invalid") }
        }
        guard (try? CameraClock.plan(reference: a, anchor: b, targets: [a,b])) == nil,
              (try? CameraClock.plan(reference: a, anchor: b, targets: [c])) == nil else { fatalError("scope") }
        let spring = try CameraClock.plan(reference: .init(id: "D", time: "2024-03-10T03:00:00"),
                                          anchor: .init(id: "E", time: "2024-03-10T01:59:59"),
                                          targets: [.init(id: "E", time: "2024-03-10T01:59:59")])
        guard spring.seconds == 3601 else { fatalError("clock strings have no time zone") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history.json")
        let initial = [a.id: a.time, b.id: b.time, c.id: c.time]
        var times = initial
        var partial = true
        func run(_ operation: CameraClock.Plan, undo: Bool = false) async throws {
            try await CameraClock.apply(operation, undo: undo, file: file, read: { _ in times }, write: { batch in
                for item in batch {
                    times[item.id] = item.time
                    if partial { break }
                }
            })
        }
        do { try await run(plan); fatalError("partial write accepted") } catch CameraClock.Failure.incomplete {}
        guard times == initial, try CameraClock.History.load(file).entries.isEmpty else { fatalError("rollback") }
        partial = false
        try await run(plan)
        let saved = try CameraClock.History.load(file)
        guard let savedPlan = saved.entries.last, savedPlan == plan, times[b.id] == a.time else { fatalError("history") }
        times[c.id] = "2026-01-01T00:00:00"
        do { try await run(savedPlan, undo: true); fatalError("stale undo") } catch CameraClock.Failure.stale {}
        guard times[b.id] == a.time else { fatalError("partial stale undo") }
        times[c.id] = plan.changes.last?.after
        try await run(savedPlan, undo: true)
        guard times == initial, try CameraClock.History.load(file).entries.isEmpty else { fatalError("undo") }
        print("camera clock: midnight, reverse, variants, scope, dates, DST, partial writes, persisted undo and stale data passed")
    }
}
