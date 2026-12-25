import AppKit
import PoscarCore

extension AppModel {
    func perform(_ command: CommandID) {
        switch command {
        // Inside a conversation j/k move between its messages, like n/p.
        case .nextThread: focus == .reader ? focusMessage(offset: 1) : moveSelection(by: 1)
        case .previousThread: focus == .reader ? focusMessage(offset: -1) : moveSelection(by: -1)
        case .firstThread: focus == .reader ? scrollReader(pages: -Self.wholePage) : select(index: 0)
        case .lastThread: focus == .reader ? scrollReader(pages: Self.wholePage) : select(index: threads.count - 1)
        case .openThread: openSelectedThread()
        case .backToList: closeThread()
        case .nextMessage: focusMessage(offset: 1)
        case .previousMessage: focusMessage(offset: -1)
        case .scrollDown: scrollPage(1)
        case .scrollUp: scrollPage(-1)

        case .archive: apply(.archive)
        case .trash: apply(.trash)
        case .spam: apply(mailbox.kind == .spam ? .notSpam : .spam)
        case .toggleStar: apply(targetsAreStarred ? .unstar : .star)
        case .markRead: apply(.markRead)
        case .markUnread: apply(.markUnread)
        case .moveToInbox: apply(.moveToInbox)
        case .toggleSelection: toggleChecked()
        case .selectAll: checked = Set(threads.map(\.id))
        case .deselectAll: checked = []
        case .label: openLabelPicker(.add)
        case .moveTo: openLabelPicker(.move)
        case .removeLabel:
            if case .label(let name) = mailbox.kind {
                apply(.removeLabel(name))
            } else {
                showToast("Open a label to remove it from conversations")
            }
        case .undo: undo()
        case .loadImages:
            detail?.loadImages = true
        case .openAttachments: openAllAttachments()

        case .compose: composers.openNew()
        case .reply: replyToFocused(.reply)
        case .replyAll: replyToFocused(.replyAll)
        case .forward: replyToFocused(.forward)

        case .goInbox: go(.inbox)
        case .goStarred: go(.starred)
        case .goSent: go(.sent)
        case .goDrafts: go(.drafts)
        case .goAllMail: go(.archive)
        case .goSpam: go(.spam)
        case .goTrash: go(.trash)
        case .goLabel: openLabelPicker(.go)
        case .goScheduled:
            showingScheduled = true
        case .goAttachments:
            showingAttachments = true
        case .goUnified:
            focusScope(nil)
        case .goAccount1, .goAccount2, .goAccount3, .goAccount4, .goAccount5, .goAccount6, .goAccount7, .goAccount8, .goAccount9:
            guard let index = command.accountIndex, accounts.indices.contains(index) else {
                showToast("There is no account \((command.accountIndex ?? 0) + 1)")
                return
            }
            focusScope(accounts[index].id)

        case .search:
            showingScheduled = false
            searchFocusRequest += 1
        case .toggleSidebar:
            sidebarVisible.toggle()
        case .commandPalette: togglePalette(.commands)
        case .showActions: togglePalette(.actions)
        case .showShortcuts: overlay = overlay == .shortcuts ? nil : .shortcuts
        case .refresh: refresh()
        case .escape: escape()

        case .send, .sendLater, .attachFile, .toggleCcBcc, .togglePreview, .discardDraft, .closeComposer:
            break
        }
    }

    /// Switches to an account, or to all accounts when nil, staying in the same kind of mailbox.
    func focusScope(_ accountId: String?) {
        setMailbox(Mailbox(accountId: accountId, kind: mailbox.kind.isLabel ? .inbox : mailbox.kind))
    }

    private func go(_ kind: MailboxKind) {
        setMailbox(Mailbox(accountId: mailbox.accountId, kind: kind))
    }

    /// More screens than any conversation has.
    private static let wholePage = 10_000.0

    private func scrollReader(pages: Double) {
        reader.run(ThreadRenderer.scrollScript(pages: pages))
    }

    /// A screen down or up: the open conversation, or the selection among files or conversations.
    private func scrollPage(_ step: Int) {
        guard !showingScheduled else { return }
        let height = mainWindow?.contentLayoutRect.height ?? 0
        if showingAttachments {
            moveAttachmentSelection(by: step * max(1, attachmentColumns) * max(1, Int((height - 156) / 206)))
        } else if focus == .reader {
            scrollReader(pages: Double(step))
        } else {
            moveSelection(by: step * max(1, Int((height - 108) / 54) - 1))
        }
    }

    private func moveSelection(by offset: Int) {
        guard let index = selectedIndex else {
            select(index: 0)
            return
        }
        select(index: index + offset)
    }

    private func toggleChecked() {
        guard let selectedThreadID else { return }
        if checked.contains(selectedThreadID) {
            checked.remove(selectedThreadID)
        } else {
            checked.insert(selectedThreadID)
        }
    }

    private func escape() {
        if overlay != nil {
            overlay = nil
        } else if showingScheduled || showingAttachments {
            showingScheduled = false
            showingAttachments = false
        } else if focus == .reader {
            closeThread()
        } else if activeSearch != nil {
            clearSearch()
        } else if !checked.isEmpty {
            checked = []
        }
    }

    /// Gmail mailboxes are keyed by label name, IMAP ones by folder path; this returns what to show.
    func displayName(for kind: MailboxKind) -> String {
        guard case .label(let key) = kind else { return kind.title }
        for accountFolders in folders.values where !accountFolders.isGmail {
            if let folder = accountFolders.folders.first(where: { $0.path == key }) { return folder.name }
        }
        return key
    }

    // MARK: - Mail actions

    var targetThreads: [ThreadSummary] {
        if !checked.isEmpty { return threads.filter { checked.contains($0.id) } }
        return threads.filter { $0.id == selectedThreadID }
    }

    private var targetsAreStarred: Bool {
        let targets = targetThreads
        return !targets.isEmpty && targets.allSatisfy(\.isFlagged)
    }

    func apply(_ action: MailAction) {
        let targets = targetThreads
        guard !targets.isEmpty else { return }
        let removes = action.removesThread(from: mailbox.kind) && !showingScheduled

        if removes {
            // Leaving a conversation that just went away returns to its folder's list, not the next thread.
            if focus == .reader { closeThread() }
            selectNeighbor(excluding: Set(targets.map(\.id)))
        }
        checked = []

        let id = UUID()
        let viewed = viewedMailbox
        let subjects = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.latest.subject) })
        let write = actions.enqueue(action, id: id, subjects: subjects, mailbox: mailbox.kind, viewed: viewed.kind)
        undoStack.append(.action(id, threads: targets, mailbox: viewed))
        let suffix = targets.count > 1 ? " · \(targets.count) conversations" : ""
        showToast(action.pastTense + suffix, undoable: true)
        Task {
            do {
                if try await show(ThreadEdit(action, on: Set(subjects.keys), in: viewed), until: write) { return }
                showToast("Nothing to change")
            } catch {
                showError("\(action.failureText(subjects: Array(subjects.values))): \(error.localizedDescription)")
            }
            undoStack.removeAll { entry in
                if case .action(id, _, _) = entry { return true }
                return false
            }
        }
    }

    /// Marks a thread read right away; reading is not something to undo.
    func markThreadRead(_ thread: ThreadID, subject: String) {
        let viewed = viewedMailbox
        let write = actions.enqueue(
            .markRead, id: UUID(), subjects: [thread: subject], mailbox: mailbox.kind, viewed: viewed.kind, delay: 0
        )
        Task {
            do {
                _ = try await show(ThreadEdit(.markRead, on: [thread], in: viewed), until: write)
            } catch {
                showError("Could not mark as read: \(error.localizedDescription)")
            }
        }
    }

    private func selectNeighbor(excluding removed: Set<ThreadID>) {
        guard let current = selectedIndex ?? threads.firstIndex(where: { removed.contains($0.id) }) else { return }
        let after = threads[current...].first { !removed.contains($0.id) }
        let before = threads[..<current].last { !removed.contains($0.id) }
        if let next = after ?? before {
            selectedThreadID = next.id
            listScrollTarget = next.id
        } else {
            selectedThreadID = nil
        }
    }

    func undo() {
        guard let entry = undoStack.popLast() else {
            showToast("Nothing to undo")
            return
        }
        switch entry {
        case .action(let id, let threads, let mailbox):
            let write = actions.undo(id)
            Task {
                do {
                    let undone = try await show(ThreadEdit(restoring: threads, in: mailbox), until: write)
                    showToast(undone ? "Undone" : "Too late to undo")
                } catch {
                    showError("Undo failed: \(error.localizedDescription)")
                }
            }
        case .send(let outboxID):
            cancelSend(outboxID)
        }
    }

    // MARK: - Compose

    private func replyToFocused(_ mode: ReplyMode) {
        guard let detail, let message = detail.focusedMessage, let account = account(message.accountId) else {
            showToast("Select a conversation first")
            return
        }
        let parsed = message.id.flatMap { detail.parsed[$0] }
        composers.openReply(mode, to: message, parsed: parsed, account: account)
    }

    /// Opens a draft from `mailto:a@b.com?subject=Hi&cc=c@d.com&body=Text`.
    func composeTo(_ url: URL) {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        let to = [components?.path, value("to")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        composers.openNew(to: to, cc: value("cc") ?? "", subject: value("subject") ?? "", body: value("body") ?? "")
    }

    // MARK: - Attachments

    func openAttachment(messageRowId: Int64, attachmentId: Int) {
        guard let attachment = detail?.parsed[messageRowId]?.attachments.first(where: { $0.id == attachmentId }) else { return }
        open(attachment)
    }

    func saveAttachment(messageRowId: Int64, attachmentId: Int) {
        guard let attachment = detail?.parsed[messageRowId]?.attachments.first(where: { $0.id == attachmentId }) else { return }
        saveToDownloads(attachment)
    }

    private func openAllAttachments() {
        guard let detail, let message = detail.focusedMessage, let id = message.id,
              let attachments = detail.parsed[id]?.visibleAttachments, !attachments.isEmpty else {
            showToast("No attachments")
            return
        }
        attachments.forEach(open)
    }

    func open(_ attachment: MailAttachment) {
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Poscar/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = attachment.filename.replacingOccurrences(of: "/", with: "-")
            let url = directory.appendingPathComponent(name.isEmpty ? "attachment" : name)
            try attachment.data.write(to: url)
            NSWorkspace.shared.open(url)
        } catch {
            showError("Could not open \(attachment.filename): \(error.localizedDescription)")
        }
    }
}

extension MailboxKind {
    var isLabel: Bool {
        if case .label = self { return true }
        return false
    }
}
