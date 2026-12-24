import AppKit
import GRDB
import PoscarCore
import SwiftUI

enum FocusArea {
    case list
    case reader
}

enum Overlay: Equatable {
    case palette
    case shortcuts
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var undoable = false
    var isError = false
}

enum UndoEntry {
    case action(UUID, threads: [ThreadSummary], mailbox: Mailbox)
    case send(Int64)
}

struct ThreadDetail {
    var thread: ThreadID
    var messages: [MessageRecord] = []
    var parsed: [Int64: ParsedMessage] = [:]
    var thumbnails: [Int64: [Int: Data]] = [:]
    var documents: [Int64: BodyDocument] = [:]
    var errors: [Int64: String] = [:]
    var initiallyUnread: Set<Int64> = []
    var loadImages: Bool
    var focusedIndex: Int?

    /// Messages are newest first.
    var subject: String { messages.first?.subject ?? "" }
    /// Set once the first query returned; until then the reader stays empty.
    var isLoaded = false
    /// Whether to show the conversation while some bodies are still missing.
    var showsPartially = false

    var hasAllBodies: Bool {
        messages.allSatisfy { message in message.id.map { parsed[$0] != nil || errors[$0] != nil } ?? true }
    }

    var focusedMessage: MessageRecord? {
        guard let focusedIndex, messages.indices.contains(focusedIndex) else { return messages.first }
        return messages[focusedIndex]
    }
}

@MainActor
@Observable
final class AppModel {
    // MARK: - State shown by views

    var accounts: [Account] = []
    var folders: [String: AccountFolders] = [:]
    var mailbox: Mailbox = .unifiedInbox
    var threads: [ThreadSummary] = [] {
        didSet { dateGroupCache = nil }
    }
    /// True while a list that was never shown before is being queried.
    var isLoadingThreads = false
    var selectedThreadID: ThreadID? {
        didSet {
            guard oldValue != selectedThreadID else { return }
            if focus == .reader {
                if selectedThreadID == nil { closeThread() } else { loadDetail() }
            } else {
                bodies.preloadAroundSelection()
            }
        }
    }
    var checked: Set<ThreadID> = []
    var detail: ThreadDetail?
    /// `.reader` means a conversation is open over the list.
    var focus: FocusArea = .list
    var overlay: Overlay?
    var paletteMode: PaletteMode = .commands
    var paletteQuery = "" {
        didSet { paletteIndex = 0 }
    }
    var paletteIndex = 0
    var toast: Toast?
    var syncStatus: [String: String] = [:]
    /// Accounts still checking for mail after ⌘R; drives the spinner and the progress bar.
    var refreshingAccounts: Set<String> = []
    var isRefreshing: Bool { !refreshingAccounts.isEmpty }
    var accountErrors: [String: String] = [:]
    var keymap = Keymap()
    var keymapWarnings: [String] = []
    var pendingKeys: [KeyChord] = []
    var searchText = ""
    var activeSearch: String?
    var searchResultIDs: [Int64]?
    var isSearching = false
    var scheduled: [OutboxRecord] = []
    var showingScheduled = false {
        didSet { if showingScheduled { showingAttachments = false } }
    }
    var showingAttachments = false {
        didSet {
            if showingAttachments {
                showingScheduled = false
                if focus == .reader { closeThread() }
                observeAttachments()
            } else {
                attachmentObservationStore = nil
            }
        }
    }
    var attachmentFilter = AttachmentFilter() {
        didSet { if showingAttachments, attachmentFilter != oldValue { observeAttachments() } }
    }
    var attachments: [AttachmentRecord] = []
    var selectedAttachmentID: Int64?
    /// Columns the attachment grid currently shows, so ↑/↓ move by a whole row.
    @ObservationIgnored var attachmentColumns = 1
    var attachmentCounts: [AttachmentKind: Int] = [:]
    var searchSuggestions: [SearchSuggestion] = []
    var searchSuggestionIndex = 0
    var inboxCounts: [String: InboxCount] = [:]
    /// Unread inbox conversations of the accounts shown in All Accounts; drives the Dock and menu bar badges.
    var unreadCount: Int { unifiedAccounts.reduce(0) { $0 + (inboxCounts[$1.id]?.unread ?? 0) } }
    var unifiedAccounts: [Account] { accounts.filter(\.showsInUnified) }
    var fatalError: String?
    nonisolated static let threadPage = 300
    var threadLimit = AppModel.threadPage
    var searchFocusRequest = 0
    /// Where the active search looks: everywhere, or the mailbox named by `in:`.
    var searchScope = Mailbox(kind: .everywhere)
    var sidebarVisible = true
    var listScrollTarget: ThreadID?

    var showInDock = true {
        didSet {
            if !showInDock, !showInMenuBar { showInMenuBar = true }
            UserDefaults.standard.set(showInDock, forKey: "showInDock")
            applyAppearance()
        }
    }
    var showInMenuBar = true {
        didSet {
            if !showInMenuBar, !showInDock { showInDock = true }
            UserDefaults.standard.set(showInMenuBar, forKey: "showInMenuBar")
            applyAppearance()
        }
    }
    /// System-wide shortcut that shows or hides Poscar.
    var toggleHotKey: KeyChord? = KeyChord(parsing: "ctrl+opt+m") {
        didSet {
            UserDefaults.standard.set(toggleHotKey?.description ?? "", forKey: "toggleHotKey")
            registerHotKey()
        }
    }
    var hotKeyError: String?
    var notificationsAllowed: Bool?

    @ObservationIgnored var alwaysLoadImages: Bool {
        get { UserDefaults.standard.bool(forKey: "alwaysLoadImages") }
        set { UserDefaults.standard.set(newValue, forKey: "alwaysLoadImages") }
    }

    // MARK: - Services

    @ObservationIgnored private(set) var database: MailDatabase?
    @ObservationIgnored var engines: [String: AccountSync] = [:]
    @ObservationIgnored let accountStore = AccountStore()
    @ObservationIgnored let keymapStore = KeymapStore()
    @ObservationIgnored let reader = ReaderController()
    @ObservationIgnored let keyboard = KeyboardRouter()
    @ObservationIgnored let notifications = NotificationController()
    @ObservationIgnored let menuBar = MenuBarController()
    @ObservationIgnored let hotKey = GlobalHotKey()
    @ObservationIgnored let googleTokens = GoogleTokenStore(oauth: GoogleOAuth(client: GoogleClient.config))
    @ObservationIgnored lazy var actions = ActionQueue(model: self)
    @ObservationIgnored lazy var bodies = BodyLoader(model: self)
    @ObservationIgnored lazy var composers = ComposerManager(model: self)
    @ObservationIgnored var undoStack: [UndoEntry] = []
    @ObservationIgnored weak var mainWindow: NSWindow?
    @ObservationIgnored var openMainWindow: (() -> Void)?

    /// The list as last queried, the revision it includes, and the edits it does not include yet.
    @ObservationIgnored private var queriedThreads: [ThreadSummary] = []
    @ObservationIgnored private var queriedRevision: Int64 = 0
    @ObservationIgnored private var threadEdits: [ThreadEdit] = []
    /// First page of the lists seen or likely to be opened next, shown until their query returns.
    @ObservationIgnored private var listCache: [Mailbox: [ThreadSummary]] = [:]
    @ObservationIgnored private var cacheTask: Task<Void, Never>?
    /// The mailbox `queriedThreads` belongs to, nil for search results.
    @ObservationIgnored private var listedMailbox: Mailbox?
    @ObservationIgnored private var dateGroupCache: (day: Date, groups: [DateGroup])?
    @ObservationIgnored private var typingSearchTask: Task<Void, Never>?
    /// Identifies the latest search, so that answers to earlier ones are ignored.
    @ObservationIgnored private var searchRun = UUID()
    @ObservationIgnored private var threadObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var detailObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var folderObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var badgeObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var outboxObservation: AnyDatabaseCancellable?
    @ObservationIgnored var attachmentObservationStore: AnyDatabaseCancellable?
    @ObservationIgnored private var outboxTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var newMailDuringRefresh = 0
    @ObservationIgnored private var refreshStartedAt = Date.distantPast
    /// IDLE pushes new mail at once; this catches connections that died without noticing.
    static let pollInterval: UInt64 = 120
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var markedReadThread: ThreadID?
    @ObservationIgnored private var lastSelectedIndex = 0
    @ObservationIgnored var isSendingOutbox = false
    /// Expanded messages change through scripts in the web view; keeping them out of observation avoids a reload.
    @ObservationIgnored var expandedMessages: Set<Int64> = []
    /// Opening a folder selects its first conversation once the list has loaded.
    @ObservationIgnored var selectFirstWhenLoaded = true
    @ObservationIgnored private var renderCache: (key: String, output: ThreadRenderer.Output)?

    // MARK: - Lifecycle

    func start() {
        do {
            database = try MailDatabase(url: MailDatabase.defaultURL)
        } catch {
            fatalError = error.localizedDescription
            return
        }
        do {
            accounts = try accountStore.load()
        } catch {
            showError(error.localizedDescription)
        }
        reloadKeymap()
        loadAppearance()
        accounts.forEach(startEngine)
        observeFolders()
        observeOutbox()
        keyboard.install(model: self)
        reader.install(model: self)
        notifications.install(model: self)
        indexOldAttachments()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollInterval * 1_000_000_000)
                guard let self else { return }
                for engine in engines.values { Task { await engine.sync() } }
            }
        }
        outboxTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.processOutbox()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restartEngines() }
        }
    }

    func prepareForTermination() async {
        await actions.sendAll()
        for engine in engines.values { await engine.stop() }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let window = mainWindow ?? NSApp.windows.first { $0.identifier?.rawValue == "main" || $0.title == "Pošćar" }
        if let window {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
    }

    // MARK: - Dock, menu bar and global shortcut

    private func loadAppearance() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "showInDock") != nil { showInDock = defaults.bool(forKey: "showInDock") }
        if defaults.object(forKey: "showInMenuBar") != nil { showInMenuBar = defaults.bool(forKey: "showInMenuBar") }
        if let stored = defaults.string(forKey: "toggleHotKey") { toggleHotKey = KeyChord(parsing: stored) }
        menuBar.install(model: self)
        hotKey.onPress = { [weak self] in self?.toggleAppVisibility() }
        applyAppearance()
        registerHotKey()
    }

    private func applyAppearance() {
        let policy: NSApplication.ActivationPolicy = showInDock ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            // Switching to accessory hides the app's windows from the switcher; keep the window up front.
            if !showInDock { DispatchQueue.main.async { [weak self] in self?.showMainWindow() } }
        }
        menuBar.setVisible(showInMenuBar)
        updateBadges()
    }

    func updateBadges() {
        NSApp.dockTile.badgeLabel = showInDock && unreadCount > 0 ? "\(unreadCount)" : nil
        menuBar.update(unread: unreadCount)
    }

    private func registerHotKey() {
        hotKeyError = hotKey.register(toggleHotKey) ? nil : "\(toggleHotKey?.symbols.joined() ?? "") is taken by another app or needs ⌘, ⌃ or ⌥."
    }

    func toggleAppVisibility() {
        if NSApp.isActive, mainWindow?.isKeyWindow == true {
            NSApp.hide(nil)
        } else {
            showMainWindow()
        }
    }

    func reloadKeymap() {
        let loaded = keymapStore.load()
        keymap = loaded.keymap
        keymapWarnings = loaded.warnings
    }

    func saveKeymap(_ keymap: Keymap) {
        do {
            try keymapStore.save(keymap)
            self.keymap = keymap
            keymapWarnings = []
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Engines

    func startEngine(_ account: Account) {
        guard let database else { return }
        let credentials = credentialProvider(for: account)
        let engine = AccountSync(account: account, credentials: credentials, database: database)
        engines[account.id] = engine
        let accountID = account.id
        Task {
            await engine.setHandlers(
                newMail: { [weak self] messages in
                    Task { @MainActor in self?.notifyNewMail(messages, accountID: accountID) }
                },
                status: { [weak self] status in
                    Task { @MainActor in self?.syncStatus[accountID] = status }
                },
                error: { [weak self] error in
                    Task { @MainActor in self?.accountErrors[accountID] = error.localizedDescription }
                }
            )
            await engine.setCheckedHandler { [weak self] succeeded in
                Task { @MainActor in
                    if succeeded {
                        self?.accountErrors[accountID] = nil
                        self?.actions.send(accountID)
                    }
                    self?.finishRefresh(accountID)
                }
            }
            await engine.start()
        }
    }

    func stopEngine(_ accountID: String) async {
        if let engine = engines.removeValue(forKey: accountID) {
            await engine.stop()
        }
    }

    func restartEngines() {
        Task {
            for account in accounts {
                await stopEngine(account.id)
                startEngine(account)
            }
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        accountErrors = [:]
        newMailDuringRefresh = 0
        refreshStartedAt = Date()
        refreshingAccounts = Set(accounts.map(\.id))
        for (id, engine) in engines {
            syncStatus[id] = "Checking for mail…"
            Task { await engine.sync() }
        }
        for account in accounts where engines[account.id] == nil {
            startEngine(account)
        }
        // An account that never answers must not leave the spinner running.
        let started = refreshStartedAt
        Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if refreshStartedAt == started, isRefreshing {
                refreshingAccounts = []
                showToast("Some accounts did not answer", isError: true)
            }
        }
    }

    private func finishRefresh(_ accountID: String) {
        guard refreshingAccounts.contains(accountID) else { return }
        if syncStatus[accountID] == "Checking for mail…" { syncStatus[accountID] = nil }
        // Keep the spinner up briefly, so a fast check still reads as "checked" rather than a flicker.
        let remaining = 0.7 - Date().timeIntervalSince(refreshStartedAt)
        Task {
            if remaining > 0 { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            guard refreshingAccounts.remove(accountID) != nil, refreshingAccounts.isEmpty else { return }
            let count = newMailDuringRefresh
            showToast(count == 0 ? "No new mail" : count == 1 ? "1 new message" : "\(count) new messages")
        }
    }

    func engine(for accountID: String) -> AccountSync? {
        engines[accountID]
    }

    func account(_ id: String) -> Account? {
        accounts.first { $0.id == id }
    }

    func accountIndex(_ id: String) -> Int {
        accounts.firstIndex { $0.id == id } ?? 0
    }

    private func notifyNewMail(_ messages: [MessageRecord], accountID: String) {
        accountErrors[accountID] = nil
        if isRefreshing { newMailDuringRefresh += messages.count }
        guard let account = account(accountID), account.notificationsEnabled else { return }
        notifications.post(messages, account: account)
    }

    // MARK: - Observation

    func observeFolders() {
        guard let database else { return }
        folderObservation = ValueObservation
            .tracking { db in try FolderRecord.fetchAll(db).map(\.layout) }
            .removeDuplicates()
            .start(in: database.writer, scheduling: .immediate) { [weak self] error in
                self?.showError(error.localizedDescription)
            } onChange: { [weak self] records in
                self?.foldersChanged(records)
            }
    }

    func foldersChanged(_ records: [FolderRecord]) {
        let grouped = Dictionary(grouping: records, by: \.accountId)
        var result: [String: AccountFolders] = [:]
        for account in accounts {
            result[account.id] = AccountFolders(accountId: account.id, isGmail: account.isGmail, folders: grouped[account.id] ?? [])
        }
        guard result != folders else { return }
        folders = result
        forgetCachedLists()
        observeThreads()
        observeBadge()
        if detail != nil { loadDetail() }
    }

    /// The mailbox the list shows: the search scope while searching, otherwise the selected mailbox.
    var viewedMailbox: Mailbox { activeSearch != nil ? searchScope : mailbox }

    /// Shows the last known list at once and replaces it when the query, run off the main thread, returns.
    func observeThreads() {
        guard let database else { return }
        let mailbox = viewedMailbox
        let accountFolders = listedFolders(of: mailbox)
        let restrictTo = searchResultIDs
        let limit = threadLimit

        if activeSearch != nil, restrictTo == nil {
            threadObservation = nil
            listedMailbox = nil
            isLoadingThreads = false
            queriedThreads = []
            threads = []
            return
        }
        // Search results are not cached; until they arrive the previous list stays.
        let cacheKey = activeSearch == nil ? mailbox : nil
        isLoadingThreads = false
        if let cacheKey, cacheKey != listedMailbox {
            isLoadingThreads = listCache[cacheKey] == nil
            queriedThreads = listCache[cacheKey] ?? []
            showEditedThreads()
        }
        listedMailbox = cacheKey
        threadObservation = ValueObservation
            .tracking { db in
                ThreadList(
                    threads: try MailQueries.threads(db, mailbox: mailbox, accounts: accountFolders, restrictTo: restrictTo, limit: limit),
                    revision: try PendingActions.revision(db)
                )
            }
            .removeDuplicates()
            .start(in: database.writer, scheduling: .mainActor) { [weak self] error in
                self?.isLoadingThreads = false
                self?.showError(error.localizedDescription)
            } onChange: { [weak self] list in
                guard let self else { return }
                isLoadingThreads = false
                queriedThreads = list.threads
                queriedRevision = list.revision
                showEditedThreads()
                if let cacheKey {
                    listCache[cacheKey] = Array(list.threads.prefix(Self.threadPage))
                    cacheLists(near: cacheKey)
                }
            }
    }

    private func listedFolders(of mailbox: Mailbox) -> [AccountFolders] {
        // Searching everywhere still covers accounts left out of All Accounts.
        let listed = mailbox.accountId == nil && mailbox.kind != .everywhere ? unifiedAccounts : accounts
        return listed.compactMap { folders[$0.id] }
    }

    /// Queries the lists one key press away, so that the first visit is as quick as the next.
    private func cacheLists(near mailbox: Mailbox) {
        guard let database, cacheTask == nil else { return }
        let siblings = MailboxKind.standard.map { Mailbox(accountId: mailbox.accountId, kind: $0) }
        let otherAccounts = mailbox.kind.isLabel ? [] : ([nil] + accounts.map(\.id)).map { Mailbox(accountId: $0, kind: mailbox.kind) }
        let missing = (siblings + otherAccounts).filter { listCache[$0] == nil }
        guard !missing.isEmpty else { return }
        cacheTask = Task(priority: .utility) {
            defer { cacheTask = nil }
            for mailbox in missing {
                let accountFolders = listedFolders(of: mailbox)
                let list = try? await database.writer.read { db in
                    try MailQueries.threads(db, mailbox: mailbox, accounts: accountFolders, limit: Self.threadPage)
                }
                if listCache[mailbox] == nil { listCache[mailbox] = list }
            }
        }
    }

    func forgetCachedLists() {
        listCache = [:]
    }

    private struct ThreadList: Equatable {
        var threads: [ThreadSummary]
        var revision: Int64
    }

    /// Shows the edit now and drops it once the list query includes the change `write` stores.
    /// Returns false when nothing was stored, and the edit is taken back.
    func show(_ edit: ThreadEdit, until write: Task<Int64?, Error>) async throws -> Bool {
        threadEdits.append(edit)
        showEditedThreads()
        var revision: Int64?
        defer {
            if let index = threadEdits.firstIndex(where: { $0.id == edit.id }) {
                if let revision { threadEdits[index].revision = revision } else { threadEdits.remove(at: index) }
            }
            showEditedThreads()
        }
        revision = try await write.value
        return revision != nil
    }

    private func showEditedThreads() {
        threadEdits.removeAll { edit in edit.revision.map { $0 <= queriedRevision } ?? false }
        let gmailAccounts = Set(accounts.filter(\.isGmail).map(\.id))
        let edited = threadEdits.reduce(queriedThreads) { threads, edit in
            edit.applied(to: threads, in: viewedMailbox, gmailAccounts: gmailAccounts)
        }
        if edited != threads || selectFirstWhenLoaded {
            threadsChanged(edited)
            bodies.preloadAroundSelection()
        }
    }

    private func threadsChanged(_ newThreads: [ThreadSummary]) {
        threads = newThreads
        checked = checked.filter { id in newThreads.contains { $0.id == id } }
        if selectFirstWhenLoaded, let first = newThreads.first {
            selectFirstWhenLoaded = false
            lastSelectedIndex = 0
            selectedThreadID = first.id
            listScrollTarget = first.id
            return
        }
        // Nothing is opened automatically: opening marks mail as read.
        guard let current = selectedThreadID else { return }
        if let index = newThreads.firstIndex(where: { $0.id == current }) {
            lastSelectedIndex = index
            return
        }
        guard !newThreads.isEmpty else {
            selectedThreadID = nil
            return
        }
        selectedThreadID = newThreads[min(lastSelectedIndex, newThreads.count - 1)].id
    }

    private func observeBadge() {
        guard let database else { return }
        let accountFolders = accounts.compactMap { folders[$0.id] }
        badgeObservation = ValueObservation
            .tracking { db in try MailQueries.inboxCounts(db, accounts: accountFolders) }
            .removeDuplicates()
            .start(in: database.writer, scheduling: .mainActor) { _ in } onChange: { [weak self] counts in
                self?.inboxCounts = counts
                self?.updateBadges()
            }
    }

    private func observeOutbox() {
        guard let database else { return }
        outboxObservation = ValueObservation
            .tracking { db in try OutboxRecord.order(Column("sendAt")).fetchAll(db) }
            .start(in: database.writer, scheduling: .immediate) { _ in } onChange: { [weak self] records in
                self?.scheduled = records
            }
    }

    // MARK: - Mailbox and selection

    /// `threads` under their date headings, kept until the list or the day changes.
    var dateGroups: [DateGroup] {
        let threads = threads
        let day = Calendar.current.startOfDay(for: Date())
        if let dateGroupCache, dateGroupCache.day == day { return dateGroupCache.groups }
        let groups = DateGroup.group(threads)
        dateGroupCache = (day, groups)
        return groups
    }

    func setMailbox(_ newMailbox: Mailbox) {
        showingScheduled = false
        showingAttachments = false
        guard newMailbox != mailbox || activeSearch != nil else {
            // Going to the folder you are already in returns to its top, e.g. `g i` from a thread.
            if focus == .reader { closeThread() }
            checked = []
            select(index: 0)
            return
        }
        mailbox = newMailbox
        clearSearchState()
        resetListPosition()
        observeThreads()
    }

    func resetListPosition() {
        checked = []
        lastSelectedIndex = 0
        threadLimit = Self.threadPage
        selectedThreadID = nil
        selectFirstWhenLoaded = true
        if focus == .reader { closeThread() }
    }

    var selectedIndex: Int? {
        guard let selectedThreadID else { return nil }
        return threads.firstIndex { $0.id == selectedThreadID }
    }

    func select(index: Int) {
        guard !threads.isEmpty else { return }
        let clamped = max(0, min(index, threads.count - 1))
        selectedThreadID = threads[clamped].id
        lastSelectedIndex = clamped
        listScrollTarget = threads[clamped].id
        if clamped >= threads.count - 20, threads.count >= threadLimit {
            threadLimit += Self.threadPage
            observeThreads()
        }
    }

    func loadMoreIfNeeded(_ thread: ThreadSummary) {
        guard threads.count >= threadLimit, thread.id == threads.last?.id else { return }
        threadLimit += Self.threadPage
        observeThreads()
    }

    var mailboxTitle: String {
        if let activeSearch { return "Search: \(activeSearch)" }
        if showingScheduled { return "Scheduled" }
        if showingAttachments { return "Attachments" }
        let title = displayName(for: mailbox.kind)
        let scope = mailbox.accountId.flatMap(account)?.name
        return scope.map { "\(title) · \($0)" } ?? title
    }

    // MARK: - Reading pane

    func openSelectedThread() {
        if selectedThreadID == nil { select(index: 0) }
        guard selectedThreadID != nil else { return }
        overlay = nil
        focus = .reader
        bodies.cancelPreload()
        loadDetail()
    }

    func closeThread() {
        focus = .list
        detailObservation = nil
        detail = nil
        mainWindow?.makeFirstResponder(nil)
        if let selectedThreadID { listScrollTarget = selectedThreadID }
    }

    func loadDetail() {
        detailObservation = nil
        guard let database, let threadID = selectedThreadID, let accountFolders = folders[threadID.accountId] else {
            detail = nil
            return
        }
        if detail?.thread != threadID {
            detail = ThreadDetail(thread: threadID, loadImages: alwaysLoadImages)
        }
        let viewedKind = viewedMailbox.kind
        detailObservation = ValueObservation
            .tracking { db in
                try MailQueries.threadMessages(db, thread: threadID, folders: accountFolders, mailbox: viewedKind)
            }
            .removeDuplicates()
            .start(in: database.writer, scheduling: .immediate) { [weak self] error in
                self?.showError(error.localizedDescription)
            } onChange: { [weak self] messages in
                self?.detailMessagesChanged(messages, thread: threadID)
            }
    }

    private func detailMessagesChanged(_ messages: [MessageRecord], thread: ThreadID) {
        guard var current = detail, current.thread == thread else { return }
        let isFirstLoad = current.messages.isEmpty
        current.messages = messages
        current.isLoaded = true
        if isFirstLoad {
            current.initiallyUnread = Set(messages.filter { !$0.seen }.compactMap(\.id))
            expandedMessages = current.initiallyUnread
        }
        for id in messages.compactMap(\.id) where current.parsed[id] == nil {
            guard let body = bodies.cached(id) else { continue }
            current.parsed[id] = body.parsed
            current.thumbnails[id] = body.thumbnails
            current.documents[id] = body.document
        }
        detail = current
        loadBodies(for: messages, thread: thread)
        if isFirstLoad, !current.hasAllBodies { showPartiallySoon(thread) }

        if messages.contains(where: { !$0.seen }), markedReadThread != thread {
            markedReadThread = thread
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard selectedThreadID == thread, let current = detail?.messages else {
                    if markedReadThread == thread { markedReadThread = nil }
                    return
                }
                markThreadRead(thread, subject: current.first?.subject ?? "")
            }
        }
    }

    private func loadBodies(for messages: [MessageRecord], thread: ThreadID) {
        for message in messages {
            guard let id = message.id, detail?.parsed[id] == nil else { continue }
            Task {
                do {
                    let body = try await bodies.load(message)
                    guard detail?.thread == thread, detail?.parsed[id] == nil else { return }
                    detail?.thumbnails[id] = body.thumbnails
                    detail?.documents[id] = body.document
                    detail?.parsed[id] = body.parsed
                } catch {
                    guard detail?.thread == thread else { return }
                    detail?.errors[id] = error.localizedDescription
                }
            }
        }
    }

    /// Bodies on disk take a moment; only when they have to be downloaded is the page shown without them.
    private func showPartiallySoon(_ thread: ThreadID) {
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if detail?.thread == thread { detail?.showsPartially = true }
        }
    }

    /// Rendering embeds whole message bodies, so the result is reused until its inputs change.
    var renderedThread: ThreadRenderer.Output? {
        guard let detail, !detail.messages.isEmpty, detail.showsPartially || detail.hasAllBodies else { return nil }
        let key = renderKey(detail)
        if let renderCache, renderCache.key == key { return renderCache.output }
        let messages = detail.messages.map { record -> RenderableMessage in
            var shown = record
            if let id = record.id { shown.seen = !detail.initiallyUnread.contains(id) }
            return RenderableMessage(
                record: shown,
                parsed: record.id.flatMap { detail.parsed[$0] },
                document: record.id.flatMap { detail.documents[$0] },
                loadError: record.id.flatMap { detail.errors[$0] },
                thumbnails: record.id.flatMap { detail.thumbnails[$0] } ?? [:],
                folderTag: folderTag(for: record)
            )
        }
        let output = ThreadRenderer.render(
            subject: detail.subject,
            messages: messages,
            expanded: expandedMessages,
            loadImages: detail.loadImages,
            accountEmail: account(detail.thread.accountId)?.email ?? ""
        )
        renderCache = (key, output)
        return output
    }

    private func renderKey(_ detail: ThreadDetail) -> String {
        let messages = detail.messages.map { message -> String in
            let id = message.id ?? 0
            let state = detail.parsed[id] != nil ? "p" : detail.errors[id] != nil ? "e" : "-"
            return "\(id)\(state)\(message.snippet.count)\(folderTag(for: message) ?? "")"
        }
        return "\(detail.thread.threadKey)|\(detail.loadImages)|\(expandedMessages.sorted())|" + messages.joined(separator: ",")
    }

    /// Search shows mail from Trash and Spam too, so those messages say where they are.
    private func folderTag(for message: MessageRecord) -> String? {
        guard !viewedMailbox.kind.isTrashOrSpam, let accountFolders = folders[message.accountId] else { return nil }
        if message.folder == accountFolders.path(for: .trash) { return displayName(for: .trash) }
        if message.folder == accountFolders.path(for: .junk) { return displayName(for: .spam) }
        return nil
    }

    func toggleMessage(at index: Int) {
        guard let detail, detail.messages.indices.contains(index), let id = detail.messages[index].id else { return }
        if expandedMessages.contains(id) {
            expandedMessages.remove(id)
        } else {
            expandedMessages.insert(id)
        }
        reader.run(ThreadRenderer.toggleScript(index: index))
    }

    func focusMessage(offset: Int) {
        guard let detail, !detail.messages.isEmpty else { return }
        let current = detail.focusedIndex ?? 0
        let next = max(0, min(current + offset, detail.messages.count - 1))
        self.detail?.focusedIndex = next
        if let id = detail.messages[next].id { expandedMessages.insert(id) }
        focus = .reader
        reader.run(ThreadRenderer.focusScript(index: next))
    }

    // MARK: - Search

    /// Shows matches in local mail with every key; the servers are asked on ↩.
    func searchWhileTyping() {
        typingSearchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            clearSearch()
            return
        }
        let parsed = SearchQuery(query)
        // Half a folder name would match nothing.
        guard query != activeSearch, !parsed.isEmpty, filterToken?.prefix != "in:", let database else { return }
        typingSearchTask = Task {
            do {
                let ids = try await database.writer.read { db in try MailQueries.search(db, query: parsed) }
                guard !Task.isCancelled else { return }
                searchRun = UUID()
                isSearching = false
                showSearch(query, parsed, results: ids)
            } catch {
                if !Task.isCancelled { showError("Search failed: \(error.localizedDescription)") }
            }
        }
    }

    /// Searches all accounts and folders; `in:` narrows it to one mailbox, as in Gmail.
    func submitSearch() {
        typingSearchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let database else {
            clearSearch()
            return
        }
        let parsed = SearchQuery(query)
        searchSuggestions = []
        if query != activeSearch { showSearch(query, parsed, results: nil) }
        isSearching = true
        let run = UUID()
        searchRun = run

        let allEngines = Array(engines.values)
        Task {
            var ids = Set((try? await database.writer.read { db in try MailQueries.search(db, query: parsed) }) ?? [])
            guard searchRun == run else { return }
            searchResultIDs = Array(ids)
            observeThreads()

            await withTaskGroup(of: (String, Result<[Int64], Error>).self) { group in
                for engine in allEngines {
                    group.addTask {
                        do { return (engine.account.name, .success(try await engine.search(query))) } catch { return (engine.account.name, .failure(error)) }
                    }
                }
                for await (name, result) in group {
                    guard searchRun == run else { return }
                    switch result {
                    case .success(let found):
                        guard !ids.isSuperset(of: found) else { continue }
                        ids.formUnion(found)
                        searchResultIDs = Array(ids)
                        observeThreads()
                    case .failure(let error):
                        showError("Search failed for \(name): \(error.localizedDescription)")
                    }
                }
            }
            if searchRun == run { isSearching = false }
        }
    }

    private func showSearch(_ query: String, _ parsed: SearchQuery, results: [Int64]?) {
        showingScheduled = false
        showingAttachments = false
        searchScope = parsed.folders.last.map(mailbox(forSearchFolder:)) ?? Mailbox(kind: .everywhere)
        activeSearch = query
        searchResultIDs = results
        resetListPosition()
        observeThreads()
    }

    /// `in:sent` → Sent of every account; `in:Posao` → that label or folder wherever it exists.
    func mailbox(forSearchFolder value: String) -> Mailbox {
        if let standard = SearchQuery.standardMailbox(named: value) {
            return Mailbox(kind: standard ?? .everywhere)
        }
        for accountFolders in folders.values {
            if let folder = accountFolders.userLabels.first(where: { $0.name.caseInsensitiveCompare(value) == .orderedSame }) {
                return Mailbox(kind: .label(accountFolders.isGmail ? folder.name : folder.path))
            }
        }
        return Mailbox(kind: .label(value))
    }

    func clearSearch() {
        guard activeSearch != nil || !searchText.isEmpty else { return }
        clearSearchState()
        resetListPosition()
        observeThreads()
    }

    private func clearSearchState() {
        searchScope = Mailbox(kind: .everywhere)
        searchText = ""
        activeSearch = nil
        searchResultIDs = nil
        isSearching = false
        searchRun = UUID()
    }

    // MARK: - Messages to the user

    func showToast(_ text: String, undoable: Bool = false, isError: Bool = false) {
        toast = Toast(text: text, undoable: undoable, isError: isError)
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: isError ? 8_000_000_000 : 5_000_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    func showError(_ message: String) {
        showToast(message, isError: true)
    }
}
