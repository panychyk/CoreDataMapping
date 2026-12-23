import CoreDataMapping
import Darwin
import Foundation
import Testing

/// Imports independent shared resources into SQLite in batches of 500.
/// Each batch starts with a reset context. Updating every ID must preserve
/// the row count and change every title. Peak RSS covers the test process.
///
/// - `tenThousandResources`: all 10,000 rows survive creation and update.
/// - `hundredThousandResources`: all 100,000 rows survive creation and update.
/// - `reportingTenThousand`: reports all inserts and updates for 10,000 rows.
/// - `reportingHundredThousand`: reports all inserts and updates for 100,000 rows.
@MainActor
@Suite("SQLite · bulk resource imports", .serialized)
struct SQLiteLoadTests {
    @Test("Create and update 10,000 resources without duplicates")
    func tenThousandResources() async throws {
        try await exerciseImport(count: 10_000, reporting: false)
    }

    @Test("Create and update 100,000 resources without duplicates")
    func hundredThousandResources() async throws {
        try await exerciseImport(count: 100_000, reporting: false)
    }

    @Test("Report inserts and updates for 10,000 resources")
    func reportingTenThousand() async throws {
        try await exerciseImport(count: 10_000, reporting: true)
    }

    @Test("Report inserts and updates for 100,000 resources")
    func reportingHundredThousand() async throws {
        try await exerciseImport(count: 100_000, reporting: true)
    }

    private func exerciseImport(count: Int, reporting: Bool) async throws {
        let (directory, storeURL) = try makeTemporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stack = try TestStack(storeURL: storeURL)
        try await stack.load()
        let ids = (1...count).map(Int64.init)
        let baseline = try peakResidentBytes()
        for version in 1...2 {
            let map: @Sendable ([Int64], CoreDataStorage) throws -> Void = { batch, storage in
                #expect(storage.context.registeredObjects.isEmpty)
                _ = try storage.upsert(batch, id: \.self, identifiedBy: ResourceAsset.identity) {
                    resource, id in
                    resource.title = "Resource \(id) v\(version)"
                }
            }
            let report: CoreDataImportStatistics?
            let start = ContinuousClock.now
            if reporting {
                report = try await stack.importer.writeReporting(ids, batchSize: 500, map: map)
            } else {
                try await stack.importer.write(ids, batchSize: 500, map: map)
                report = nil
            }
            let elapsed = start.duration(to: .now)
            let peak = try peakResidentBytes()
            if let report {
                #expect(report.processed == count)
                #expect(report.completedBatches == count / 500)
                #expect(report.inserted == (version == 1 ? count : 0))
                #expect(report.updated == (version == 2 ? count : 0))
                #expect(report.deleted == 0)
            }
            print("SQLite reporting=\(reporting) rows=\(count) pass=\(version) write=\(elapsed) " +
                  "baselinePeakBytes=\(baseline) peakBytes=\(peak)")
            stack.resetViewContext()
            #expect(try stack.count(ResourceAsset.self) == count)
            let mismatches: [Int64] = try await stack.importer.read(ids, batchSize: 500) {
                batch, storage in
                #expect(storage.context.registeredObjects.isEmpty)
                let rows = try storage.existing(ids: batch, identifiedBy: ResourceAsset.identity)
                return batch.filter { rows[$0]?.title != "Resource \($0) v\(version)" }
            }
            #expect(mismatches.isEmpty)
        }
        try closeStore(in: stack)
    }

    private func peakResidentBytes() throws -> Int {
        var usage = rusage()
        try #require(getrusage(RUSAGE_SELF, &usage) == 0)
        return usage.ru_maxrss
    }
}
