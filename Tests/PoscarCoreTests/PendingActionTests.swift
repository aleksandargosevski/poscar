import Foundation
import GRDB
import Testing
@testable import PoscarCore

@Suite struct PendingActionTests {
    let store = StoreTests()
    let inbox = Mailbox.unifiedInbox

    func seeded(_ database: MailDatabase? = nil) throws -> MailDatabase {
        let database = try database ?? MailDatabase()
        try store.seed(database)
        return database
    }

    func threads(_ database: MailDatabase) throws -> [ThreadSummary] {
        try database.writer.read { db in
            try MailQueries.threads(db, mailbox: inbox, accounts: [store.gmailFolders()], limit: 50)
        }
    }

    @discardableResult
    func add(_ action: MailAction, to thread: String, sendAt: Date = Date(), in database: MailDatabase) throws -> UUID {
        let id = UUID()
        try database.writer.write { db in
            let messages = try MailQueries.threadMessages(
                db, thread: ThreadID(accountId: "g", threadKey: thread), folders: store.gmailFolders(), mailbox: .inbox
            )
            let plan = ActionPlanner.plan(action, messages: messages, folders: store.gmailFolders(), mailbox: .inbox)
            try PendingActions.add(plan, actionID: id, accountId: "g", failureText: "", sendAt: sendAt, db: db)
        }
        return id
    }

    func claim(_ database: MailDatabase) throws -> PendingActionRecord? {
        try database.writer.write { db in try PendingActions.claimNext(accountId: "g", now: Date(), db: db) }
    }

    @Test func undoRestoresTheThread() throws {
        let database = try seeded()
        let before = try threads(database)
        let id = try add(.trash, to: "t1", in: database)
        #expect(try threads(database).map(\.latest.threadKey) == ["t3"])
        #expect(try database.writer.write { db in try PendingActions.undo(id, db: db) })
        #expect(try threads(database) == before)
        #expect(try claim(database) == nil)
    }

    @Test func undoIsTooLateOnceSending() throws {
        let database = try seeded()
        let id = try add(.trash, to: "t1", in: database)
        let claimed = try #require(try claim(database))
        #expect(try !database.writer.write { db in try PendingActions.undo(id, db: db) })

        // Without a connection it goes back in line, and can be undone again.
        try database.writer.write { db in try PendingActions.release(claimed, db: db) }
        #expect(try database.writer.write { db in try PendingActions.undo(id, db: db) })
    }

    @Test func refusalKeepsLaterActionsOnTheSameMessage() throws {
        let database = try seeded()
        try add(.addLabel("Posao"), to: "t1", in: database)
        try add(.archive, to: "t1", in: database)
        try add(.star, to: "t1", in: database)
        let refused = try #require(try claim(database))
        try database.writer.write { db in
            try db.execute(sql: "UPDATE message SET snippet = 'Downloaded meanwhile'")
            try PendingActions.revert(refused, db: db)
        }
        let message = try #require(try database.writer.read { db in try MessageRecord.filter(Column("uid") == 2).fetchOne(db) })
        #expect(message.labelList.isEmpty)
        #expect(message.flagged)
        #expect(message.snippet == "Downloaded meanwhile")
    }

    @Test func laterActionsWaitForEarlierOnes() throws {
        let database = try seeded()
        try add(.markUnread, to: "t3", sendAt: Date().addingTimeInterval(5), in: database)
        try add(.markRead, to: "t3", in: database)
        #expect(try claim(database) == nil)
    }

    @Test func actionsSurviveARestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/mail.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try add(.trash, to: "t3", in: try seeded(MailDatabase(url: url)))

        let reopened = try MailDatabase(url: url)
        let action = try #require(try claim(reopened))
        #expect(action.operations == [.move(folder: store.allMail, uids: [4], destination: store.trash)])
        #expect(try reopened.writer.read { db in try PendingActions.messageRowIDs(accountId: "g", db: db) }.count == 1)
        try reopened.writer.write { db in try PendingActions.finish(action, db: db) }
        #expect(try reopened.writer.read { db in try PendingActions.messageRowIDs(accountId: "g", db: db) }.isEmpty)
    }

    /// The edit must show what the query will return, or the list would flicker.
    @Test(arguments: [MailAction.trash, .archive, .star, .markRead, .addLabel("Posao"), .moveTo("Posao")])
    func editMatchesTheQuery(_ action: MailAction) throws {
        let database = try seeded()
        let before = try threads(database)
        let thread = ThreadID(accountId: "g", threadKey: "t1")
        let shown = ThreadEdit(action, on: [thread], in: inbox).applied(to: before, in: inbox, gmailAccounts: ["g"])
        try add(action, to: "t1", in: database)
        let queried = try threads(database)
        #expect(shown.map(\.id) == queried.map(\.id))
        #expect(shown.map(\.isUnread) == queried.map(\.isUnread))
        #expect(shown.map(\.isFlagged) == queried.map(\.isFlagged))

        let undone = ThreadEdit(restoring: before.filter { $0.id == thread }, in: inbox)
        #expect(undone.applied(to: queried, in: inbox, gmailAccounts: ["g"]) == before)
    }

    @Test func editsHideThreadsOnlyWhereTheyLeave() {
        #expect(!MailAction.moveTo("Posao").hidesThread(in: .starred, isGmail: true))
        #expect(!MailAction.moveToInbox.hidesThread(in: .label("Posao"), isGmail: true))
        #expect(MailAction.moveToInbox.hidesThread(in: .label("Posao"), isGmail: false))
        #expect(!MailAction.trash.hidesThread(in: .archive, isGmail: false))
        #expect(MailAction.trash.hidesThread(in: .everywhere, isGmail: true))
    }
}
