import CoreData

final class CountingFetchCoordinator: NSPersistentStoreCoordinator, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var fetchCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func resetFetchCount() {
        lock.lock()
        count = 0
        lock.unlock()
    }

    override func execute(
        _ request: NSPersistentStoreRequest,
        with context: NSManagedObjectContext
    ) throws -> Any {
        if request.requestType == .fetchRequestType {
            lock.lock()
            count += 1
            lock.unlock()
        }
        return try super.execute(request, with: context)
    }
}
