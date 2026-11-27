import Foundation
import GRDB

/// Replies shown in their thread as soon as they are sent, until the server's copy syncs in.
/// They live in a folder no server has, with negative UIDs, so sync and actions leave them alone.
public enum PendingMessages {
    public static let folder = "\u{1}pending"

    /// Adds the reply queued in `item` to the thread it answers. Mail that answers nothing is left to sync.
    public static func add(_ item: OutboxRecord, gmail: Bool, db: Database) throws {
        guard let outboxID = item.id, let replyTo = item.replyToMessageRowId,
              let original = try MessageRecord.fetchOne(db, key: replyTo) else { return }
        try remove(messageId: item.messageId, accountId: item.accountId, db: db)

        let message = try item.decodedMessage()
        let parsed = MIMEParser.parse(item.raw)
        var record = MessageRecord(
            id: nil,
            accountId: item.accountId,
            folder: folder,
            uid: -outboxID,
            gmailMessageId: nil,
            threadKey: original.threadKey,
            messageId: item.messageId,
            inReplyTo: message.inReplyTo,
            references: message.references.joined(separator: " "),
            subject: message.subject,
            fromName: message.from.name,
            fromEmail: message.from.email,
            toAddresses: AddressParser.format(message.to),
            ccAddresses: AddressParser.format(message.cc),
            replyTo: "",
            date: Date(),
            size: item.raw.count,
            seen: true,
            flagged: false,
            answered: false,
            draft: false,
            labels: gmail ? LabelSet.encode(["\\Sent"]) : "",
            hasAttachments: !parsed.visibleAttachments.isEmpty,
            snippet: parsed.snippet,
            hasBody: true,
            hidden: false
        )
        try record.insert(db)
        try db.execute(sql: "INSERT INTO body (messageRowId, raw) VALUES (?, ?)", arguments: [record.id, item.raw])
    }

    public static func remove(messageId: String?, accountId: String, db: Database) throws {
        guard let messageId else { return }
        try db.execute(
            sql: "DELETE FROM message WHERE accountId = ? AND folder = ? AND messageId = ?",
            arguments: [accountId, folder, messageId]
        )
    }
}
