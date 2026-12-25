import Foundation
import GRDB
import PoscarCore

// Does what the app does between a key press and having something to draw. Prints a line for each
// time: what, a tab, microseconds; and `=what`, a tab and a count, which must match the Blood side.

/// As many conversations as the app reads at once.
let pageSize = 300

func measure<T>(_ name: String, _ work: () throws -> T) rethrows -> T {
    let from = DispatchTime.now().uptimeNanoseconds
    let result = try work()
    print("\(name)\t\(Double(DispatchTime.now().uptimeNanoseconds - from) / 1000)")
    return result
}

struct Mail {
    let database: MailDatabase
    let accounts: [Account]
    let folders: [String: AccountFolders]

    init(directory: URL) throws {
        accounts = try AccountStore(fileURL: directory.appendingPathComponent("accounts.json")).load()
        let database = try MailDatabase(url: directory.appendingPathComponent("mail.sqlite"))
        self.database = database
        folders = try database.writer.read { [accounts] db in
            try Dictionary(uniqueKeysWithValues: accounts.map {
                ($0.id, AccountFolders(accountId: $0.id, isGmail: $0.isGmail, folders: try MailQueries.folders(db, accountId: $0.id)))
            })
        }
    }

    func list(_ mailbox: Mailbox, restrictTo: [Int64]? = nil) throws -> [ThreadSummary] {
        let isEverywhere = mailbox.kind == .everywhere
        let listed = accounts.filter { mailbox.accountId != nil || isEverywhere || $0.showsInUnified }.compactMap { folders[$0.id] }
        return try database.writer.read { try MailQueries.threads($0, mailbox: mailbox, accounts: listed, restrictTo: restrictTo, limit: pageSize) }
    }

    func counts() throws -> [String: InboxCount] {
        try database.writer.read { try MailQueries.inboxCounts($0, accounts: Array(folders.values)) }
    }

    func page(_ thread: ThreadID) throws -> String {
        let messages = try database.writer.read {
            try MailQueries.threadMessages($0, thread: thread, folders: folders[thread.accountId]!, mailbox: .inbox)
        }
        let shown = try messages.map { record -> RenderableMessage in
            let id = record.id!
            guard let raw = try database.writer.read({ try MailQueries.body($0, messageRowId: id) }) else {
                return RenderableMessage(record: record, parsed: nil)
            }
            let parsed = MIMEParser.parse(raw)
            return RenderableMessage(
                record: record, parsed: parsed, document: BodyDocument(parsed, messageID: id),
                thumbnails: AttachmentThumbnails.make(for: parsed.visibleAttachments)
            )
        }
        return ThreadRenderer.render(
            subject: messages.first?.subject ?? "", messages: shown, expanded: [], loadImages: true,
            accountEmail: accounts.first { $0.id == thread.accountId }?.email ?? ""
        ).html
    }

    func star(_ thread: ThreadID, _ action: MailAction) throws {
        try database.writer.write { db in
            let accountFolders = folders[thread.accountId]!
            let messages = try MailQueries.threadMessages(db, thread: thread, folders: accountFolders, mailbox: .inbox)
            let plan = ActionPlanner.plan(action, messages: messages, folders: accountFolders, mailbox: .inbox)
            guard !plan.updated.isEmpty else { return }
            try PendingActions.add(
                plan, actionID: UUID(), accountId: thread.accountId, failureText: "", sendAt: Date().addingTimeInterval(1_000_000), db: db
            )
        }
    }
}

let arguments = CommandLine.arguments
let directory = URL(fileURLWithPath: arguments[2])
if arguments[1] == "start" {
    try measure("start") {
        let mail = try Mail(directory: directory)
        _ = try mail.list(Mailbox(kind: .inbox))
        _ = try mail.counts()
    }
    exit(0)
}

let mail = try Mail(directory: directory)
for round in 0..<6 {
    for accountId in [nil] + mail.accounts.map({ Optional($0.id) }) {
        for kind in [MailboxKind.inbox, .starred, .sent, .drafts, .archive, .spam, .trash] {
            let threads = try measure("list") { try mail.list(Mailbox(accountId: accountId, kind: kind)) }
            if round == 0 { print("=list\t\(threads.count)") }
        }
    }
    let counts = try measure("counts") { try mail.counts() }
    if round == 0 { print("=counts\t\(counts.values.reduce(0) { $0 + $1.unread })") }
}
for round in 0..<8 {
    for query in arguments[3].split(separator: "|") {
        let found = try measure("search") {
            let ids = try mail.database.writer.read { try MailQueries.search($0, query: SearchQuery(String(query))) }
            return try mail.list(Mailbox(kind: .everywhere), restrictTo: ids)
        }
        if round == 0 { print("=search\t\(found.count)") }
    }
}
let inbox = try mail.list(Mailbox(kind: .archive)).prefix(200)
for _ in 0..<3 {
    for thread in inbox { _ = try measure("open") { try mail.page(thread.id) } }
}
for action in [MailAction.star, .unstar] {
    for thread in inbox.prefix(100) { try measure("star") { try mail.star(thread.id, action) } }
}
