import CoreData
import Foundation

func makeTemporaryStore() throws -> (directory: URL, storeURL: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("CoreDataMapping-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return (directory, directory.appendingPathComponent("Test.sqlite"))
}

@MainActor
func closeStore(in stack: TestStack) throws {
    stack.resetViewContext()
    let coordinator = stack.container.persistentStoreCoordinator
    for store in coordinator.persistentStores {
        try coordinator.remove(store)
    }
}
