import Foundation
import GRDB

/// A mail action already applied locally and still to be sent to one account's server.
public struct PendingActionRecord: Codable, FetchableRecord, MutablePersistableRecord, Sendable {
    public static let databaseTableName = "pending_action"

    public var id: Int64?
    /// Shared by the records of one action that covers several accounts.
    public var actionId: String
    public var accountId: String
    /// Shown when the server refuses, e.g. "“Invoice” was not archived".
    public var failureText: String
    public var sendAt: Date
    public var isSending: Bool
    public var changes: [MessageChange]
    public var operations: [RemoteOperation]
    /// UIDVALIDITY of each folder when the action was made; its UIDs mean nothing under another one.
    public var uidValidities: [String: Int64]

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// What an action changed in one message, so that only that is put back.
public struct MessageChange: Codable, Hashable, Sendable {
    struct State: Codable, Hashable, Sendable {
        var seen: Bool
        var flagged: Bool
        var hidden: Bool
        var labels: String

        init(_ message: MessageRecord) {
            seen = message.seen
            flagged = message.flagged
            hidden = message.hidden
            labels = message.labels
        }
    }

    var messageRowId: Int64
    var before: State
    var after: State

    func apply(_ db: Database) throws {
        try update(db) { $0 = after }
    }

    /// Leaves alone whatever a later action or a sync has changed since.
    func revert(_ db: Database) throws {
        try update(db) { state in
            if state.seen == after.seen { state.seen = before.seen }
            if state.flagged == after.flagged { state.flagged = before.flagged }
            if state.hidden == after.hidden { state.hidden = before.hidden }
            let old = LabelSet.decode(before.labels)
            let new = LabelSet.decode(after.labels)
            var labels = LabelSet.decode(state.labels).filter { old.contains($0) || !new.contains($0) }
            labels += old.filter { !new.contains($0) && !labels.contains($0) }
            state.labels = LabelSet.encode(labels)
        }
    }

    private func update(_ db: Database, _ change: (inout State) -> Void) throws {
        // Sync may have removed the message in the meantime.
        guard let message = try MessageRecord.fetchOne(db, key: messageRowId) else { return }
        var state = State(message)
        change(&state)
        try db.execute(
            sql: "UPDATE message SET seen = ?, flagged = ?, hidden = ?, labels = ? WHERE id = ?",
            arguments: [state.seen, state.flagged, state.hidden, state.labels, messageRowId]
        )
    }
}

/// Actions waiting for the server. They are stored together with the local change they made,
/// so neither a crash nor a lost connection can separate the two.
public enum PendingActions {
    public static func add(
        _ plan: ActionPlan, actionID: UUID, accountId: String, failureText: String, sendAt: Date, db: Database
    ) throws {
        let updated = Dictionary(uniqueKeysWithValues: plan.updated.map { ($0.id, $0) })
        let changes = plan.original.compactMap { message -> MessageChange? in
            guard let id = message.id, let after = updated[id] else { return nil }
            return MessageChange(messageRowId: id, before: .init(message), after: .init(after))
        }
        for change in changes { try change.apply(db) }
        let folders = try MailQueries.folders(db, accountId: accountId)
        var record = PendingActionRecord(
            id: nil, actionId: actionID.uuidString, accountId: accountId, failureText: failureText, sendAt: sendAt,
            isSending: false, changes: changes, operations: plan.operations,
            uidValidities: Dictionary(uniqueKeysWithValues: folders.map { ($0.path, $0.uidValidity) })
        )
        try record.insert(db)
        try bumpRevision(db)
    }

    /// Reverts the parts of an action that are not on their way to the server. Returns false when there are none.
    public static func undo(_ actionID: UUID, db: Database) throws -> Bool {
        let records = try PendingActionRecord
            .filter(Column("actionId") == actionID.uuidString && Column("isSending") == false)
            .fetchAll(db)
        for record in records { try revert(record, db: db) }
        return !records.isEmpty
    }

    /// Takes the account's oldest action if it is due. Later ones wait for it, so the server sees them in order.
    public static func claimNext(accountId: String, now: Date, db: Database) throws -> PendingActionRecord? {
        guard var record = try PendingActionRecord.filter(Column("accountId") == accountId).order(Column("id")).fetchOne(db),
              record.sendAt <= now else { return nil }
        record.isSending = true
        try record.update(db)
        return record
    }

    /// Puts a claimed action back in line after the connection failed.
    public static func release(_ record: PendingActionRecord, db: Database) throws {
        var waiting = record
        waiting.isSending = false
        try waiting.update(db)
    }

    public static func finish(_ record: PendingActionRecord, db: Database) throws {
        try record.delete(db)
    }

    /// Restores the messages as they were and forgets the action.
    public static func revert(_ record: PendingActionRecord, db: Database) throws {
        for change in record.changes { try change.revert(db) }
        try record.delete(db)
        try bumpRevision(db)
    }

    /// Messages whose local state is ahead of the server; sync must not overwrite them.
    public static func messageRowIDs(accountId: String, db: Database) throws -> Set<Int64> {
        let records = try PendingActionRecord.filter(Column("accountId") == accountId).fetchAll(db)
        return Set(records.flatMap(\.changes).map(\.messageRowId))
    }

    /// Grows with every local change made here, which tells whether a query result already includes it.
    public static func revision(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT value FROM action_revision") ?? 0
    }

    private static func bumpRevision(_ db: Database) throws {
        try db.execute(sql: "UPDATE action_revision SET value = value + 1")
    }
}
