/// Cumulative results of one reporting write. Object counts span the entire
/// graph and count the same object again if it changes in another save.
public nonisolated struct CoreDataImportStatistics: Sendable {
    /// Number of input values, including repeated identities.
    public let total: Int
    /// Input values in completed batches, including skipped values.
    public let processed: Int
    /// Object IDs reported as inserted by successful saves.
    public let inserted: Int
    /// Object IDs reported as updated by successful saves.
    public let updated: Int
    /// Object IDs reported as deleted, including reported cascades.
    public let deleted: Int
    /// Completed batches, including those that needed no save.
    public let completedBatches: Int
    /// Elapsed time on the importer queue through the most recent batch reset.
    public let duration: Duration

    /// Fraction of input values processed. Empty input is complete.
    public var fractionCompleted: Double {
        total == 0 ? 1 : Double(processed) / Double(total)
    }

    static let empty = CoreDataImportStatistics(
        total: 0, processed: 0, inserted: 0, updated: 0, deleted: 0,
        completedBatches: 0, duration: .zero)
}
