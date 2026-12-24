import Foundation
import GRDB
import Testing
@testable import PoscarCore

@Suite struct StoreTests {
    let allMail = "[Gmail]/All Mail"
    let trash = "[Gmail]/Trash"

    func gmailFolders() -> AccountFolders {
        func folder(_ path: String, _ role: FolderRole) -> FolderRecord {
            FolderRecord(accountId: "g", folder: IMAPFolder(path: path, delimiter: "/", attributes: []), role: role, synced: true)
        }
        return AccountFolders(accountId: "g", isGmail: true, folders: [folder(allMail, .all), folder(trash, .trash)])
    }

    func message(uid: Int64, thread: String, labels: [String], seen: Bool = true, minutesAgo: Double = 0) -> MessageRecord {
        MessageRecord(
            id: nil, accountId: "g", folder: allMail, uid: uid, gmailMessageId: nil, threadKey: thread,
            messageId: "m\(uid)@x", inReplyTo: nil, references: "", subject: "Subject \(thread)",
            fromName: "Sender \(uid)", fromEmail: "s\(uid)@x.com", toAddresses: "me@x.com", ccAddresses: "", replyTo: "",
            date: Date().addingTimeInterval(-minutesAgo * 60), size: 100, seen: seen, flagged: false, answered: false,
            draft: false, labels: LabelSet.encode(labels), hasAttachments: false, snippet: "", hasBody: false, hidden: false
        )
    }

    func seed(_ database: MailDatabase) throws {
        try database.writer.write { db in
            var messages = [
                message(uid: 1, thread: "t1", labels: ["\\Inbox"], minutesAgo: 30),
                message(uid: 2, thread: "t1", labels: ["\\Inbox"], seen: false, minutesAgo: 10),
                message(uid: 3, thread: "t2", labels: ["\\Sent"], minutesAgo: 5),
                message(uid: 4, thread: "t3", labels: ["\\Inbox", "Posao"], minutesAgo: 1),
            ]
            for index in messages.indices { try messages[index].insert(db) }
        }
    }

    @Test func groupsInboxIntoThreads() throws {
        let database = try MailDatabase()
        try seed(database)
        let threads = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: .unifiedInbox, accounts: [gmailFolders()], limit: 50)
        }
        #expect(threads.map(\.latest.threadKey) == ["t3", "t1"])
        #expect(threads[1].messageCount == 2)
        #expect(threads[1].unreadCount == 1)
        #expect(threads[1].latest.uid == 2)
        #expect(threads[1].participants.map(\.name) == ["Sender 1", "Sender 2"])

        let label = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: Mailbox(accountId: "g", kind: .label("Posao")), accounts: [gmailFolders()], limit: 50)
        }
        #expect(label.map(\.latest.threadKey) == ["t3"])
    }

    @Test func folderLayoutIgnoresSyncProgress() {
        let folder = gmailFolders().folders[0]
        var synced = folder
        synced.maxUid = 42
        synced.highestModSeq = 7
        #expect(synced != folder)
        #expect(synced.layout == folder.layout)
        synced.role = .archive
        #expect(synced.layout != folder.layout)
    }

    @Test func countsInboxThreadsPerAccount() throws {
        let database = try MailDatabase()
        try seed(database)
        let counts = try database.writer.read { db in
            try MailQueries.inboxCounts(db, accounts: [gmailFolders()])
        }
        // t1 and t3 are in the Inbox, and only t1 has an unread message; the Sent-only t2 is left out.
        #expect(counts == ["g": InboxCount(total: 2, unread: 1)])
    }

    @Test func inboxThreadsIncludeRepliesFromSent() throws {
        let database = try MailDatabase()
        try seed(database)
        try database.writer.write { db in
            var reply = message(uid: 5, thread: "t1", labels: ["\\Sent"], minutesAgo: 0)
            reply.fromName = "Me"
            reply.fromEmail = "me@x.com"
            try reply.insert(db)
            var draft = message(uid: 6, thread: "t1", labels: ["\\Draft"])
            draft.draft = true
            try draft.insert(db)
        }
        let threads = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: .unifiedInbox, accounts: [gmailFolders()], limit: 50)
        }
        // The reply moves the thread to the top, and the Sent-only thread t2 stays out of the Inbox.
        #expect(threads.map(\.latest.threadKey) == ["t1", "t3"])
        #expect(threads[0].messageCount == 3)
        #expect(threads[0].latest.uid == 5)
        #expect(threads[0].participants.map(\.email) == ["s1@x.com", "s2@x.com", "me@x.com"])
    }

    @Test func sentReplyShowsInItsThreadUntilTheServerCopyArrives() throws {
        let database = try MailDatabase()
        try seed(database)
        let account = Account(
            id: "g", kind: .gmail, name: "Me", email: "me@x.com", username: "me@x.com",
            imap: ServerEndpoint(host: "imap", port: 993, security: .tls), smtp: ServerEndpoint(host: "smtp", port: 465, security: .tls)
        )
        let reply = OutgoingMessage(
            from: EmailAddress(name: "Me", email: "me@x.com"), to: [EmailAddress(email: "s2@x.com")],
            subject: "Re: Subject t1", body: "Hvala!", inReplyTo: "m2@x", references: ["m1@x", "m2@x"]
        )
        let original = try database.writer.read { db in
            try MessageRecord.filter(Column("uid") == 2).fetchOne(db)
        }
        try database.writer.write { db in
            var outbox = OutboxRecord(
                accountId: "g", sendAt: Date(), message: try JSONEncoder().encode(reply),
                raw: MessageBuilder.build(reply, messageID: "reply@x"), messageId: "reply@x", replyToMessageRowId: original?.id
            )
            try outbox.insert(db)
            try PendingMessages.add(outbox, gmail: true, db: db)
        }

        func thread() throws -> [MessageRecord] {
            try database.writer.read { db in
                try MailQueries.threadMessages(db, thread: ThreadID(accountId: "g", threadKey: "t1"), folders: gmailFolders(), mailbox: .inbox)
            }
        }
        let shown = try thread()
        #expect(shown.map(\.messageId) == ["reply@x", "m2@x", "m1@x"])
        #expect(try database.writer.read { db in try MailQueries.body(db, messageRowId: shown[0].id!) } != nil)
        let inbox = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: .unifiedInbox, accounts: [gmailFolders()], limit: 50)
        }
        #expect(inbox.first?.latest.messageId == "reply@x")

        let plan = ActionPlanner.plan(.star, messages: shown, folders: gmailFolders(), mailbox: .inbox)
        #expect(plan.operations == [.store(folder: allMail, uids: [2], operation: "+FLAGS.SILENT (\\Flagged)")])

        try database.writer.write { db in
            var synced = message(uid: 9, thread: "t1", labels: ["\\Sent"])
            synced.messageId = "reply@x"
            _ = try AccountSync.insert(synced, db: db, account: account)
        }
        #expect(try thread().map(\.uid) == [9, 2, 1])
    }

    /// Regression: the OR between accounts once escaped the per-thread filter and repeated one thread.
    @Test func unifiedMailboxKeepsThreadsOfSeveralAccountsApart() throws {
        let database = try MailDatabase()
        try seed(database)
        let imapFolders = AccountFolders(accountId: "i", isGmail: false, folders: [
            FolderRecord(accountId: "i", folder: IMAPFolder(path: "Sent", delimiter: "/", attributes: []), role: .sent, synced: true),
        ])
        try database.writer.write { db in
            for (uid, thread) in [(1, "a"), (2, "b"), (3, "b")] as [(Int64, String)] {
                var record = message(uid: uid, thread: thread, labels: [], minutesAgo: Double(uid))
                record.accountId = "i"
                record.folder = "Sent"
                try record.insert(db)
            }
        }
        let threads = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: Mailbox(kind: .sent), accounts: [gmailFolders(), imapFolders], limit: 50)
        }
        #expect(Set(threads.map(\.id)).count == threads.count)
        #expect(threads.map(\.latest.threadKey).sorted() == ["a", "b", "t2"])
        #expect(threads.first { $0.latest.threadKey == "b" }?.latest.uid == 2)
    }

    @Test func imapAllMailCoversEveryFolderButTrashAndSpam() throws {
        let database = try MailDatabase()
        func folder(_ path: String, _ role: FolderRole?) -> FolderRecord {
            FolderRecord(accountId: "i", folder: IMAPFolder(path: path, delimiter: "/", attributes: []), role: role, synced: true)
        }
        let folders = AccountFolders(accountId: "i", isGmail: false, folders: [
            folder("INBOX", .inbox), folder("Archive", .archive), folder("Trash", .trash), folder("Spam", .junk), folder("Projekti", nil),
        ])
        try database.writer.write { db in
            for (uid, path) in [(1, "INBOX"), (2, "Archive"), (3, "Trash"), (4, "Spam"), (5, "Projekti")] as [(Int64, String)] {
                var record = message(uid: uid, thread: "t\(uid)", labels: [])
                record.accountId = "i"
                record.folder = path
                try record.insert(db)
            }
        }
        let threads = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: Mailbox(kind: .archive), accounts: [folders], limit: 50)
        }
        #expect(Set(threads.map(\.latest.folder)) == ["INBOX", "Archive", "Projekti"])
    }

    @Test func archivePlanRemovesInboxLabel() throws {
        let database = try MailDatabase()
        try seed(database)
        let messages = try database.writer.read { db in
            try MailQueries.threadMessages(db, thread: ThreadID(accountId: "g", threadKey: "t1"), folders: gmailFolders(), mailbox: .inbox)
        }
        let plan = ActionPlanner.plan(.archive, messages: messages, folders: gmailFolders(), mailbox: .inbox)
        #expect(plan.operations == [.gmailLabels(folder: allMail, uids: [1, 2], add: false, labels: ["\\Inbox"])])
        #expect(plan.updated.allSatisfy { !$0.hasLabel("\\Inbox") })

        try database.writer.write { db in
            for var record in plan.updated { try record.update(db) }
        }
        let threads = try database.writer.read { db in
            try MailQueries.threads(db, mailbox: .unifiedInbox, accounts: [gmailFolders()], limit: 50)
        }
        #expect(threads.map(\.latest.threadKey) == ["t3"])
    }

    @Test func starAndUnreadTargetTheNewestMessage() throws {
        let database = try MailDatabase()
        try seed(database)
        let messages = try database.writer.read { db in
            try MailQueries.threadMessages(db, thread: ThreadID(accountId: "g", threadKey: "t1"), folders: gmailFolders(), mailbox: .inbox)
        }
        #expect(messages.map(\.uid) == [2, 1])
        let star = ActionPlanner.plan(.star, messages: messages, folders: gmailFolders(), mailbox: .inbox)
        #expect(star.operations == [.store(folder: allMail, uids: [2], operation: "+FLAGS.SILENT (\\Flagged)")])
        let unread = ActionPlanner.plan(.markUnread, messages: messages, folders: gmailFolders(), mailbox: .inbox)
        #expect(unread.operations == [.store(folder: allMail, uids: [1], operation: "-FLAGS.SILENT (\\Seen)")])
    }

    @Test func trashPlanMovesAndHides() throws {
        let database = try MailDatabase()
        try seed(database)
        let messages = try database.writer.read { db in
            try MailQueries.threadMessages(db, thread: ThreadID(accountId: "g", threadKey: "t3"), folders: gmailFolders(), mailbox: .inbox)
        }
        let plan = ActionPlanner.plan(.trash, messages: messages, folders: gmailFolders(), mailbox: .inbox)
        #expect(plan.operations == [.move(folder: allMail, uids: [4], destination: trash)])
        #expect(plan.updated.allSatisfy { $0.hidden })
    }

    @Test func restoresGmailMessagesFromTrash() throws {
        var trashed = message(uid: 7, thread: "t", labels: [])
        trashed.id = 1
        trashed.folder = trash
        var folders = gmailFolders()
        folders.folders.append(FolderRecord(accountId: "g", folder: IMAPFolder(path: "Posao", delimiter: "/", attributes: []), role: nil, synced: false))

        let inbox = ActionPlanner.plan(.moveToInbox, messages: [trashed], folders: folders, mailbox: .trash)
        #expect(inbox.operations == [.move(folder: trash, uids: [7], destination: "INBOX")])

        let label = ActionPlanner.plan(.moveTo("Posao"), messages: [trashed], folders: folders, mailbox: .trash)
        #expect(label.operations == [.move(folder: trash, uids: [7], destination: "Posao")])
        #expect(label.updated.allSatisfy { $0.hidden })
    }

    @Test func restoresImapMessagesFromTrash() throws {
        func folder(_ path: String, _ role: FolderRole?) -> FolderRecord {
            FolderRecord(accountId: "i", folder: IMAPFolder(path: path, delimiter: "/", attributes: []), role: role, synced: true)
        }
        let folders = AccountFolders(accountId: "i", isGmail: false, folders: [folder("INBOX", .inbox), folder("Trash", .trash)])
        var trashed = message(uid: 3, thread: "t", labels: [])
        trashed.id = 1
        trashed.accountId = "i"
        trashed.folder = "Trash"

        let plan = ActionPlanner.plan(.moveToInbox, messages: [trashed], folders: folders, mailbox: .trash)
        #expect(plan.operations == [.move(folder: "Trash", uids: [3], destination: "INBOX")])
    }

    /// Regression: a search hit that lives only in Trash opened as an empty thread and spun forever.
    @Test func searchOpensThreadsThatAreOnlyInTrash() throws {
        let database = try MailDatabase()
        try database.writer.write { db in
            var trashed = message(uid: 1, thread: "gone", labels: [])
            trashed.folder = trash
            try trashed.insert(db)
            var kept = message(uid: 2, thread: "mixed", labels: [], minutesAgo: 5)
            var keptCopy = message(uid: 3, thread: "mixed", labels: [], minutesAgo: 1)
            keptCopy.folder = trash
            try kept.insert(db)
            try keptCopy.insert(db)
        }
        func uids(_ thread: String, _ mailbox: MailboxKind) throws -> [Int64] {
            try database.writer.read { db in
                try MailQueries.threadMessages(db, thread: ThreadID(accountId: "g", threadKey: thread), folders: gmailFolders(), mailbox: mailbox)
            }.map(\.uid)
        }
        #expect(try uids("gone", .inbox) == [])
        #expect(try uids("gone", .everywhere) == [1])
        #expect(try uids("gone", .trash) == [1])
        #expect(try uids("mixed", .everywhere) == [2])
        #expect(try uids("mixed", .trash) == [3])
    }

    @Test func searchesSubjectsAndParticipants() throws {
        let database = try MailDatabase()
        try database.writer.write { db in
            try db.execute(sql: "INSERT INTO message_fts (rowid, subject, participants, body) VALUES (1, 'Ponuda za sajt', 'Marko', 'Dobar dan')")
        }
        let hits = try database.writer.read { db in try MailQueries.search(db, query: "ponud") }
        #expect(hits == [1])
        let accentless = try database.writer.read { db in try MailQueries.search(db, query: "marko dobar") }
        #expect(accentless == [1])
    }
}
