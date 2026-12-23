# Changelog

## 1.1.0

- Use `CoreDataImporter.writeReporting(_:batchSize:map:)` to return a
  `CoreDataImportStatistics` value after a successful import. It counts
  processed inputs, completed batches and object changes reported by Core
  Data. Duration excludes time waiting on the importer queue.
- Use `writeReporting(_:batchSize:progress:map:)` for cumulative progress.
  The handler runs synchronously after each completed batch, including
  batches without changes. Empty input is complete and emits no callbacks.
- A failed or cancelled batch emits no progress. The original error reaches
  the caller and earlier saves remain committed.

Existing `write`, `read` and `transaction` calls remain compatible. No schema
migration or platform update is required. See the [examples](CORE_GUIDE.md#write-statistics)
for reporting and callback timing.
