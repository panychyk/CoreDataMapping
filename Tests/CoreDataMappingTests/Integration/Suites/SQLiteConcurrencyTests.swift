@testable import CoreDataMapping
import Foundation
import Testing

/// Two overlapping calls update orders sharing a product. A second SQLite
/// container sees only committed changes to the product and owned items.
///
/// - `queuedUpdateRollsBack`: the first update survives the second call's
///   failure, including after both containers close and the store reopens.
@MainActor
@Suite("SQLite · concurrent order updates")
struct SQLiteConcurrencyTests {
    private enum Failure: Error { case abort }

    @Test("A concurrent reader sees only the committed order and shared product")
    func queuedUpdateRollsBack() async throws {
        let (directory, storeURL) = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = MarketplaceGraphFixture.marketplace()
        let writer = try TestStack(storeURL: storeURL)
        try await writer.load()
        try await writer.write(initial)
        let observer = try TestStack(storeURL: storeURL)
        try await observer.load()

        var committed = initial
        committed.products[0].title = "Desk lamp"
        committed.orders[0].status = "Shipped"
        committed.orders[0].items.removeLast()
        var firstUpdate = committed
        firstUpdate.orders = [committed.orders[0]]
        var secondUpdate = committed
        secondUpdate.products[0].title = "Uncommitted"
        secondUpdate.orders = [committed.orders[1]]
        secondUpdate.orders[0].items.removeAll()
        secondUpdate.orders[0].payments.removeAll()

        let admission = ControlledImportGate()
        let first = ControlledImportGate()
        let second = ControlledImportGate()
        defer {
            first.release()
            second.release()
        }
        let importer = CoreDataImporter(
            context: writer.container.newBackgroundContext(),
            onOperationEnqueued: { admission.signalStarted() }
        )
        let saving = Task {
            try await importer.write([firstUpdate]) { batch, storage in
                try MarketplaceGraphWriter.write(batch, using: storage)
                try first.pauseAfterMapping()
            }
        }
        try await admission.waitUntilStarted()
        try await first.waitUntilMapped()
        let failing = Task {
            try await importer.write([secondUpdate]) { batch, storage in
                try MarketplaceGraphWriter.write(batch, using: storage)
                try second.pauseAfterMapping()
                throw Failure.abort
            }
        }
        try await admission.waitUntilStarted()
        try MarketplaceGraphAssertions.matches(initial, in: observer)
        first.release()
        try await saving.value
        try await second.waitUntilMapped()
        try MarketplaceGraphAssertions.matches(committed, in: observer)
        second.release()
        await #expect(throws: Failure.abort) { try await failing.value }
        try MarketplaceGraphAssertions.matches(committed, in: writer)
        try closeStore(in: observer)
        try closeStore(in: writer)

        let reopened = try TestStack(storeURL: storeURL)
        try await reopened.load()
        try MarketplaceGraphAssertions.matches(committed, in: reopened)
        #expect(try reopened.count(MarketOrderItem.self) == 3)
        #expect(try reopened.count(MarketPayment.self) == 2)
        try closeStore(in: reopened)
    }
}
