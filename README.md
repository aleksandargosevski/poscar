<p align="center">
  <img src="Resources/AppIconSource.png" width="160" alt="Pošćar icon: Žuća the postman">
</p>

<h1 align="center">Pošćar</h1>

A fast, keyboard-first mail app for macOS. On disk, in Homebrew and in paths it is plain `Poscar`. Gmail shortcuts by default, and every button shows its
shortcut, Raycast style. Works with Gmail and any IMAP server, with all accounts in one inbox.
No calendar, no contacts app, no AI: mail only.

- Vim-flavoured Gmail shortcuts out of the box (`j`/`k`, `h`/`l`, `gg`/`G`, `dd`, `e`, `r`, `c`,
  `/`, `g i`, …), with plain Gmail and Superhuman presets, and every shortcut can be changed.
- `⌘K` opens Raycast-style actions for the selected conversation, and `⌘P` a palette with every
  command, label and account.
- A unified inbox with conversations (threads), as in Gmail.
- Undo (`z`) for any action, plus undo send and send later.
- Markdown when writing: you type plain text, and it is sent as plain text plus HTML.
- Remote images are blocked until you press `i`.
- New mail arrives instantly through IMAP IDLE, with notifications and a Dock badge.
- A local cache with headers of all mail and bodies of the last 90 days, so lists open instantly.

## Install

Requires macOS 15+ on Apple silicon.

```sh
brew tap aleksandargosevski/tap
brew install poscar
ln -sfn "$(brew --prefix)/opt/poscar/Poscar.app" /Applications/Poscar.app
```

The link makes Poscar visible to Spotlight, Raycast and the Dock, and keeps pointing at the newest
version after `brew upgrade`.

### The Swift version

Up to 0.2 Poscar was written in Swift; since 0.3 it is written in [Blood](https://github.com/anomalyco/blood).
Both use the same accounts, mail, passwords and shortcuts, so you can go back and forth. Quit Poscar
first, then:

```sh
brew install aleksandargosevski/tap/poscar@0.2
ln -sfn "$(brew --prefix)/opt/poscar@0.2/Poscar.app" /Applications/Poscar.app   # Swift, also on macOS 14
ln -sfn "$(brew --prefix)/opt/poscar/Poscar.app" /Applications/Poscar.app       # Blood again
```

Any other version is in the [releases](https://github.com/aleksandargosevski/poscar/releases) as a zip.

## Accounts

**Gmail / Google Workspace**: click **Sign in with Google**, pick the account in the browser and
allow access. Poscar stores only an OAuth refresh token in the keychain and logs in to IMAP and SMTP
with short-lived access tokens (XOAUTH2). An [App Password](https://myaccount.google.com/apppasswords)
still works as an alternative. Poscar uses Gmail's IMAP extensions for labels, threads and Gmail
search syntax (`from:ana has:attachment`).

Google sign-in needs an OAuth client of type "Desktop app" in Google Cloud, with the Gmail API
enabled and the consent screen published ("In production"; it may stay unverified for up to 100
users). Its ID and secret are written into the app's Info.plist at build time: locally from
`scripts/google-client.env` (git-ignored), in CI from repository secrets. They are kept out of the
repository because GitHub reports Google secrets it finds, and Google then disables the client.

```sh
# scripts/google-client.env
POSCAR_GOOGLE_CLIENT_ID=….apps.googleusercontent.com
POSCAR_GOOGLE_CLIENT_SECRET=GOCSPX-…
```

**iCloud, Fastmail** and other providers also use an app-specific password. **Other IMAP** servers
need IMAP over TLS (port 993) and SMTP with TLS (465) or STARTTLS (587).

Passwords are stored in the macOS keychain. Settings live in
`~/Library/Application Support/Poscar/accounts.json`, and the mail cache in `mail.sqlite` next to it.

## Shortcuts

Press `?` in the app for the full list, or `⌘P` to search commands. The defaults (Vim preset):

| | |
|---|---|
| `j` / `k` | next / previous conversation |
| `o`, `l` or `↩` / `u` or `h` | open conversation / back to list |
| `g g` / `G` | first / last conversation |
| `n` / `p` | next / previous message in a conversation |
| `e` / `#` or `d d` / `!` | archive / delete / spam |
| `s`, `⇧I`, `⇧U` | star, mark read, mark unread |
| `x`, `* a`, `* n` | select, select all, deselect |
| `⇧L` / `v` / `y` | label / move to / remove the current label |
| `z` | undo |
| `c` / `r` / `a` / `f` | compose / reply / reply all / forward |
| `g i`, `g s`, `g t`, `g d`, `g a` | inbox, starred, sent, drafts, all mail |
| `g l`, `g o` | go to label, scheduled messages |
| `⌘0`, `⌘1`…`⌘5` | all accounts, one account |
| `/` or `⌘F` | search all accounts and folders; `from:`, `to:` and `in:` (e.g. `in:sent`, `in:trash`, a label) complete as you type |
| `g f` | attachments of all accounts, with previews, filterable by type and account |
| `⌘K`, `⌘P`, `?` | actions for the selection, all commands, shortcut list |
| `⌘R`, `⌘S` | check for mail, toggle the sidebar |
| `i`, `⇧O` | load images, open attachments |
| `space` / `⇧space`, `⌃d` / `⌃u` | scroll the open conversation down / up |
| `⌘↩`, `⌘⇧↩`, `⌘⇧A` | send, send later, attach (in the composer) |
| `⌘⇧P` | switch between writing and a preview of the message as it will be sent |

`⌃⌥M` shows or hides Poscar from any app. Change it in **Settings → General**, where Poscar can
also leave the Dock and live only in the menu bar with its unread count.

Shortcuts work on any keyboard layout, Cyrillic included: keys are matched by position when the
layout does not produce Latin letters.

Change shortcuts in **Settings → Shortcuts**: click a shortcut and press the new keys (sequences
like `g` then `i` work). Changes are saved to `~/.config/poscar/keybindings.json`, which can be kept
in dotfiles:

```json
{
  "preset": "gmail",
  "bindings": {
    "archive": ["e", "y"],
    "goInbox": ["g i"],
    "commandPalette": ["cmd+k", "cmd+p"]
  }
}
```

Only overrides are stored; everything else comes from the preset (`gmail`, `superhuman` or `vim`).
Keys are written as `e`, `#`, `I` (shift is implied by the character), `cmd+shift+a`, `enter`,
`esc`, `space`, `up`, and sequences are separated by spaces.

## Privacy

Poscar runs entirely on your Mac. It talks only to your mail servers (for Gmail, Google's IMAP,
SMTP and sign-in endpoints) and never sends your mail, contacts or usage data anywhere else.

- Mail is cached in a local database in `~/Library/Application Support/Poscar`.
- Passwords and Google sign-in tokens are stored in the macOS keychain.
- With Google sign-in, Poscar requests access to Gmail (`https://mail.google.com/`) to read,
  organise and send your mail over IMAP and SMTP, and your email address and name to set up the
  account. This data is used only inside the app and is not shared with anyone.
- Remote images in messages are blocked until you load them, so senders can't track opens.
- Removing an account deletes its local mail and keychain items. Revoke Google access any time at
  [myaccount.google.com/permissions](https://myaccount.google.com/permissions).

## Troubleshooting

Poscar keeps running when its window is closed, so new mail and notifications keep arriving; click
the Dock icon, the menu bar item or the global shortcut to bring it back, and quit with `⌘Q`.
Crash reports are in `~/Library/Logs/DiagnosticReports`.

## Known limits

- Drafts are not saved: closing the composer asks to discard.
- Send later and undo send run inside Poscar. A scheduled message is sent while the app is running,
  or the next time it starts.
- IMAP needs TLS on connect (port 993). STARTTLS is supported for SMTP only.

## Install from source

Requires the Xcode Command Line Tools and Blood 0.0.22.

```sh
./scripts/create-cert.sh                # once: self-signed "Poscar Dev" signing certificate
(cd blood && blood pkg fetch)           # once: the libraries
./scripts/build-blood.sh --release      # builds build/Poscar.app
```

Every build is signed with the same certificate, so the keychain keeps trusting Poscar with saved
passwords across rebuilds.

## Development

The app is in `blood/`. A development build is called Poscar Blood and has its own mail and passwords,
so it can run next to the installed app:

```sh
./scripts/build-blood.sh --seed --run   # copy the installed app's accounts and mail, build and start
./scripts/build-blood.sh --run          # later builds keep that copy
cd blood && blood test                  # run tests
blood/tools/imap_server.py 1143         # a server with made-up mail, for trying things out
```

All message metadata is kept in memory (`store/index.blood`), so lists never wait for SQLite. Each
account has one thread and one connection (`sync/worker.blood`), and the next conversations are
rendered ahead in web views behind the window (`native/poscar_web.m`).

Messages to send wait in the `outbox` table for a thread of their own (`sync/sender.blood`). Compose
windows are drawn in Blood, with a native text editor laid over them (`native/poscar_compose.m`).

Closing the window leaves the app running in the menu bar (`native/poscar_system.m`), which also has
notifications and the global shortcut. That one stays with the installed app while both run.

Accounts are added, changed and removed while the app runs: threads look theirs up in a shared roster
(`sync/roster.blood`). Passwords and Google sign-ins share one keychain item with the Swift version. A
development build only reads that one and writes its own.

Two tools check the app without opening a window: `tools/pictures.blood` draws its screens into files
and `tools/rehearsal.blood` presses keys against `tools/imap_server.py`.

`bench/run.py` times both versions on copies of the same mail, without windows or network, and checks
that they give the same answers. `Sources/` is kept for that; the Swift version lives on the branch
`main`.

## Releasing

Tags from `v0.3.0` on are made on the branch `blood-rewrite` and update `poscar`. Tags `v0.2.*` are made
on `main` and update `poscar@0.2`, the Swift version.

Pushing a tag like `v1.2.3` runs `.github/workflows/release.yml`, which tests, builds and signs the
app, publishes `Poscar-1.2.3.zip` as a GitHub release and updates `poscar.rb` in
[aleksandargosevski/homebrew-tap](https://github.com/aleksandargosevski/homebrew-tap).

Required repository secrets:

| Secret | Value |
|---|---|
| `POSCAR_CERT_P12_BASE64` | `base64 -i poscar-dev.p12` of the "Poscar Dev" certificate exported from Keychain Access |
| `POSCAR_CERT_PASSWORD` | password chosen when exporting the `.p12` |
| `HOMEBREW_TAP_TOKEN` | fine-grained token with Contents: read and write on the tap repository |
| `POSCAR_GOOGLE_CLIENT_ID` | OAuth client ID for Google sign-in |
| `POSCAR_GOOGLE_CLIENT_SECRET` | OAuth client secret for Google sign-in |

Releases must always be signed with the same certificate. A new certificate makes the keychain ask
again for access to every saved password.
