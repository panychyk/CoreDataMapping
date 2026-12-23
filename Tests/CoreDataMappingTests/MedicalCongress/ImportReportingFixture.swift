import CoreData
import CoreDataMapping
import Testing

func insertResources(_ ids: [Int64], _ storage: CoreDataStorage) throws {
    _ = try storage.upsert(ids: ids, identifiedBy: ResourceAsset.identity)
}

enum ImportFailure: Error, CaseIterable {
    case mapping, validation, cancellation

    func trigger(in storage: CoreDataStorage, gate: ControlledImportGate) throws {
        switch self {
        case .mapping:
            throw self
        case .validation:
            let invalid = try storage.insert(ResourceAsset.self)
            invalid.setPrimitiveValue(nil, forKey: "id")
        case .cancellation:
            try gate.pauseAfterMapping()
        }
    }

    @MainActor
    func verify(_ task: Task<CoreDataImportStatistics, Error>, gate: ControlledImportGate) async throws {
        if self == .cancellation {
            try await gate.waitUntilMapped()
            task.cancel()
            gate.release()
        }
        do {
            _ = try await task.value
            Issue.record("The second batch should fail")
        } catch {
            switch self {
            case .mapping:
                #expect(error as? ImportFailure == .mapping)
            case .validation:
                #expect((error as NSError).domain == NSCocoaErrorDomain)
                #expect((error as NSError).code == NSValidationMissingMandatoryPropertyError)
            case .cancellation:
                #expect(error is CancellationError)
            }
        }
    }
}
