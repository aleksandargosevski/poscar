import Foundation
import GRDB
import PoscarCore

/// Applies mail actions locally at once and sends them to the server a few seconds later,
/// so `z` can undo them without having to reverse anything on the server.
///
/// Actions wait in the database while there is no connection. Only when the server refuses one
/// are its messages put back.
@MainActor
final class ActionQueue {
    nonisolated static let sendDelay: TimeInterval = 5

    private unowned let model: AppModel
    private var lastWrite: Task<Void, Never>?
    private var sends: [String: Task<Void, Never>] = [:]

    init(model: AppModel) {
        self.model = model
    }

    /// Stores the action and its local changes. `subjects` holds the threads to act on.
    /// Returns the revision that includes them, or nil when there was nothing to change.
    func enqueue(
        _ action: MailAction, id: UUID, subjects: [ThreadID: String], mailbox: MailboxKind, viewed: MailboxKind,
        delay: TimeInterval = sendDelay
    ) -> Task<Int64?, Error> {
        let folders = model.folders
        let sendAt = Date().addingTimeInterval(delay)
        return write { db in
            var changed = false
            for (accountID, threads) in Dictionary(grouping: subjects.keys, by: \.accountId) {
                guard let accountFolders = folders[accountID] else { continue }
                let plans = try threads.map { thread in
                    let messages = try MailQueries.threadMessages(db, thread: thread, folders: accountFolders, mailbox: viewed)
                    return ActionPlanner.plan(action, messages: messages, folders: accountFolders, mailbox: mailbox)
                }
                let plan = ActionPlan(
                    original: plans.flatMap(\.original), updated: plans.flatMap(\.updated), operations: plans.flatMap(\.operations)
                )
                guard !plan.updated.isEmpty else { continue }
                let failureText = action.failureText(subjects: threads.compactMap { subjects[$0] })
                try PendingActions.add(plan, actionID: id, accountId: accountID, failureText: failureText, sendAt: sendAt, db: db)
                changed = true
            }
            return changed ? try PendingActions.revision(db) : nil
        } then: { [weak self] in
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self?.sendDue()
            }
        }
    }

    /// Restores the previous local state. Returns nil when the action already reached the server.
    func undo(_ id: UUID) -> Task<Int64?, Error> {
        write { db in
            try PendingActions.undo(id, db: db) ? PendingActions.revision(db) : nil
        }
    }

    func sendDue() {
        for accountID in model.engines.keys { send(accountID) }
    }

    /// Sends everything, including actions that could still be undone.
    func sendAll() async {
        await lastWrite?.value
        for task in model.engines.keys.map({ send($0, now: .distantFuture) }) { await task.value }
    }

    /// Sends the account's due actions one by one, after any that are already being sent.
    @discardableResult
    func send(_ accountID: String, now: Date? = nil) -> Task<Void, Never> {
        let previous = sends[accountID]
        let task = Task {
            await previous?.value
            do {
                while try await sendNext(accountID, now: now ?? Date()) {}
            } catch {
                model.showError("Could not update the action queue: \(error.localizedDescription)")
            }
        }
        sends[accountID] = task
        return task
    }

    /// Returns false when nothing is due or the server cannot be reached.
    private func sendNext(_ accountID: String, now: Date) async throws -> Bool {
        guard let writer = model.database?.writer, let engine = model.engine(for: accountID),
              let action = try await writer.write({ db in try PendingActions.claimNext(accountId: accountID, now: now, db: db) })
        else { return false }
        do {
            try await engine.perform(action.operations, uidValidities: action.uidValidities)
        } catch let error as PoscarError where error.isRefusal {
            try await writer.write { db in try PendingActions.revert(action, db: db) }
            model.showError("\(action.failureText): \(error.localizedDescription)")
            // Part of the action may have gone through before the refusal.
            Task { await engine.sync() }
            return true
        } catch {
            AppLog.write("Action kept for later, \(accountID): \(error.localizedDescription)")
            model.accountErrors[accountID] = error.localizedDescription
            try await writer.write { db in try PendingActions.release(action, db: db) }
            return false
        }
        try await writer.write { db in try PendingActions.finish(action, db: db) }
        return true
    }

    /// Runs writes in the order they were requested, so a quick `z` never overtakes the action it undoes.
    private func write(
        _ updates: @escaping @Sendable (Database) throws -> Int64?, then completion: (@MainActor () -> Void)? = nil
    ) -> Task<Int64?, Error> {
        let previous = lastWrite
        let writer = model.database?.writer
        let task = Task { () -> Int64? in
            await previous?.value
            let revision = try await writer?.write(updates)
            completion?()
            return revision ?? nil
        }
        lastWrite = Task { _ = try? await task.value }
        return task
    }
}
