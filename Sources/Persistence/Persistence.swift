import CoreData
import os

@available(iOS 26.0, *)
@available(macOS 26.0, *)
public actor Persistence {
    private static let logger = Logger()
    
    nonisolated public let container: NSPersistentContainer
    /// The error from loading the persistent store, or `nil` if it loaded. When it is set, the
    /// container has no store: fetches come back empty and the `save` methods throw this error if
    /// there is anything to save. Saving a context directly raises an Objective-C exception, which
    /// Swift cannot catch.
    nonisolated public let loadError: Error?
    private let usingCloud: Bool
    private let historyRequestHandler: HistoryRequestHandler
    
    public var cloudContainer: NSPersistentCloudKitContainer? {
        return usingCloud ? container as? NSPersistentCloudKitContainer : nil
    }
    
    public init(name: String, identifier: String, model: NSManagedObjectModel? = nil, inMemory: Bool = false, isCloud: Bool = true) {
        self.usingCloud = isCloud
        // NSPersistentContainer(name:) only searches Bundle.main for the
        // model; an explicit model supports test bundles and frameworks.
        if let model {
            container = isCloud ? NSPersistentCloudKitContainer(name: name, managedObjectModel: model) : NSPersistentContainer(name: name, managedObjectModel: model)
        } else {
            container = isCloud ? NSPersistentCloudKitContainer(name: name) : NSPersistentContainer(name: name)
        }
        
        if inMemory {
            container.persistentStoreDescriptions.first!.url = URL(fileURLWithPath: "/dev/null")
        }
        
        let description = container.persistentStoreDescriptions.first
        description?.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        description?.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        if isCloud {
            description?.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: identifier)
        }
        
        // The store is not added asynchronously, so the handler has run by the
        // time loadPersistentStores returns.
        var loadError: Error?
        container.loadPersistentStores(completionHandler: { (storeDescription, error) in
            if let error = error as NSError? {
                loadError = error
                Persistence.logger.error("Could not load persistent store: \(storeDescription), \(error), \(error.userInfo)")
            }
        })
        
        self.loadError = loadError
        
        Persistence.logger.log("persistentStores = \(String(describing: self.container.persistentStoreCoordinator.persistentStores))")

        // viewContext is main-queue confined; even setting its name must go
        // through its queue.
        let viewContext = container.viewContext
        viewContext.performAndWait {
            viewContext.name = name
            // Remote-change notifications are posted but never subscribed to here, so a consumer
            // that does not wire them to fetchUpdates() would see no merges at all. Auto-merge
            // keeps the view context correct on its own; the history pass remains the mechanism
            // that reports which objects changed. Merging a transaction twice is idempotent —
            // mergeChanges refreshes objects rather than accumulating.
            viewContext.automaticallyMergesChangesFromParent = true
        }

        historyRequestHandler = HistoryRequestHandler(container: container, historyToken: HistoryToken(appPathComponent: name))
    }
    
    public func invalidateHistoryToken() async {
        await historyRequestHandler.invalidateHistoryToken()
    }
    
    /// Merges persistent history recorded since the last call into the view context and returns
    /// the IDs of the objects it touched. Transactions whose `author` is in `excludedAuthors` are
    /// merged and consumed but their objects are not returned, e.g. to ignore the app's own saves.
    ///
    /// Each transaction is consumed once, by whichever call reads it first, so callers should
    /// normally all pass the same `excludedAuthors`. Overlapping calls that do share one fetch;
    /// others run one after the other.
    public func fetchUpdates(excludingAuthors excludedAuthors: Set<String> = []) async throws -> [NSManagedObjectID] {
        return try await historyRequestHandler.fetchUpdates(excludingAuthors: excludedAuthors)
    }
    
    // MARK: - Save
    // Without a store, NSManagedObjectContext.save() raises an exception
    // instead of throwing. The consumer may have added a store since init.
    nonisolated private func checkStoreIsLoaded() throws {
        if let loadError, container.persistentStoreCoordinator.persistentStores.isEmpty {
            throw loadError
        }
    }

    public func save(with contextName: String) async throws {
        let context = container.viewContext
        // Rename, save, and restore inside one perform block so overlapping
        // saves cannot attribute a commit to the wrong context name.
        try await context.perform {
            let currentContextName = context.name
            context.name = contextName
            defer { context.name = currentContextName }

            guard context.hasChanges else {
                Persistence.logger.debug("There are no changes to save")
                return
            }
            try self.checkStoreIsLoaded()
            try context.save()
        }
    }

    @available(*, renamed: "save(with:)")
    public func save(with contextName: String, completionHandler: @escaping (Result<Void, Error>) -> Void) -> Void {
        Task {
            do {
                try await save(with: contextName)
                completionHandler(.success(()))
            } catch {
                await rollback(after: error)
                completionHandler(.failure(error))
            }
        }
    }

    @available(*, renamed: "save()")
    public func save(completionHandler: @escaping (Result<Void, Error>) -> Void) -> Void {
        Task {
            do {
                try await save()
                completionHandler(.success(()))
            } catch {
                await rollback(after: error)
                completionHandler(.failure(error))
            }
        }
    }

    private func rollback(after error: Error) async {
        let context = container.viewContext
        await context.perform {
            context.rollback()
        }
        Persistence.logger.error("While saving data, occured an unresolved error \(error.localizedDescription, privacy: .public): \(Thread.callStackSymbols, privacy: .public)")
    }

    public func save() async throws {
        // viewContext is main-queue confined; the actor executor is not the main queue,
        // so every touch of the context must go through perform.
        let context = container.viewContext
        try await context.perform {
            guard context.hasChanges else {
                Persistence.logger.debug("There are no changes to save")
                return
            }
            try self.checkStoreIsLoaded()
            try context.save()
        }
    }
    
    public func perform(_ block: @escaping @Sendable () -> Void) -> Void {
        container.viewContext.perform(block)
    }
    
    // MARK: - Helper
    nonisolated public func count(_ entityName: String) -> Int {
        let context = container.viewContext
        return context.performAndWait {
            let fetchRequest = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
            do {
                return try context.count(for: fetchRequest)
            } catch {
                Persistence.logger.error("Can't count \(entityName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return 0
            }
        }
    }
    
    // MARK: - NSCoreDataCoreSpotlightDelegate
    nonisolated public func createCoreSpotlightDelegate<T: NSCoreDataCoreSpotlightDelegate>() -> T? {
        if let persistentStoreDescription = container.persistentStoreDescriptions.first {
            return T(forStoreWith: persistentStoreDescription, coordinator: container.persistentStoreCoordinator)
        }
        Persistence.logger.log("Can't initialize NSCoreDataCoreSpotlightDelegate: container.persistentStoreDescriptions=\(self.container.persistentStoreDescriptions, privacy: .public)")
        return nil
    }
}
