import CoreData
import CoreDataMapping
import Testing

/// Runs the same resource lifecycle on two fresh SQLite stores.
/// Reporting must preserve saved values and the number of fetch requests.
///
/// - `equivalentWrites`: insert, update and delete counts match the persisted rows.
@MainActor
@Suite("SQLite · import statistics")
struct SQLiteImportStatisticsTests {
    @Test("Reporting preserves resource changes without additional fetches")
    func equivalentWrites() async throws {
        let plain = try await exercise(reporting: false)
        let reporting = try await exercise(reporting: true)
        #expect(plain > 0)
        #expect(reporting == plain)
    }

    private func exercise(reporting: Bool) async throws -> Int {
        let (directory, storeURL) = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(Bundle.module.url(forResource: "TestModel", withExtension: "momd"))
        let model = try #require(NSManagedObjectModel(contentsOf: url))
        let coordinator = CountingFetchCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let importer = CoreDataImporter(context: context)
        let reader = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        reader.persistentStoreCoordinator = coordinator
        let ids = [Int64(1), 2, 3]
        let map: @Sendable ([Int], CoreDataStorage) throws -> Void = { batch, storage in
            let rows = try storage.upsert(ids: ids, identifiedBy: ResourceAsset.identity)
            if batch == [1] {
                for (id, row) in rows { row.title = "Resource \(id)" }
            } else {
                rows[1]?.title = "Updated"
                storage.context.delete(try #require(rows[2]))
            }
        }
        coordinator.resetFetchCount()
        if reporting {
            let report = try await importer.writeReporting([1, 2], batchSize: 1, map: map)
            #expect(report.inserted == 3)
            #expect(report.updated == 1)
            #expect(report.deleted == 1)
        } else {
            try await importer.write([1, 2], batchSize: 1, map: map)
        }
        let count = coordinator.fetchCount
        reader.reset()
        let rows = try reader.fetch(NSFetchRequest<ResourceAsset>(entityName: "ResourceAsset"))
            .sorted { $0.id < $1.id }
        #expect(rows.map(\.id) == [1, 3])
        #expect(rows.map(\.title) == ["Updated", "Resource 3"])
        return count
    }
}
