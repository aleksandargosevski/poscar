import Foundation

/// A change shown in the thread list the moment a key is pressed, until the database query catches up.
public struct ThreadEdit: Identifiable, Sendable {
    private enum Change: Sendable {
        case action(MailAction, on: Set<ThreadID>)
        case restore([ThreadSummary])
    }

    public let id = UUID()
    private let change: Change
    private let mailbox: Mailbox
    /// Set once the change is stored; query results from this revision on already include it.
    public var revision: Int64?

    public init(_ action: MailAction, on threads: Set<ThreadID>, in mailbox: Mailbox) {
        change = .action(action, on: threads)
        self.mailbox = mailbox
    }

    /// Brings back threads as they were before an action, for undo.
    public init(restoring threads: [ThreadSummary], in mailbox: Mailbox) {
        change = .restore(threads)
        self.mailbox = mailbox
    }

    public func applied(to threads: [ThreadSummary], in viewed: Mailbox, gmailAccounts: Set<String>) -> [ThreadSummary] {
        switch change {
        case .action(let action, let targets):
            return threads.compactMap { thread in
                guard targets.contains(thread.id) else { return thread }
                let isGmail = gmailAccounts.contains(thread.id.accountId)
                if viewed == mailbox, action.hidesThread(in: viewed.kind, isGmail: isGmail) { return nil }
                return action.applied(to: thread)
            }
        case .restore(let restored):
            guard viewed == mailbox else { return threads }
            let ids = Set(restored.map(\.id))
            return (threads.filter { !ids.contains($0.id) } + restored).sorted { $0.latest.date > $1.latest.date }
        }
    }
}

extension MailAction {
    /// Whether the thread is certain to leave the list. When that depends on where its other
    /// messages are, this is false and the list waits for the query instead of flickering.
    func hidesThread(in mailbox: MailboxKind, isGmail: Bool) -> Bool {
        if self == .unstar { return mailbox == .starred }
        guard isGmail else {
            // These lists span several folders, and actions leave the copies in Sent alone.
            if [.starred, .archive, .everywhere].contains(mailbox) { return false }
            if case .moveTo(let path) = self { return mailbox != .label(path) }
            if case .removeLabel = self { return false }
            return removesThread(from: mailbox)
        }
        switch self {
        case .moveTo(let label):
            // Elsewhere on Gmail this only adds a label.
            if case .label(let current) = mailbox { return current != label }
            return mailbox == .inbox || mailbox.isTrashOrSpam
        case .moveToInbox:
            return mailbox.isTrashOrSpam
        default:
            return removesThread(from: mailbox)
        }
    }

    fileprivate func applied(to thread: ThreadSummary) -> ThreadSummary {
        var changed = thread
        switch self {
        case .markRead: changed.unreadCount = 0
        case .markUnread: changed.unreadCount = max(1, thread.unreadCount)
        case .star: changed.isFlagged = true
        case .unstar: changed.isFlagged = false
        default: break
        }
        return changed
    }
}
