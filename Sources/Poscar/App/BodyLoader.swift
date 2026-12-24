import Foundation
import PoscarCore

/// Reads, parses and keeps message bodies in memory. The selected conversation and its neighbors
/// are prepared while the list is browsed, so opening one has nothing left to wait for.
@MainActor
final class BodyLoader {
    final class Body: Sendable {
        let parsed: ParsedMessage
        let thumbnails: [Int: Data]
        let document: BodyDocument

        init(raw: Data, messageID: Int64) {
            parsed = MIMEParser.parse(raw)
            thumbnails = AttachmentThumbnails.make(for: parsed.visibleAttachments)
            document = BodyDocument(parsed, messageID: messageID)
        }
    }

    private static let cacheBytes = 100_000_000
    /// How long a selection has to rest, so running through the list with `j` loads nothing.
    private static let preloadDelay: UInt64 = 150_000_000

    private unowned let model: AppModel
    private let cache = NSCache<NSNumber, Body>()
    private var loads: [Int64: Task<Body, Error>] = [:]
    private var preloadTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        cache.totalCostLimit = Self.cacheBytes
    }

    func cached(_ id: Int64) -> Body? {
        cache.object(forKey: NSNumber(value: id))
    }

    /// Joins a load of the same message that is already running.
    func load(_ message: MessageRecord) async throws -> Body {
        guard let id = message.id, let database = model.database else { throw PoscarError.invalidInput("Message is not saved") }
        if let body = cached(id) { return body }
        if let running = loads[id] { return try await running.value }
        let engine = model.engine(for: message.accountId)
        let task = Task.detached(priority: .userInitiated) { () -> (Body, Int) in
            let raw: Data
            if let stored = try await database.writer.read({ db in try MailQueries.body(db, messageRowId: id) }) {
                raw = stored
            } else if let engine {
                raw = try await engine.body(for: message)
            } else {
                throw PoscarError.connection("Account is offline")
            }
            return (Body(raw: raw, messageID: id), raw.count)
        }
        let load = Task {
            defer { loads[id] = nil }
            let (body, size) = try await task.value
            cache.setObject(body, forKey: NSNumber(value: id), cost: size)
            return body
        }
        loads[id] = load
        return try await load.value
    }

    /// Prepares the selected conversation, then the ones around it, one message at a time so that
    /// a conversation opened meanwhile waits for one download at most.
    func preloadAroundSelection() {
        preloadTask?.cancel()
        guard model.focus == .list, let index = model.selectedIndex, let database = model.database else { return }
        let threads = [0, 1, 2, -1, 3]
            .map { index + $0 }
            .filter(model.threads.indices.contains)
            .map { model.threads[$0].id }
        let folders = model.folders
        let mailbox = model.viewedMailbox.kind
        preloadTask = Task {
            do {
                try await Task.sleep(nanoseconds: Self.preloadDelay)
                for thread in threads {
                    guard let accountFolders = folders[thread.accountId] else { continue }
                    let messages = try await database.writer.read { db in
                        try MailQueries.threadMessages(db, thread: thread, folders: accountFolders, mailbox: mailbox)
                    }
                    for message in messages where message.size < AccountSync.bodyPrefetchMaxSize {
                        try Task.checkCancellation()
                        _ = try await load(message)
                    }
                }
            } catch {
                // Opening the conversation tries again and reports what went wrong.
            }
        }
    }

    func cancelPreload() {
        preloadTask?.cancel()
    }
}
