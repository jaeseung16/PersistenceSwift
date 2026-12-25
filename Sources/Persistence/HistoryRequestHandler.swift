//
//  File.swift
//  Persistence
//
//  Created by Jae Seung Lee on 10/26/24.
//

import Foundation
@preconcurrency import CoreData
import os

actor HistoryRequestHandler {
    private let logger = Logger()

    private let container: NSPersistentContainer
    private let historyToken: HistoryToken
    private let backgroundContext: NSManagedObjectContext
    private let executor: ManagedObjectContextExecutor
    private let historyRetention: TimeInterval
    private var activeFetch: Task<[NSManagedObjectID], Error>?
    private var activeExcludedAuthors: Set<String> = []
    private var needsAnotherPass = false

    // The actor's jobs run on backgroundContext's queue, so history requests
    // can use the context directly instead of blocking in performAndWait.
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executor.asUnownedSerialExecutor()
    }

    static let defaultHistoryRetention: TimeInterval = 7 * 24 * 60 * 60

    init(container: NSPersistentContainer, historyToken: HistoryToken, historyRetention: TimeInterval = HistoryRequestHandler.defaultHistoryRetention) {
        self.container = container
        self.historyToken = historyToken
        self.historyRetention = historyRetention
        let backgroundContext = container.newBackgroundContext()
        self.backgroundContext = backgroundContext
        self.executor = ManagedObjectContextExecutor(context: backgroundContext)
    }

    // MARK: - Purge History
    private var needsPurge = true

    // Old history only wastes disk space, so purging can wait until the first
    // fetch pass has succeeded. By then everything in it has been consumed
    // here, however long ago the previous launch was.
    private func purgeHistoryIfNeeded() {
        guard needsPurge else {
            return
        }
        needsPurge = false
        purgeHistory()
    }

    private func purgeHistory() {
        guard let token = historyToken.getToken() else {
            return
        }
        
        do {
            // CloudKit mirroring and the Spotlight delegate read the same
            // history at their own pace, so recent transactions are kept even
            // though they have been consumed here.
            let recentHistoryRequest = NSPersistentHistoryChangeRequest.fetchHistory(after: Date(timeIntervalSinceNow: -historyRetention))
            recentHistoryRequest.resultType = .transactionsOnly
            let recentHistory = try backgroundContext.execute(recentHistoryRequest) as? NSPersistentHistoryResult
            
            // The token's own transaction has to stay for the token to remain
            // valid. If it is not a recent one, stop at the token: a recent
            // transaction may have been saved after the last fetch pass.
            let recentTransactions = recentHistory?.result as? [NSPersistentHistoryTransaction] ?? []
            let purgeHistoryRequest: NSPersistentHistoryChangeRequest
            if let oldestToKeep = recentTransactions.first, recentTransactions.contains(where: { $0.token == token }) {
                purgeHistoryRequest = .deleteHistory(before: oldestToKeep)
            } else {
                purgeHistoryRequest = .deleteHistory(before: token)
            }
            _ = try backgroundContext.execute(purgeHistoryRequest)
        } catch {
            logger.error("Could not purge history: \(error.localizedDescription, privacy: .public)")
        }
    }
    
    public func invalidateHistoryToken() async {
        historyToken.setToken(nil)
    }
    
    // MARK: - Persistence History Request
    public func fetchUpdates(excludingAuthors excludedAuthors: Set<String> = []) async throws -> [NSManagedObjectID] {
        // The actor is reentrant at the awaits inside processUpdates(): a
        // second call arriving mid-pass would re-read the same history token
        // and merge the same transactions twice. Concurrent callers therefore
        // join the in-flight fetch instead of starting their own. The pass may
        // have read the history before the caller's change was saved, so it is
        // followed by another one.
        // A caller with other exclusions waits for its own fetch instead: a
        // shared pass would consume its changes under the wrong exclusions.
        // Check again after waiting, as another caller may have been faster.
        while let activeFetch {
            if activeExcludedAuthors == excludedAuthors {
                needsAnotherPass = true
                return try await activeFetch.value
            }
            _ = await activeFetch.result
        }
        let fetch = Task {
            defer {
                activeFetch = nil
                needsAnotherPass = false
            }
            var results = try await processUpdates(excludingAuthors: excludedAuthors)
            while needsAnotherPass {
                needsAnotherPass = false
                do {
                    results += try await processUpdates(excludingAuthors: excludedAuthors)
                } catch {
                    // The token is already past the earlier results, so
                    // throwing here would lose them for good.
                    logger.error("Could not fetch further history: \(error.localizedDescription, privacy: .public)")
                    break
                }
            }
            purgeHistoryIfNeeded()
            return results
        }
        activeFetch = fetch
        activeExcludedAuthors = excludedAuthors
        return try await fetch.value
    }

    private func processUpdates(excludingAuthors excludedAuthors: Set<String>) async throws -> [NSManagedObjectID] {
        let transactions = try fetchHistoryTransactions()
        
        var results: [NSManagedObjectID] = []
        for transaction in transactions {
            // Safe to send into the perform block: created locally and only read again after the await completes.
            nonisolated(unsafe) let notification = transaction.objectIDNotification()
            
            // viewContext is main-queue confined; merging from the actor executor races against main-thread use of the context.
            let context = container.viewContext
            await context.perform {
                context.mergeChanges(fromContextDidSave: notification)
            }

            // Still merged and consumed, but not reported: typically the consumer's own saves,
            // which it does not need to be told about
            if let author = transaction.author, excludedAuthors.contains(author) {
                historyToken.setToken(transaction.token)
                continue
            }

            if let userInfo = notification.userInfo {
                userInfo.forEach { key, value in
                    if let objectIDs = value as? Set<NSManagedObjectID> {
                        results.append(contentsOf: objectIDs)
                    }
                }
            }
            historyToken.setToken(transaction.token)
        }
        return results
    }
    
    private func fetchHistoryTransactions() throws -> [NSPersistentHistoryTransaction] {
        do {
            return try fetchHistoryTransactions(after: historyToken.getToken())
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSPersistentHistoryTokenExpiredError {
            // The token never becomes valid again, so keeping it would fail
            // every later fetch. Reporting known objects again is harmless.
            logger.error("History token expired, reading all remaining history")
            historyToken.setToken(nil)
            return try fetchHistoryTransactions(after: nil)
        }
    }
    
    private func fetchHistoryTransactions(after token: NSPersistentHistoryToken?) throws -> [NSPersistentHistoryTransaction] {
        let fetchHistoryRequest = NSPersistentHistoryChangeRequest.fetchHistory(after: token)

        guard let historyResult = try backgroundContext.execute(fetchHistoryRequest) as? NSPersistentHistoryResult else {
            throw PersistenceError.fetchHistoryFailed
        }

        guard let historyTransactions = historyResult.result as? [NSPersistentHistoryTransaction] else {
            throw PersistenceError.historyTransactionsNotFound
        }
        
        // Oldest first, as Core Data returns them: the token is advanced per
        // transaction and must end on the newest one.
        return historyTransactions
    }
    
}
