import PoscarCore
import SwiftUI

enum SidebarItem: Hashable {
    case mailbox(Mailbox)
    /// A collapsed account, or all accounts when nil.
    case scope(String?)
    case scheduled
    case attachments
}

/// All accounts (nil `account`) or one of them, as listed in the sidebar.
private struct Scope: Identifiable {
    var account: Account?
    var command: CommandID?

    var id: String? { account?.id }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarWidth") private var width = 240.0
    @State private var hoveredAccountID: String?

    private static let unifiedKinds: [MailboxKind] = [.inbox, .starred, .sent, .drafts, .archive]

    var body: some View {
        VStack(spacing: 0) {
            mailboxes
            footer
        }
        .background(Theme.sidebarTop)
    }

    /// In line with the action bar next to it.
    private var footer: some View {
        HStack(spacing: 6) {
            CommandButton(command: .compose, icon: "square.and.pencil")
            Spacer(minLength: 0)
            // A narrow sidebar has no room for the words.
            RefreshButton(showTitle: width >= 290)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 48)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
    }

    /// Only the focused scope lists its mailboxes; the others collapse to one line each.
    @ViewBuilder
    private var mailboxes: some View {
        let scopes = scopes
        let focusedIndex = scopes.firstIndex { isFocused($0) }
        List(selection: selection) {
            if let focusedIndex {
                collapsedSection(scopes[..<focusedIndex])
                expandedSection(scopes[focusedIndex])
                collapsedSection(scopes[(focusedIndex + 1)...])
            } else {
                collapsedSection(scopes[...])
            }

            Section {
                libraryRow("Attachments", icon: "paperclip", item: .attachments, command: .goAttachments, count: nil)
                if !model.scheduled.isEmpty {
                    libraryRow("Scheduled", icon: "clock", item: .scheduled, command: .goScheduled, count: model.scheduled.count)
                }
            } header: {
                sectionHeader("Library", color: nil, command: nil)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        // SwiftUI owns the List's scroller style and crashes if it is changed underneath, so the
        // sidebar simply has none; it still scrolls with the trackpad and wheel.
        .scrollIndicators(.never)
    }

    private var selection: Binding<SidebarItem?> {
        Binding {
            if model.showingScheduled { return .scheduled }
            if model.showingAttachments { return .attachments }
            return .mailbox(model.mailbox)
        } set: { item in
            switch item {
            case .mailbox(let mailbox): model.setMailbox(mailbox)
            case .scope(let accountId): model.focusScope(accountId)
            case .scheduled: model.showingScheduled = true
            case .attachments: model.showingAttachments = true
            case nil: break
            }
        }
    }

    private var scopes: [Scope] {
        let accounts = model.accounts.enumerated().map { index, account in
            Scope(account: account, command: accountCommand(index))
        }
        return model.accounts.count > 1 ? [Scope(account: nil, command: .goUnified)] + accounts : accounts
    }

    /// With a single account there is no "All Accounts", so that account is always the focused one.
    private func isFocused(_ scope: Scope) -> Bool {
        model.accounts.count == 1 || scope.id == model.mailbox.accountId
    }

    @ViewBuilder
    private func collapsedSection(_ scopes: ArraySlice<Scope>) -> some View {
        if !scopes.isEmpty {
            Section {
                ForEach(scopes) { scope in
                    collapsedRow(scope)
                }
            }
        }
    }

    private func expandedSection(_ scope: Scope) -> some View {
        Section {
            if let account = scope.account {
                ForEach(MailboxKind.standard, id: \.self) { kind in
                    row(Mailbox(accountId: account.id, kind: kind))
                }
                labels(for: account)
            } else {
                ForEach(Self.unifiedKinds, id: \.self) { kind in
                    row(Mailbox(kind: kind))
                }
            }
        } header: {
            sectionHeader(title(for: scope), color: scope.account?.color, command: scope.command, error: error(for: scope), account: scope.account)
        }
    }

    private func collapsedRow(_ scope: Scope) -> some View {
        Label {
            HStack(spacing: 6) {
                Text(title(for: scope))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let error = error(for: scope) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .help(error)
                }
                Spacer()
                if let account = scope.account {
                    unifiedToggle(account, hovered: hoveredAccountID == account.id)
                }
                countBadge(inboxCount(for: scope))
                KeyHint(sequence: scope.command.flatMap { model.keymap.primary(for: $0) })
            }
            .foregroundStyle(scope.account?.showsInUnified == false ? .secondary : .primary)
        } icon: {
            if let account = scope.account {
                Circle().fill(account.color).frame(width: 8, height: 8)
            } else {
                Image(systemName: "tray.2")
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredAccountID = scope.id
            } else if hoveredAccountID == scope.id {
                hoveredAccountID = nil
            }
        }
        .tag(SidebarItem.scope(scope.id))
    }

    /// Shows or hides an account in All Accounts. Hidden accounts keep the crossed eye visible;
    /// shown ones reveal the eye on hover, so the sidebar stays quiet.
    @ViewBuilder
    private func unifiedToggle(_ account: Account, hovered: Bool) -> some View {
        if model.accounts.count > 1 {
            let shown = account.showsInUnified
            Button {
                model.toggleUnified(account)
            } label: {
                Image(systemName: shown ? "eye" : "eye.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(shown && !hovered ? 0 : 1)
            .help(shown ? "Hide from All Accounts" : "Show in All Accounts")
            .accessibilityLabel(shown ? "Hide \(account.email) from All Accounts" : "Show \(account.email) in All Accounts")
        }
    }

    /// Inbox conversations, on a blue pill while any of them is unread.
    @ViewBuilder
    private func countBadge(_ count: InboxCount) -> some View {
        if count.total > 0 {
            Text("\(count.total)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(count.unread > 0 ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(count.unread > 0 ? AnyShapeStyle(Theme.unread) : AnyShapeStyle(.quaternary)))
                .help(count.unread > 0 ? "\(count.unread) unread" : "All read")
        }
    }

    private func inboxCount(for scope: Scope) -> InboxCount {
        if let id = scope.id { return model.inboxCounts[id] ?? InboxCount() }
        return model.unifiedAccounts.reduce(InboxCount()) { $0 + (model.inboxCounts[$1.id] ?? InboxCount()) }
    }

    private func title(for scope: Scope) -> String {
        scope.account.map(label(for:)) ?? "All Accounts"
    }

    private func error(for scope: Scope) -> String? {
        scope.id.flatMap { model.accountErrors[$0] }
    }

    private func row(_ mailbox: Mailbox) -> some View {
        let unread = mailbox.kind == .inbox ? inboxCount(for: Scope(account: model.accounts.first { $0.id == mailbox.accountId })).unread : 0
        return Label {
            HStack {
                Text(mailbox.kind.title)
                Spacer()
                if unread > 0 {
                    Text("\(unread)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.unread))
                }
                if let command = goCommand(mailbox.kind) {
                    KeyHint(sequence: model.keymap.primary(for: command))
                }
            }
        } icon: {
            Image(systemName: mailbox.kind.systemImage)
        }
        .tag(SidebarItem.mailbox(mailbox))
    }

    private func libraryRow(_ title: String, icon: String, item: SidebarItem, command: CommandID, count: Int?) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                if let count { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
                KeyHint(sequence: model.keymap.primary(for: command))
            }
        } icon: {
            Image(systemName: icon)
        }
        .tag(item)
    }

    @ViewBuilder
    private func labels(for account: Account) -> some View {
        let labels = model.folders[account.id]?.userLabels ?? []
        if !labels.isEmpty {
            DisclosureGroup("Labels") {
                ForEach(labels, id: \.path) { folder in
                    let key = account.isGmail ? folder.name : folder.path
                    Label(folder.name, systemImage: account.isGmail ? "tag" : "folder")
                        .tag(SidebarItem.mailbox(Mailbox(accountId: account.id, kind: .label(key))))
                }
            }
        }
    }

    private func sectionHeader(_ title: String, color: Color?, command: CommandID?, error: String? = nil, account: Account? = nil) -> some View {
        HStack(spacing: 6) {
            if let color {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(title)
            if let error {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                    .help(error)
            }
            Spacer()
            if let account {
                unifiedToggle(account, hovered: hoveredAccountID == account.id)
            }
            if let command {
                KeyHint(sequence: model.keymap.primary(for: command))
            }
        }
        // Section headers span the full sidebar width; line the hints up with the rows' hints.
        .padding(.trailing, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            guard let account else { return }
            if hovering {
                hoveredAccountID = account.id
            } else if hoveredAccountID == account.id {
                hoveredAccountID = nil
            }
        }
    }

    /// Accounts often share the owner's name; then the address tells them apart.
    private func label(for account: Account) -> String {
        model.accounts.filter { $0.name == account.name }.count > 1 ? account.email : account.name
    }

    private func accountCommand(_ index: Int) -> CommandID? {
        CommandID.allCases.first { $0.accountIndex == index }
    }

    private func goCommand(_ kind: MailboxKind) -> CommandID? {
        switch kind {
        case .inbox: .goInbox
        case .starred: .goStarred
        case .sent: .goSent
        case .drafts: .goDrafts
        case .archive: .goAllMail
        case .spam: .goSpam
        case .trash: .goTrash
        case .label, .everywhere: nil
        }
    }
}
