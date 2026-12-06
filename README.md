# ClipPanel

Clipboard history for macOS, in the shape of Windows' Win+V. Press a shortcut, see the last things
you copied, pick one, and it goes back where you were typing.

A menu bar app: no Dock icon, no window until you ask for one. macOS 26 or later, Apple silicon or
Intel. No dependencies. It never goes online on its own: the only network use is the update check,
and only when you click it.

## Versus the clipboard history in Spotlight

Since macOS 26, Spotlight can keep a short clipboard history of its own, about eight hours of
recent copies, built in and free. If that covers you, you do not need this app.

ClipPanel is for when you want more than that:

- **Pins that survive restarts**, encrypted on disk with the key in your keychain.
- **A dedicated panel at your pointer**, keyboard-first: one shortcut, type to search, Return
  to paste, `⌘P` to pin, the Windows Win+V habit intact.
- **Your latest copies in the menu bar menu**, one click away, `⌘1` through `⌘9`.
- **History as long or short as you choose**: kept until you quit, expired on a schedule, cleared
  when the screen locks, or wiped instantly with a panic shortcut.
- **Control over what is recorded**: password managers' secret copies are never read, apps you
  exclude are never recorded, and an optional guard masks and expires anything that looks like a
  password or access token.
- **Images and files that paste back faithfully**, screenshots included.
- **Nothing you can't check**: it never goes online unless you click Check for Updates, and the
  whole source is here.

## Using it

| Action | Key |
|---|---|
| Open the clipboard | `⌃⌘V` (configurable) |
| Search | just start typing; `⌫` edits, `esc` clears |
| Move through entries | `↑` `↓` |
| Paste the selected entry | `Return` |
| Paste as plain text | `⌥Return` |
| Pin, so it survives Clear All and restarts | `⌘P` |
| Reveal or mask a guarded entry (only with Secret Guard on) | `⌘R` |
| Remove an entry | `Delete` |
| Close | `Escape` |

The shortcut is `⌃⌘V` rather than `⇧⌘V` because `⇧⌘V` is Paste and Match Style in most Mac apps, and
`⌥⌘V` is Move Item Here in Finder. Change it in Settings if you would rather have something else.

Click the menu bar icon for your latest copies (eight by default, adjustable or hideable in
Settings, General): pick one, or press `⌘1` through `⌘9` while the menu is open, and it pastes
just as it would from the panel. The same menu has Show All, pause capture, Clear All, Panic
Wipe, and Settings. The menu cannot be hidden from screenshots the way the panel is, so each
entry there shows a single short line. Panic Wipe (also `⌃⌥⌘⌫`, disableable) clears every unpinned entry
instantly. Optional protections in Settings, Privacy: expire the whole history on a schedule,
clear it when the screen locks, and require Touch ID or your password the first time the panel
opens after a lock.

## Permissions

Two, and the app tells you where it stands with both in Settings, Permissions.

### Images and screenshots

Images and screenshots are captured like anything else, with their own larger size limit (64 MB by
default) because a Retina screenshot dwarfs any sensible text limit. Redundant representations are
discarded first: a screenshot arrives as both PNG and TIFF, and only the PNG is kept, which is
typically a fiftieth of the size and re-pastes everywhere the TIFF would.

Two limits remain, both adjustable in Settings, General:

- **Per image**, 64 MB by default. Bigger than that and the copy is not recorded; your clipboard
  still holds it, so pasting normally works.
- **Total history**, 256 MB by default. Past that, the oldest unpinned entries are dropped first.
  The entry you just copied is never the one evicted, so a large screenshot cannot vanish the
  instant it arrives.

**Clipboard access (required).** macOS 26 asks before an app may read the clipboard. Choose Always
Allow, or there is nothing for ClipPanel to show you. If you refuse, the panel says so rather than
sitting there looking broken.

**Accessibility (optional).** With it, picking an entry pastes it into whatever you were typing in.
Without it, picking an entry puts it on your clipboard and you press `⌘V` yourself. Nothing else
changes. The menu bar menu says which mode you are in.

## What it does with your data

The honest version, because a clipboard manager is by nature a pile of sensitive data.

**What it guarantees, and how each one is checked:**

1. **Nothing you copy leaves your Mac, and the app never goes online by itself.** The app's own
   program contains no networking code: `Scripts/verify-release.sh` checks that no networking
   framework is linked, no networking symbol is imported, and no URL appears in it. The single
   exception is the updater, a short readable script inside the app (`update-fetch.sh`) that runs
   only when you click Check for Updates, downloads from this project's GitHub releases and nowhere
   else, and uploads nothing. The same script checks that GitHub is its only host. There is no
   automatic or background update check.
2. **Unpinned history never touches disk.** It lives in memory and dies with the process, which is
   why quitting or restarting clears it. A test saves a set of unpinned entries and asserts that no
   file exists afterwards.
3. **Pinned entries are encrypted.** AES-256-GCM, with the key in your login keychain marked
   this-device-only, so it is never synced to iCloud or carried to another machine in a backup. The
   file lives at `~/Library/Application Support/ClipPanel/pins.enc`, owner-readable only. A test
   asserts the written bytes do not contain the plaintext, and that a tampered file refuses to open
   rather than decrypting into rubbish.
   ClipPanel only goes near your keychain when pins exist: with nothing pinned it never opens it,
   and it never raises the keychain password dialog on its own. If saved pins need your approval
   (which happens after updating an unsigned build), they show as locked in the menu and you
   choose when to unlock them, or to start fresh.
4. **Copies your password manager marks as secret are never recorded, and never even read.** The
   decision is made from type identifiers alone, before any payload is fetched. Tests assert the
   payload read count is zero on that path. This cannot be switched off. Two independent guards
   also cover the race where the clipboard changes mid-read.
5. **Optional, off by default: copies that merely LOOK like passwords can be guarded.** Most real
   passwords arrive unmarked, from browsers, terminals, and chat. Turn on "Guard entries that look
   like passwords" in Settings, Privacy, and a detector recognises password shapes, access tokens
   (AWS, GitHub, Slack, and kin), JWTs, and private key blocks. Flagged entries still paste
   normally, but they are masked in the panel until revealed (`⌘R`), hidden from search, expire
   after five minutes unless pinned (or never, if you prefer), need confirmation to pin, and a
   minute after you paste one the clipboard is cleared if it still holds it, the way password
   managers clean up after themselves. Strict mode refuses to record them at all. It ships off
   because in daily use the masking and early expiry got in the way more often than they helped;
   with it off, a password copied from a browser is an ordinary entry like any other.
6. **Excluded apps are never recorded**, also without reading their payloads. Password managers ship
   in the list by default; terminals do not, because people copy from them constantly, but you can
   add them.
7. **Your clipboard content never appears in logs.** `Scripts/audit-logging.sh` fails the build if a
   log statement references a payload, a preview, or item text. Logs carry counts, sizes, and
   outcomes only.
8. **The panel is excluded from screen recording and screenshots**, so your history does not turn up
   in a screen share. Masked entries also cover the case screen exclusion cannot: a person looking
   at your screen.

**What it cannot do, stated plainly:**

- It cannot stop other apps from reading your clipboard. Any app you run can read the system
  clipboard; that is what a clipboard is. macOS 26's own clipboard prompts are your defence there,
  and ClipPanel adds nothing to that surface.
- Unless you turn Secret Guard on, a password you copy from anywhere other than a password manager
  is held like any other entry: visible in the panel and kept until it ages out of history. The
  guard is a heuristic even when on: it catches recognisable shapes, not every secret, and it
  sometimes guards something harmless, which costs a masked preview and a shorter life, never
  data loss. The exclusion list, strict mode, and the pause switch are the stronger tools.
- It cannot scrub its own memory. Swift strings and data cannot be reliably zeroed, so while an entry
  is in history it is in RAM. Lifetime is kept short (entries are dropped on delete, Clear All, and
  eviction), but no stronger claim is being made.
- It cannot protect an unlocked Mac from someone sitting at it. The optional clear-on-lock setting
  narrows that window.

Deliberately absent: cloud sync. That is a security decision, not a missing feature.

## Installing

Two ways, pick one.

**Build it yourself (recommended until releases are notarized).** Requires Xcode 26 or later.
Because the app is built on your own machine it carries no quarantine flag, so it launches without
any Gatekeeper ceremony, and you can read every line of what you just built.

```bash
git clone https://github.com/Baraa-hijazi/ClipPanel.git
cd ClipPanel
make install
```

**Download a release.** Grab the zip from the Releases page, unzip, and move `ClipPanel.app` to
Applications. Until releases are signed with a Developer ID, macOS will refuse the first launch
with "Apple could not verify". That is Gatekeeper doing its job on an unsigned download. If you
decide to trust it (the source is right here to check), the path is: attempt to open the app once,
then System Settings, Privacy and Security, scroll to the ClipPanel notice, Open Anyway, and
confirm. You only do this once. Notarized releases, which skip all of that, are planned.

The "Open ClipPanel at login" setting heals itself: if an update ever breaks the login
registration (a known consequence of unsigned builds), opening the app once repairs it.

First launch shows a short onboarding that walks through the two permissions (clipboard access,
and optionally Accessibility for automatic pasting).

## Building

Requires Xcode 26 or later.

```bash
xcodebuild -project ClipPanel.xcodeproj -scheme ClipPanel -configuration Debug build
```

Tests (110 cases, Swift Testing):

```bash
xcodebuild -project ClipPanel.xcodeproj -scheme ClipPanel -destination 'platform=macOS' test
```

The tests never touch the real clipboard or the real keychain: they drive fakes and injected keys, so
running them cannot disturb what you had copied or raise a permission prompt.

There is also a debug-only self test that drives the real app headlessly and checks 43 behaviours
(panel focus, sizing, keyboard model, permission consistency). It is compiled out of Release builds:

```bash
CLIPPANEL_SELFTEST=1 ./ClipPanel.app/Contents/MacOS/ClipPanel
```

Verification scripts:

```bash
Scripts/audit-logging.sh
Scripts/verify-release.sh /path/to/ClipPanel.app
```

## Updating

Click the menu bar icon and choose **Check for Updates...**. If a newer release exists, ClipPanel
downloads it from GitHub, verifies it, replaces itself, and reopens. Versions before 0.2.3 have no
update button and need one last manual install.

An update is installed only if all of this holds: the release's description is signed with the
developer's private key (the app carries the matching public key, so access to the GitHub account
alone is not enough to ship you code), the version is newer than yours (a signed older release is
refused, so you cannot be pushed back onto a version with a known flaw), the download matches the
signed SHA-256, and the unpacked app is this app at exactly that version. If any check fails,
nothing is installed and the app says which one.

Because releases are not yet signed with an Apple Developer ID, macOS treats each update as a new
app: you will be asked to allow Accessibility again, and saved pins show as locked until you unlock
them.

## Releasing

Build the release, then `Scripts/make-update-assets.sh <ClipPanel.app> <folder>` produces the zip,
`update.json`, and its signature; attach all three to the GitHub release. That script needs the
update-signing key (`Scripts/update-signing.swift`), which lives outside the repository. Keep a
backup of it: without it, installed copies can never be updated automatically again.


`Scripts/package-release.sh` builds, signs, notarizes, staples, and zips. It needs an Apple Developer
ID certificate in your keychain and a `notarytool` keychain profile, both of which are yours to set
up; the script never handles credentials itself. Run it with no arguments for the exact instructions.

## Design

`DESIGN.md` is the full design document: threat model, architecture, the macOS-specific constraints
that shaped it, and an implementation log recording what changed during the build and why.
