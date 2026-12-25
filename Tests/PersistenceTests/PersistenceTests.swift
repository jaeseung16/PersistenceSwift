import XCTest
import CoreData
import os
@testable import Persistence

final class PersistenceTests: XCTestCase {
    // In-memory, non-cloud container so the test does not need CloudKit
    // entitlements or touch a real store file.
    private func makePersistence() -> Persistence {
        Persistence(name: "persistence",
                    identifier: "iCloud.com.resonance.jlee.persistence",
                    model: NSManagedObjectModel(),
                    inMemory: true,
                    isCloud: false)
    }

    func testLocalContainerHasNoCloudContainer() async throws {
        let persistence = makePersistence()
        let cloudContainer = await persistence.cloudContainer
        XCTAssertNil(cloudContainer)
    }

    func testSaveWithoutChangesDoesNotThrow() async throws {
        let persistence = makePersistence()
        try await persistence.save()
        try await persistence.save(with: "test-context")
    }

    // Drives the history-request path, which runs HistoryRequestHandler's
    // jobs on its background context's queue via the custom executor.
    func testFetchUpdatesOnEmptyStoreReturnsNothing() async throws {
        let persistence = makePersistence()
        // Discard any token left on disk by a previous run so the fetch
        // starts from the beginning of (empty) history.
        await persistence.invalidateHistoryToken()
        let objectIDs = try await persistence.fetchUpdates()
        XCTAssertTrue(objectIDs.isEmpty)
    }

    private static func makeModel() -> NSManagedObjectModel {
        let text = NSAttributeDescription()
        text.name = "text"
        text.attributeType = .stringAttributeType
        text.isOptional = true
        let note = NSEntityDescription()
        note.name = "Note"
        note.properties = [text]
        let model = NSManagedObjectModel()
        model.entities = [note]
        return model
    }

    private func insertNote(into persistence: Persistence, author: String) async throws {
        let context = persistence.container.viewContext
        await context.perform {
            context.transactionAuthor = author
            let note = NSManagedObject(entity: context.persistentStoreCoordinator!.managedObjectModel.entitiesByName["Note"]!, insertInto: context)
            note.setValue(author, forKey: "text")
        }
        try await persistence.save()
    }

    func testFetchUpdatesSkipsExcludedAuthors() async throws {
        let model = Self.makeModel()
        let persistence = Persistence(name: "persistence-authors",
                                      identifier: "iCloud.com.resonance.jlee.persistence",
                                      model: model,
                                      inMemory: true,
                                      isCloud: false)
        await persistence.invalidateHistoryToken()

        try await insertNote(into: persistence, author: "App")
        let ownChanges = try await persistence.fetchUpdates(excludingAuthors: ["App"])
        XCTAssertTrue(ownChanges.isEmpty)

        try await insertNote(into: persistence, author: "Other")
        let otherChanges = try await persistence.fetchUpdates(excludingAuthors: ["App"])
        XCTAssertEqual(otherChanges.count, 1)

        // The excluded transaction was consumed, not left for the next fetch
        let noChanges = try await persistence.fetchUpdates()
        XCTAssertTrue(noChanges.isEmpty)
    }

    // A name of its own per test keeps the history token files apart.
    private func makeNotePersistence(_ name: String) async -> Persistence {
        let persistence = Persistence(name: name,
                                      identifier: "iCloud.com.resonance.jlee.persistence",
                                      model: Self.makeModel(),
                                      inMemory: true,
                                      isCloud: false)
        await persistence.invalidateHistoryToken()
        return persistence
    }

    private func historyAuthors(in persistence: Persistence) async throws -> [String?] {
        let context = persistence.container.newBackgroundContext()
        return try await context.perform {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: nil as NSPersistentHistoryToken?)
            let result = try context.execute(request) as? NSPersistentHistoryResult
            return (result?.result as? [NSPersistentHistoryTransaction] ?? []).map(\.author)
        }
    }

    func testFetchUpdatesReportsEachTransactionOnce() async throws {
        let persistence = await makeNotePersistence("persistence-order")
        for author in ["1", "2", "3"] {
            try await insertNote(into: persistence, author: author)
        }

        let firstPass = try await persistence.fetchUpdates()
        XCTAssertEqual(firstPass.count, 3)
        let secondPass = try await persistence.fetchUpdates()
        XCTAssertTrue(secondPass.isEmpty)
    }

    // CloudKit mirroring and the Spotlight delegate read the same history, so
    // consuming it here must not remove it from under them.
    func testRecentHistorySurvivesPurge() async throws {
        let name = "persistence-recent-history"
        let persistence = await makeNotePersistence(name)
        for author in ["1", "2", "3"] {
            try await insertNote(into: persistence, author: author)
        }
        while try await !persistence.fetchUpdates().isEmpty { }

        // A new handler stands in for the next launch, when the purge runs
        let relaunched = HistoryRequestHandler(container: persistence.container, historyToken: HistoryToken(appPathComponent: name))
        _ = try await relaunched.fetchUpdates()

        let authors = try await historyAuthors(in: persistence)
        XCTAssertEqual(authors, ["1", "2", "3"])
    }

    // Every caller saves before it fetches, so once all calls have returned
    // each save must have been reported to somebody.
    func testConcurrentFetchUpdatesMissNothing() async throws {
        for round in 0..<20 {
            let persistence = await makeNotePersistence("persistence-concurrent")
            let container = persistence.container
            let reported = try await withThrowingTaskGroup(of: [NSManagedObjectID].self) { group in
                for _ in 0..<20 {
                    group.addTask {
                        let context = container.newBackgroundContext()
                        try await context.perform {
                            let entity = container.managedObjectModel.entitiesByName["Note"]!
                            _ = NSManagedObject(entity: entity, insertInto: context)
                            try context.save()
                        }
                        return try await persistence.fetchUpdates()
                    }
                }
                return try await group.reduce(into: Set<NSManagedObjectID>()) { $0.formUnion($1) }
            }
            XCTAssertEqual(reported.count, 20, "round \(round)")
            await persistence.invalidateHistoryToken()
        }
    }

    // With nothing inside the retention window the purge must still leave the
    // token usable for the next fetch.
    func testOldHistoryIsPurgedAndTokenStaysValid() async throws {
        let name = "persistence-old-history"
        let persistence = await makeNotePersistence(name)
        for author in ["1", "2", "3"] {
            try await insertNote(into: persistence, author: author)
        }

        let handler = HistoryRequestHandler(container: persistence.container,
                                            historyToken: HistoryToken(appPathComponent: name),
                                            historyRetention: -60)
        let updates = try await handler.fetchUpdates()
        XCTAssertEqual(updates.count, 3)
        let remaining = try await historyAuthors(in: persistence)
        XCTAssertEqual(remaining, ["3"])

        try await insertNote(into: persistence, author: "4")
        let nextUpdates = try await handler.fetchUpdates()
        XCTAssertEqual(nextUpdates.count, 1)
    }

    // Runs `action` on the main queue during the first merge into the view context, which is
    // after a fetch pass has read the history and before the fetch ends.
    private func onFirstMerge(in persistence: Persistence, _ action: @escaping @Sendable () -> Void) {
        let hasRun = OSAllocatedUnfairLock(initialState: false)
        nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didMergeChangesObjectIDsNotification,
            object: persistence.container.viewContext,
            queue: nil
        ) { _ in
            let isFirst = hasRun.withLock { hasRun in
                defer { hasRun = true }
                return !hasRun
            }
            if isFirst { action() }
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }
    }

    private static func insertNoteInBackground(into container: NSPersistentContainer, author: String) {
        let context = container.newBackgroundContext()
        context.performAndWait {
            context.transactionAuthor = author
            _ = NSManagedObject(entity: container.managedObjectModel.entitiesByName["Note"]!, insertInto: context)
            do {
                try context.save()
            } catch {
                XCTFail("Could not save: \(error)")
            }
        }
    }

    // All consumed history is old, and a recent transaction lands before the
    // purge. The purge must not take the token's own transaction with it.
    func testSaveDuringFetchDoesNotExpireToken() async throws {
        let name = "persistence-purge-race"
        let persistence = await makeNotePersistence(name)
        for author in ["1", "2"] {
            try await insertNote(into: persistence, author: author)
        }
        try await Task.sleep(for: .seconds(1))

        let container = persistence.container
        onFirstMerge(in: persistence) {
            Self.insertNoteInBackground(into: container, author: "3")
        }
        let handler = HistoryRequestHandler(container: container,
                                            historyToken: HistoryToken(appPathComponent: name),
                                            historyRetention: 0.5)
        let updates = try await handler.fetchUpdates()
        XCTAssertEqual(updates.count, 2)
        // "1" is gone, so the purge did run
        let remaining = try await historyAuthors(in: persistence)
        XCTAssertEqual(remaining, ["2", "3"])

        let nextUpdates = try await handler.fetchUpdates()
        XCTAssertEqual(nextUpdates.count, 1)
    }

    func testExpiredTokenIsReset() async throws {
        let persistence = await makeNotePersistence("persistence-expired-token")
        try await insertNote(into: persistence, author: "1")
        _ = try await persistence.fetchUpdates()
        for author in ["2", "3"] {
            try await insertNote(into: persistence, author: author)
        }

        // Something else purges the token's transaction
        let context = persistence.container.newBackgroundContext()
        try await context.perform {
            let request = NSPersistentHistoryChangeRequest.fetchHistory(after: nil as NSPersistentHistoryToken?)
            let result = try context.execute(request) as? NSPersistentHistoryResult
            let newest = try XCTUnwrap((result?.result as? [NSPersistentHistoryTransaction])?.last)
            _ = try context.execute(NSPersistentHistoryChangeRequest.deleteHistory(before: newest))
        }

        let updates = try await persistence.fetchUpdates()
        XCTAssertEqual(updates.count, 1)
        let nextUpdates = try await persistence.fetchUpdates()
        XCTAssertTrue(nextUpdates.isEmpty)
    }

    // The second caller arrives during a fetch that excludes the author it wants to hear about.
    func testOverlappingFetchKeepsItsOwnExclusions() async throws {
        let name = "persistence-overlapping-exclusions"
        let persistence = await makeNotePersistence(name)
        try await insertNote(into: persistence, author: "Other")

        let container = persistence.container
        let handler = HistoryRequestHandler(container: container, historyToken: HistoryToken(appPathComponent: name))
        let secondFetch = OSAllocatedUnfairLock<Task<[NSManagedObjectID], Error>?>(initialState: nil)
        onFirstMerge(in: persistence) {
            Self.insertNoteInBackground(into: container, author: "App")
            secondFetch.withLock { $0 = Task.detached { try await handler.fetchUpdates() } }
            // The first fetch waits for this merge, so the second one overlaps it
            Thread.sleep(forTimeInterval: 0.2)
        }

        let first = try await handler.fetchUpdates(excludingAuthors: ["App"])
        XCTAssertEqual(first.count, 1)
        let second = try await XCTUnwrap(secondFetch.withLock { $0 }).value
        XCTAssertEqual(second.count, 1)
        XCTAssertNotEqual(first, second)
    }

    func testLoadErrorIsNilForLoadedStore() {
        XCTAssertNil(makePersistence().loadError)
    }

    private func makeUnreadablePersistence() throws -> Persistence {
        let name = "persistence-unreadable-\(UUID().uuidString)"
        let directory = NSPersistentContainer.defaultDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("\(name).sqlite")
        try Data(repeating: 0x41, count: 4096).write(to: storeURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: storeURL)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }

        return Persistence(name: name, identifier: "", model: Self.makeModel(), isCloud: false)
    }

    func testLoadErrorIsSetForUnreadableStore() throws {
        XCTAssertNotNil(try makeUnreadablePersistence().loadError)
    }

    private func assertIsLoadError(_ error: Error, of persistence: Persistence, line: UInt = #line) {
        XCTAssertEqual(error as NSError, persistence.loadError as NSError?, line: line)
    }

    // Without the check in save(), these crash the test process.
    func testSaveThrowsLoadErrorWithoutStore() async throws {
        let persistence = try makeUnreadablePersistence()
        do {
            try await insertNote(into: persistence, author: "1")
            XCTFail("save() should throw")
        } catch {
            assertIsLoadError(error, of: persistence)
        }
        do {
            try await persistence.save(with: "test")
            XCTFail("save(with:) should throw")
        } catch {
            assertIsLoadError(error, of: persistence)
        }
    }

    func testSaveCompletionHandlerReportsLoadErrorWithoutStore() async throws {
        let persistence = try makeUnreadablePersistence()
        let context = persistence.container.viewContext
        await context.perform {
            _ = NSManagedObject(entity: context.persistentStoreCoordinator!.managedObjectModel.entitiesByName["Note"]!, insertInto: context)
        }
        let finished = expectation(description: "save finished")
        let saveError = OSAllocatedUnfairLock<Error?>(initialState: nil)
        await persistence.save { result in
            if case .failure(let error) = result {
                saveError.withLock { $0 = error }
            }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
        assertIsLoadError(try XCTUnwrap(saveError.withLock { $0 }), of: persistence)
    }
}
