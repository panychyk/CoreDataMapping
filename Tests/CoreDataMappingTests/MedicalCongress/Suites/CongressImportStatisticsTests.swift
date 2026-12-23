import CoreDataMapping
import Testing

/// Counts input values separately from changes reported by successful saves.
/// Only owned rows disappear, and each call observes only its own context.
///
/// - `emptyInput`: skips mapping and returns zero counts and duration.
/// - `invalidSize`: rejects invalid sizes before mapping.
/// - `resourceBatches`: counts five inserts across three batches.
/// - `repeatedIdentity`: three inputs create one row and update it once.
/// - `noChanges`: completing a batch does not require a save.
/// - `graphChanges`: counts an owned deletion and its cascade while preserving shared rows.
/// - `failedBatch`: mapping, validation and cancellation failures preserve the first save.
/// - `isolatedImports`: simultaneous imports keep separate counts.
@MainActor
@Suite("Medical congress · import statistics")
struct CongressImportStatisticsTests {
    @Test("Empty input returns an empty report")
    func emptyInput() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let report = try await stack.importer.writeReporting([Int64]()) { _, _ in
            Issue.record("Empty input reached the mapper")
        }
        #expect(report.total == 0)
        #expect(report.processed == 0)
        #expect(report.completedBatches == 0)
        #expect(report.duration == .zero)
        expectChanges(report)
    }

    @Test("Invalid sizes fail before writing", arguments: [0, -1])
    func invalidSize(_ size: Int) async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        await #expect(throws: CoreDataImportError.invalidBatchSize(size)) {
            try await stack.importer.writeReporting([1], batchSize: size) { _, _ in
                Issue.record("Invalid size reached the mapper")
            }
        }
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 0)
    }

    @Test("A short final batch contributes its actual size")
    func resourceBatches() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let report = try await stack.importer.writeReporting(
            [Int64(1), 2, 3, 4, 5], batchSize: 2, map: insertResources)
        #expect(report.total == 5)
        #expect(report.processed == 5)
        #expect(report.completedBatches == 3)
        #expect(report.duration > .zero)
        expectChanges(report, inserted: 5)
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 5)
    }

    @Test("Repeated IDs count once per save and once per input")
    func repeatedIdentity() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let inputs = ["First", "Second", "Third"].map { ResourceValue(id: 1, title: $0) }
        let report = try await stack.importer.writeReporting(inputs, batchSize: 2) { batch, storage in
            _ = try storage.upsert(batch, id: \.id, identifiedBy: ResourceAsset.identity) {
                $0.title = $1.title
            }
        }
        #expect(report.total == 3)
        #expect(report.processed == 3)
        #expect(report.completedBatches == 2)
        expectChanges(report, inserted: 1, updated: 1)
        stack.resetViewContext()
        #expect(try stack.fetch(ResourceAsset.self).map(\.title) == ["Third"])
    }

    @Test("Skipped input advances the batch count without changes")
    func noChanges() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let report = try await stack.importer.writeReporting([1, 2], batchSize: 1) { _, _ in }
        #expect(report.processed == 2)
        #expect(report.completedBatches == 2)
        expectChanges(report)
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 0)
    }

    @Test("Removing an appointment cascades to its participant and unlinking keeps the resource")
    func graphChanges() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        var graph = CongressGraphFixture.congress()
        let initial = try await stack.importer.writeReporting([graph], map: GraphWriter.write)
        #expect(initial.processed == 1)
        // 11 shared and catalog rows, 2 events and 21 owned descendants.
        expectChanges(initial, inserted: 34)
        try GraphAssertions.matches(graph, in: stack)

        graph.events[0].appointments.removeLast()
        graph.events[0].tracks[0].sessions[0].resourceIDs = [31]
        let report = try await stack.importer.writeReporting([graph], map: GraphWriter.write)
        #expect(report.inserted == 0)
        #expect(report.deleted == 2)
        #expect(report.updated > 0)
        try GraphAssertions.matches(graph, in: stack)
        let shared = try #require(stack.fetch(ResourceAsset.self).first { $0.id == 30 })
        #expect(shared.sessions?.count == 1)
    }

    @Test("Failures keep earlier commits and retry starts fresh", arguments: ImportFailure.allCases)
    func failedBatch(_ failure: ImportFailure) async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let gate = ControlledImportGate()
        defer { gate.release() }
        let task = Task {
            try await stack.importer.writeReporting([Int64(1), 2], batchSize: 1) { ids, storage in
                try insertResources(ids, storage)
                if ids == [2] { try failure.trigger(in: storage, gate: gate) }
            }
        }
        try await failure.verify(task, gate: gate)
        stack.resetViewContext()
        #expect(try stack.fetch(ResourceAsset.self).map(\.id) == [1])
        let retry = try await stack.importer.writeReporting([Int64(2)], map: insertResources)
        #expect(retry.processed == 1)
        #expect(retry.completedBatches == 1)
        expectChanges(retry, inserted: 1)
        stack.resetViewContext()
        #expect(try stack.fetch(ResourceAsset.self).map(\.id).sorted() == [1, 2])
    }

    @Test("Another context can save while the first importer is mapping")
    func isolatedImports() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let gate = ControlledImportGate()
        defer { gate.release() }
        let first = Task {
            try await stack.importer.writeReporting([Int64(1), 2], batchSize: 1) { ids, storage in
                try insertResources(ids, storage)
                if ids == [2] { try gate.pauseAfterMapping() }
            }
        }
        try await gate.waitUntilMapped()
        let other = CoreDataImporter(context: stack.container.newBackgroundContext())
        let second = try await other.writeReporting([Int64(3)], map: insertResources)
        gate.release()
        expectChanges(try await first.value, inserted: 2)
        expectChanges(second, inserted: 1)
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 3)
    }

    private func expectChanges(
        _ report: CoreDataImportStatistics, inserted: Int = 0, updated: Int = 0, deleted: Int = 0
    ) {
        #expect(report.inserted == inserted)
        #expect(report.updated == updated)
        #expect(report.deleted == deleted)
    }
}
