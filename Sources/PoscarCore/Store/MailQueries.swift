import Foundation
import GRDB

public struct ThreadSummary: Identifiable, Hashable, Sendable, FetchableRecord {
    public var latest: MessageRecord
    public var messageCount: Int
    public var unreadCount: Int
    public var isFlagged: Bool
    public var hasAttachments: Bool
    /// Senders in the order they first wrote, one per address.
    public var participants: [EmailAddress]

    public var id: ThreadID { ThreadID(accountId: latest.accountId, threadKey: latest.threadKey) }
    public var isUnread: Bool { unreadCount > 0 }

    public init(row: Row) throws {
        latest = try MessageRecord(row: row)
        messageCount = row["messageCount"]
        unreadCount = row["unreadCount"]
        isFlagged = row["anyFlagged"]
        hasAttachments = row["anyAttachment"]
        let senders: String = row["participantList"] ?? ""
        participants = senders.split(separator: "\u{1E}").map { sender in
            let parts = sender.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            return EmailAddress(name: parts.count > 1 ? String(parts[1]) : "", email: String(parts[0]))
        }
    }
}

public struct ThreadID: Hashable, Codable, Sendable {
    public var accountId: String
    public var threadKey: String

    public init(accountId: String, threadKey: String) {
        self.accountId = accountId
        self.threadKey = threadKey
    }
}

public struct InboxCount: Hashable, Sendable {
    public var total: Int
    public var unread: Int

    public init(total: Int = 0, unread: Int = 0) {
        self.total = total
        self.unread = unread
    }

    public static func + (lhs: InboxCount, rhs: InboxCount) -> InboxCount {
        InboxCount(total: lhs.total + rhs.total, unread: lhs.unread + rhs.unread)
    }
}

public enum MailQueries {
    /// Threads of a mailbox, newest first. `restrictTo` limits the result to search hits.
    /// A thread is listed when one of its messages is in the mailbox, but its count, latest message
    /// and senders cover the whole conversation, so replies from Sent show in the Inbox like in Gmail.
    public static func threads(
        _ db: Database,
        mailbox: Mailbox,
        accounts: [AccountFolders],
        restrictTo messageIDs: [Int64]? = nil,
        limit: Int
    ) throws -> [ThreadSummary] {
        let relevant = accounts.filter { mailbox.accountId == nil || $0.accountId == mailbox.accountId }
        guard !relevant.isEmpty else { return [] }

        var condition = relevant.map { $0.condition(for: mailbox.kind) }.joined(operator: .or)
        if let messageIDs {
            condition = condition && messageIDs.contains(Column("id"))
        }
        let context = relevant.map { $0.conversationCondition(for: mailbox.kind) }.joined(operator: .or) || condition
        // Copies of one message in several folders count once.
        let request = SQLRequest<ThreadSummary>(literal: """
            SELECT latest.*, thread.messageCount, thread.unreadCount, thread.anyFlagged, thread.anyAttachment,
                (SELECT group_concat(sender, char(30)) FROM (
                    SELECT lower(fromEmail) || char(31) || MAX(fromName) AS sender, MIN(date) AS firstDate
                    FROM message
                    WHERE accountId = thread.accountId AND threadKey = thread.threadKey AND hidden = 0 AND (\(context))
                    GROUP BY lower(fromEmail)
                    ORDER BY firstDate
                )) AS participantList
            FROM (
                SELECT accountId, threadKey, MAX(message.date) AS lastDate,
                       COUNT(DISTINCT COALESCE(message.messageId, 'row:' || message.id)) AS messageCount,
                       COUNT(DISTINCT CASE WHEN message.seen THEN NULL ELSE COALESCE(message.messageId, 'row:' || message.id) END) AS unreadCount,
                       MAX(message.flagged) AS anyFlagged, MAX(message.hasAttachments) AS anyAttachment
                FROM (SELECT DISTINCT accountId, threadKey FROM message WHERE hidden = 0 AND (\(condition))) AS member
                JOIN message USING (accountId, threadKey)
                WHERE message.hidden = 0 AND (\(context))
                GROUP BY accountId, threadKey
                ORDER BY lastDate DESC
                LIMIT \(limit)
            ) AS thread
            JOIN message AS latest ON latest.id = (
                SELECT id FROM message
                WHERE accountId = thread.accountId AND threadKey = thread.threadKey AND hidden = 0 AND (\(context))
                ORDER BY date DESC LIMIT 1
            )
            ORDER BY thread.lastDate DESC
            """)
        return try request.fetchAll(db)
    }

    /// Messages of a thread as seen from `mailbox`, newest first, without duplicates copied across folders.
    /// Trash and Spam show only their own copies, other mailboxes leave them out, and a search
    /// (`.everywhere`) falls back to them when the thread exists nowhere else.
    public static func threadMessages(_ db: Database, thread: ThreadID, folders: AccountFolders, mailbox: MailboxKind) throws -> [MessageRecord] {
        let trashAndSpam = Set([folders.path(for: .trash), folders.path(for: .junk)].compactMap { $0 })
        let all = try MessageRecord
            .filter(Column("accountId") == thread.accountId && Column("threadKey") == thread.threadKey && Column("hidden") == false)
            .order(Column("date").desc)
            .fetchAll(db)
        let inTrashOrSpam = all.filter { trashAndSpam.contains($0.folder) }
        let elsewhere = all.filter { !trashAndSpam.contains($0.folder) }

        let shown: [MessageRecord]
        switch mailbox {
        case .trash, .spam: shown = inTrashOrSpam
        case .everywhere: shown = elsewhere.isEmpty ? inTrashOrSpam : elsewhere
        default: shown = elsewhere
        }

        var seen = Set<String>()
        return shown.filter { message in
            guard let messageId = message.messageId else { return true }
            return seen.insert(messageId).inserted
        }
    }

    /// Inbox threads per account: all of them, and those with an unread message in the Inbox.
    public static func inboxCounts(_ db: Database, accounts: [AccountFolders]) throws -> [String: InboxCount] {
        guard !accounts.isEmpty else { return [:] }
        let condition = accounts.map { $0.condition(for: .inbox) }.joined(operator: .or)
        let request = SQLRequest<Row>(literal: """
            SELECT accountId, COUNT(DISTINCT threadKey) AS total,
                   COUNT(DISTINCT CASE WHEN seen THEN NULL ELSE threadKey END) AS unread
            FROM message
            WHERE hidden = 0 AND (\(condition))
            GROUP BY accountId
            """)
        var counts: [String: InboxCount] = [:]
        for row in try request.fetchAll(db) {
            counts[row["accountId"]] = InboxCount(total: row["total"], unread: row["unread"])
        }
        return counts
    }

    public static func folders(_ db: Database, accountId: String) throws -> [FolderRecord] {
        try FolderRecord.filter(Column("accountId") == accountId).fetchAll(db)
    }

    /// Full-text search over subject, participants and downloaded bodies.
    public static func search(_ db: Database, query: String, limit: Int = 500) throws -> [Int64] {
        let terms = query.split(whereSeparator: \.isWhitespace)
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        let pattern = terms.map { "\"\($0)\"*" }.joined(separator: " ")
        return try Int64.fetchAll(db, sql: "SELECT rowid FROM message_fts WHERE message_fts MATCH ? LIMIT ?", arguments: [pattern, limit])
    }

    public static func contacts(_ db: Database, matching prefix: String, limit: Int = 8) throws -> [ContactRecord] {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return try ContactRecord.order(Column("score").desc, Column("lastSeen").desc).limit(limit).fetchAll(db)
        }
        let like = "%\(trimmed.replacingOccurrences(of: "%", with: ""))%"
        return try ContactRecord
            .filter(Column("email").like(like) || Column("name").like(like))
            .order(Column("score").desc, Column("lastSeen").desc)
            .limit(limit)
            .fetchAll(db)
    }

    public static func body(_ db: Database, messageRowId: Int64) throws -> Data? {
        try Data.fetchOne(db, sql: "SELECT raw FROM body WHERE messageRowId = ?", arguments: [messageRowId])
    }

    public static func recordContacts(_ db: Database, _ addresses: [EmailAddress], weight: Int, date: Date) throws {
        for address in addresses where address.isValid {
            let email = address.email.lowercased()
            try db.execute(sql: """
                INSERT INTO contact (email, name, score, lastSeen) VALUES (?, ?, ?, ?)
                ON CONFLICT(email) DO UPDATE SET
                    score = score + excluded.score,
                    name = CASE WHEN excluded.name != '' THEN excluded.name ELSE name END,
                    lastSeen = MAX(lastSeen, excluded.lastSeen)
                """, arguments: [email, address.name, weight, date])
        }
    }
}
