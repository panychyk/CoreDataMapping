@testable import CoreDataMapping
import os
import Testing

/// Progress follows completed batches in queue order. A failed batch adds
/// no progress and cannot invalidate the preceding commit.
///
/// - `cumulativeProgress`: five inputs produce three snapshots and the last is returned.
/// - `mixedChanges`: an unchanged batch retains prior counts and later saves add deltas.
/// - `emptyInput`: empty input is complete without a callback.
/// - `singleBatch`: both saved and unchanged batches report exactly once.
/// - `failedBatch`: failure or cancellation reports only the first commit.
/// - `queuedCancellation`: a cancelled waiting call runs neither closure.
/// - `serializedProgress`: calls on one importer cannot mix their progress.
@MainActor
@Suite("Medical congress · import progress")
struct CongressImportProgressTests {
    @Test("Five inputs in batches of two report 40%, 80% and 100%")
    func cumulativeProgress() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let log = ProgressLog()
        let result = try await stack.importer.writeReporting(
            [Int64(1), 2, 3, 4, 5], batchSize: 2, progress: log.record
        ) { ids, storage in
            #expect(log.snapshots.count == Int(ids[0] - 1) / 2)
            try insertResources(ids, storage)
        }
        let snapshots = log.snapshots
        #expect(snapshots.map(\.total) == [5, 5, 5])
        #expect(snapshots.map(\.processed) == [2, 4, 5])
        #expect(snapshots.map(\.inserted) == [2, 4, 5])
        #expect(snapshots.map(\.completedBatches) == [1, 2, 3])
        #expect(snapshots.map(\.fractionCompleted) == [0.4, 0.8, 1])
        #expect(snapshots.map(\.duration) == snapshots.map(\.duration).sorted())
        let last = try #require(snapshots.last)
        #expect(result.total == last.total)
        #expect(result.processed == last.processed)
        #expect(result.completedBatches == last.completedBatches)
        #expect(result.inserted == last.inserted)
        #expect(result.updated == last.updated)
        #expect(result.deleted == last.deleted)
        #expect(result.duration == last.duration)
        #expect(result.fractionCompleted == last.fractionCompleted)
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 5)
    }

    @Test("An unchanged batch preserves earlier changes without counting them again")
    func mixedChanges() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let log = ProgressLog()
        let ids = [Int64(1), 2]
        let result = try await stack.importer.writeReporting(
            [1, 2, 3], batchSize: 1, progress: log.record
        ) { batch, storage in
            if batch == [1] {
                try insertResources(ids, storage)
            } else if batch == [3] {
                let rows = try storage.existing(ids: ids, identifiedBy: ResourceAsset.identity)
                rows[1]?.title = "Revised"
                storage.context.delete(try #require(rows[2]))
            }
        }
        #expect(log.snapshots.map(\.inserted) == [2, 2, 2])
        #expect(log.snapshots.map(\.updated) == [0, 0, 1])
        #expect(log.snapshots.map(\.deleted) == [0, 0, 1])
        #expect(result.updated == 1)
        #expect(result.deleted == 1)
        stack.resetViewContext()
        let rows = try stack.fetch(ResourceAsset.self)
        #expect(rows.map(\.id) == [1])
        #expect(rows.first?.title == "Revised")
    }

    @Test("Empty input returns complete without mapping or progress")
    func emptyInput() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let log = ProgressLog()
        let result = try await stack.importer.writeReporting([Int64](), progress: log.record) {
            _, _ in Issue.record("Empty input reached the mapper")
        }
        #expect(log.snapshots.isEmpty)
        #expect(result.fractionCompleted == 1)
        #expect(result.duration == .zero)
    }

    @Test("One batch reports exactly once with or without a save", arguments: [true, false])
    func singleBatch(_ save: Bool) async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let log = ProgressLog()
        let result = try await stack.importer.writeReporting(
            [Int64(1)], progress: log.record
        ) { ids, storage in
            if save { try insertResources(ids, storage) }
        }
        #expect(log.snapshots.map(\.fractionCompleted) == [1])
        #expect(log.snapshots.map(\.inserted) == [save ? 1 : 0])
        #expect(result.completedBatches == 1)
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == (save ? 1 : 0))
    }

    @Test("Only the committed batch emits progress", arguments: ImportFailure.allCases)
    func failedBatch(_ failure: ImportFailure) async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let log = ProgressLog()
        let gate = ControlledImportGate()
        defer { gate.release() }
        let task = Task {
            try await stack.importer.writeReporting(
                [Int64(1), 2], batchSize: 1, progress: log.record
            ) { ids, storage in
                try insertResources(ids, storage)
                if ids == [2] { try failure.trigger(in: storage, gate: gate) }
            }
        }
        try await failure.verify(task, gate: gate)
        #expect(log.snapshots.map(\.fractionCompleted) == [0.5])
        #expect(log.snapshots.map(\.inserted) == [1])
        stack.resetViewContext()
        #expect(try stack.fetch(ResourceAsset.self).map(\.id) == [1])
    }

    @Test("Cancellation in the queue skips mapping and progress")
    func queuedCancellation() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let gate = ControlledImportGate()
        defer { gate.release() }
        let importer = CoreDataImporter(
            context: stack.container.newBackgroundContext(), onOperationEnqueued: gate.signalStarted)
        let first = Task {
            try await importer.write([Int64(1)]) { ids, storage in
                try insertResources(ids, storage)
                try gate.pauseAfterMapping()
            }
        }
        try await gate.waitUntilStarted()
        try await gate.waitUntilMapped()
        let log = ProgressLog()
        let queued = Task {
            try await importer.writeReporting([2], progress: log.record) { _, _ in
                Issue.record("Cancelled call reached the mapper")
            }
        }
        try await gate.waitUntilStarted()
        queued.cancel()
        gate.release()
        try await first.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(log.snapshots.isEmpty)
        stack.resetViewContext()
        #expect(try stack.fetch(ResourceAsset.self).map(\.id) == [1])
    }

    @Test("Queued reporting starts after the last callback of the first call")
    func serializedProgress() async throws {
        let stack = try CongressTestStack()
        try await stack.load()
        let gate = ControlledImportGate()
        defer { gate.release() }
        let importer = CoreDataImporter(
            context: stack.container.newBackgroundContext(), onOperationEnqueued: gate.signalStarted)
        let log = ProgressLog()
        let first = Task {
            try await importer.writeReporting(
                [Int64(1), 2, 3], batchSize: 1, progress: log.record
            ) { ids, storage in
                try insertResources(ids, storage)
                if ids == [1] { try gate.pauseAfterMapping() }
            }
        }
        try await gate.waitUntilStarted()
        try await gate.waitUntilMapped()
        let second = Task {
            try await importer.writeReporting(
                [Int64(4), 5], batchSize: 1, progress: log.record, map: insertResources)
        }
        try await gate.waitUntilStarted()
        gate.release()
        #expect(try await first.value.inserted == 3)
        #expect(try await second.value.inserted == 2)
        #expect(log.snapshots.map(\.total) == [3, 3, 3, 2, 2])
        #expect(log.snapshots.map(\.inserted) == [1, 2, 3, 1, 2])
        stack.resetViewContext()
        #expect(try stack.count(ResourceAsset.self) == 5)
    }
}

private struct ProgressLog: Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [CoreDataImportStatistics]())

    var snapshots: [CoreDataImportStatistics] { entries.withLock { $0 } }

    func record(_ snapshot: CoreDataImportStatistics) {
        entries.withLock { $0.append(snapshot) }
    }
}
