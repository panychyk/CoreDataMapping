import CoreData
import os

public nonisolated enum CoreDataImportError: Error, Equatable {
    case invalidBatchSize(Int)
    case mutationDuringRead
}

/// Serializes imports on a dedicated private, store-backed context. Do not
/// schedule other work on that context outside this importer. All access is
/// confined to `perform`; only Sendable values leave its queue.
/// Share one importer between repositories that write overlapping graphs.
public nonisolated final class CoreDataImporter: @unchecked Sendable {
    public static let defaultBatchSize = 500

    private let context: NSManagedObjectContext
    private let onOperationEnqueued: (@Sendable () -> Void)?

    public init(context: NSManagedObjectContext) {
        Self.validate(context)
        self.context = context
        self.onOperationEnqueued = nil
    }

    // Lets contract tests observe actual queue admission without exposing a public hook.
    internal init(
        context: NSManagedObjectContext,
        onOperationEnqueued: @escaping @Sendable () -> Void
    ) {
        Self.validate(context)
        self.context = context
        self.onOperationEnqueued = onOperationEnqueued
    }

    private static func validate(_ context: NSManagedObjectContext) {
        context.performAndWait {
            precondition(
                context.concurrencyType == .privateQueueConcurrencyType,
                "CoreDataImporter requires a private-queue context"
            )
            precondition(
                context.parent == nil && context.persistentStoreCoordinator != nil,
                "CoreDataImporter requires a context connected directly to a store coordinator"
            )
        }
    }

    /// Commits complete graphs in bounded root batches. A failed or cancelled
    /// batch is rolled back; earlier committed batches remain available to retry.
    /// The mapper must not save/reset the context or let managed objects escape.
    public func write<DTO: Sendable>(
        _ dtos: [DTO],
        batchSize: Int = CoreDataImporter.defaultBatchSize,
        map: @escaping @Sendable ([DTO], CoreDataStorage) throws -> Void
    ) async throws {
        try Self.validate(batchSize: batchSize)
        try await perform { context, cancellation in
            try Self.process(
                dtos, batchSize: batchSize, context: context, cancellation: cancellation, map: map
            )
        }
    }

    /// Writes with the same batching and rollback rules as `write`. Returns
    /// statistics only if the entire call succeeds.
    public func writeReporting<DTO: Sendable>(
        _ dtos: [DTO],
        batchSize: Int = CoreDataImporter.defaultBatchSize,
        map: @escaping @Sendable ([DTO], CoreDataStorage) throws -> Void
    ) async throws -> CoreDataImportStatistics {
        try await reportingWrite(dtos, batchSize: batchSize, progress: nil, map: map)
    }

    /// Calls `progress` synchronously on the importer queue after each completed
    /// batch, including unchanged batches. Return promptly and never wait for
    /// another operation on this importer. Empty input emits no progress.
    /// On success the final snapshot is also the return value. Earlier
    /// snapshots remain valid if a later batch fails or is cancelled.
    public func writeReporting<DTO: Sendable>(
        _ dtos: [DTO],
        batchSize: Int = CoreDataImporter.defaultBatchSize,
        progress: @escaping @Sendable (CoreDataImportStatistics) -> Void,
        map: @escaping @Sendable ([DTO], CoreDataStorage) throws -> Void
    ) async throws -> CoreDataImportStatistics {
        try await reportingWrite(dtos, batchSize: batchSize, progress: progress, map: map)
    }

    /// Reads bounded batches on the same queue as writes. Call after `write` to
    /// project the final graph, including shared objects changed by later batches.
    /// Managed objects are reset after each batch; returned values accumulate.
    public func read<Input: Sendable, Value: Sendable>(
        _ inputs: [Input],
        batchSize: Int = CoreDataImporter.defaultBatchSize,
        map: @escaping @Sendable ([Input], CoreDataStorage) throws -> [Value]
    ) async throws -> [Value] {
        try Self.validate(batchSize: batchSize)
        return try await perform { context, cancellation in
            var result: [Value] = []
            try Self.process(
                inputs, batchSize: batchSize, context: context, cancellation: cancellation
            ) { batch, storage in
                let values = try map(batch, storage)
                guard !storage.context.hasChanges else {
                    throw CoreDataImportError.mutationDuringRead
                }
                return values
            } didComplete: { _, values in
                result.append(contentsOf: values)
            }
            return result
        }
    }

    /// One atomic operation for small writes and reads.
    public func transaction<Value: Sendable>(
        _ operation: @escaping @Sendable (NSManagedObjectContext) throws -> Value
    ) async throws -> Value {
        try await perform { context, cancellation in
            let value = try operation(context)
            try Self.checkCancellation(cancellation)
            if context.hasChanges {
                try context.save()
            }
            return value
        }
    }

    private func reportingWrite<DTO: Sendable>(
        _ dtos: [DTO],
        batchSize: Int,
        progress: (@Sendable (CoreDataImportStatistics) -> Void)?,
        map: @escaping @Sendable ([DTO], CoreDataStorage) throws -> Void
    ) async throws -> CoreDataImportStatistics {
        try Self.validate(batchSize: batchSize)
        return try await perform { context, cancellation in
            guard !dtos.isEmpty else { return .empty }
            let start = ContinuousClock.now
            let changes = OSAllocatedUnfairLock(initialState: SavedChanges())
            let observer = Self.observeSaves(in: context, changes: changes)
            defer { NotificationCenter.default.removeObserver(observer) }

            var latest = CoreDataImportStatistics.empty
            try Self.process(
                dtos, batchSize: batchSize, context: context, cancellation: cancellation, map: map
            ) { count, _ in
                let saved = changes.withLock { $0 }
                latest = CoreDataImportStatistics(
                    total: dtos.count, processed: latest.processed + count,
                    inserted: saved.inserted, updated: saved.updated, deleted: saved.deleted,
                    completedBatches: latest.completedBatches + 1, duration: start.duration(to: .now))
                progress?(latest)
            }
            return latest
        }
    }

    private struct SavedChanges {
        var inserted = 0
        var updated = 0
        var deleted = 0
    }

    private static func observeSaves(
        in context: NSManagedObjectContext,
        changes: OSAllocatedUnfairLock<SavedChanges>
    ) -> NSObjectProtocol {
        // Synchronous delivery makes counts available before save() returns.
        NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didSaveObjectIDsNotification,
            object: context, queue: nil
        ) { notification in
            let info = notification.userInfo
            let inserted = (info?[NSInsertedObjectIDsKey] as? NSSet)?.count ?? 0
            let updated = (info?[NSUpdatedObjectIDsKey] as? NSSet)?.count ?? 0
            let deleted = (info?[NSDeletedObjectIDsKey] as? NSSet)?.count ?? 0
            changes.withLock {
                $0.inserted += inserted
                $0.updated += updated
                $0.deleted += deleted
            }
        }
    }

    private static func validate(batchSize: Int) throws {
        guard batchSize > 0 else {
            throw CoreDataImportError.invalidBatchSize(batchSize)
        }
    }

    private static func process<DTO: Sendable, BatchResult: Sendable>(
        _ dtos: [DTO],
        batchSize: Int,
        context: NSManagedObjectContext,
        cancellation: OSAllocatedUnfairLock<Bool>,
        map: ([DTO], CoreDataStorage) throws -> BatchResult,
        didComplete: (Int, BatchResult) -> Void = { _, _ in }
    ) throws {
        for start in stride(from: 0, to: dtos.count, by: batchSize) {
            try autoreleasepool {
                try checkCancellation(cancellation)
                let end = start + min(batchSize, dtos.count - start)
                let result = try map(Array(dtos[start..<end]), CoreDataStorage(context: context))
                try checkCancellation(cancellation)
                if context.hasChanges {
                    try context.save()
                }
                context.reset()
                didComplete(end - start, result)
            }
        }
    }

    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (
            NSManagedObjectContext, OSAllocatedUnfairLock<Bool>
        ) throws -> Value
    ) async throws -> Value {
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                context.perform { [context] in
                    context.mergePolicy = NSMergePolicy.mergeByPropertyObjectTrump
                    context.undoManager = nil
                    let result: Result<Value, Error>
                    do {
                        try Self.checkCancellation(cancellation)
                        result = .success(try operation(context, cancellation))
                    } catch {
                        context.rollback()
                        result = .failure(error)
                    }
                    context.reset()
                    continuation.resume(with: result)
                }
                onOperationEnqueued?()
            }
        } onCancel: {
            cancellation.withLock { $0 = true }
        }
    }

    private static func checkCancellation(_ cancellation: OSAllocatedUnfairLock<Bool>) throws {
        if cancellation.withLock({ $0 }) {
            throw CancellationError()
        }
    }
}
