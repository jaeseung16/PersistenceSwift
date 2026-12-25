import XCTest
import CoreData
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

    func testLoadErrorIsNilForLoadedStore() {
        XCTAssertNil(makePersistence().loadError)
    }

    func testLoadErrorIsSetForUnreadableStore() throws {
        let name = "persistence-unreadable-\(UUID().uuidString)"
        let directory = NSPersistentContainer.defaultDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("\(name).sqlite")
        try Data(repeating: 0x41, count: 4096).write(to: storeURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: storeURL)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }

        let persistence = Persistence(name: name, identifier: "", model: Self.makeModel(), isCloud: false)
        XCTAssertNotNil(persistence.loadError)
    }
}
