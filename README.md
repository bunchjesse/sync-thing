# SyncThing

A menu bar app that keeps chosen folders and files the same on every Mac
signed in to your Apple Account. Pick a folder (or a single file such as
`~/.zshrc`) on any Mac and it appears, and stays current, at the same place
on all of them.

There's no server and no setup beyond iCloud Keychain. Macs find each other
on the local network with Bonjour, and can optionally meet through a
[rendezvous relay](https://github.com/bunchjesse/rendezvous-relay) when
they're on different networks.

The menu bar icon's menu says how many of your other Macs it reaches and lists
the ten most recently changed synced files; click one to open it, or hold
Option to show it in Finder. **Open SyncThing** opens the window where you add
and remove folders and files, see your Macs, switch syncing on or off for
this Mac and each of the others, and set the relay and Open at Login.

## How it works

- **Discovery and trust** come from
  [device-tunnel](https://github.com/bunchjesse/device-tunnel). Each Mac has
  an Ed25519 identity and publishes a record in an iCloud Keychain synced
  registry. Every Mac in that registry — that is, signed in to the same
  Apple Account — is in a circle of trust and syncs with every other one,
  both ways, with no pairing step. Each Mac has a sync switch, on by
  default, in the window's Macs section: **Sync this Mac** sits with the
  relay, and each other Mac's row in the group below has its own. Any Mac can flip any Mac's switch, and the switch applies on every
  Mac once iCloud Keychain delivers it; a Mac switched off syncs with none.
  For a Mac you sold or no longer use, choose **Remove from List…**: its
  record leaves the registry, which shuts it out of every Mac. If it's still
  signed in it appears again, with its switch as it was. A Mac that's lost
  still holds your iCloud Keychain, so it could switch itself back on; remove
  it from your Apple Account to keep it out for good.
- **Outsiders can't get in.** A Mac answers only devices that prove they hold
  the account's records at its access gate; every tunnel is SSH with both
  ends authenticated by their Ed25519 keys, which the registry pins, so a
  relay or anyone else on the path sees only ciphertext and can't pose as
  either Mac.
- **Transport**: each Mac runs a small HTTP server on `127.0.0.1` (Hummingbird).
  Other Macs reach it only through an SSH tunnel, with a bearer token issued
  per Mac when its tunnel is admitted.
- **Syncing is pull-based.** Each Mac pulls from every connected Mac when it
  connects, when that Mac says it changed (`POST /v1/changed`), and every
  minute. A pull asks only for what changed since the last one; a Mac that
  relaunched sends its whole index once. Changes on disk are picked up with
  FSEvents for folders and kqueue watchers for single files, plus a full rescan
  at launch, on wake, and every ten minutes.
- **Conflicts** are decided by what each Mac had seen, not by clocks. Every
  file's version is a version vector: a counter per Mac that changed it. An
  edit made after seeing another Mac's replaces it, whatever the modification
  times say. Only edits made on two Macs before either saw the other's
  conflict; then the later change wins everywhere, an edit always beats a
  concurrent deletion, and ties break the same way on every Mac. Only the
  Mac whose copy lost does anything: its copy goes to its Trash, where it
  can be put back. Change times are capped at the scan's time, so a file
  stamped in the future can't win every conflict, and times and counters
  more than a week ahead of this Mac's clock are ignored. A file whose
  contents already match the winner is adopted without a download; one that
  was only touched keeps its version.
- **Deletions** are a Mac's change like any other, so one made after seeing
  an edit wins, and the edit goes to the Trash. Deleted files go to the Trash
  (or are removed outright on a volume without one); a folder is removed only
  once it's empty, and one holding files outranks a peer that replaced it
  with a file. Deletions are remembered as tombstones for about fifteen
  months; a Mac away longer than that may bring a deleted file back.
- **A Mac joining** pulls the item list from each Mac it connects to and
  creates any missing folder. An item that reaches a copy this Mac already
  had — restored, cloned, or copied, so its modification times can't be
  trusted — is held: it isn't pulled into or served, and the window asks once,
  for every such item, whether to use the other Macs' copies or this Mac's.
  The losing side's differing files go to its Trash. A copy with nothing the
  others lack syncs without asking. A folder added on two Macs separately,
  before they met, isn't held: both copies are SyncThing's, and their files
  conflict like any concurrent edits. A pull that's interrupted resumes where
  it left off. Other Macs notice a new one when it first tells them it
  changed, or within 15 minutes, when they re-read the registry.
- **Safety**: an item whose folder is missing on a Mac — an unmounted drive —
  or whose single file became a folder or a link pauses there instead of
  deleting the files everywhere, and a folder or file that can't be read keeps
  its records rather than looking deleted. A file changed on this Mac since
  its last scan is never overwritten by a pull. Pulls never write, and the
  server never reads, through a symbolic link inside an item; a file or
  folder replaced by a link keeps its records. Two names that differ only in
  case can't both live on a case-insensitive disk, so the second one is
  reported as failed rather than overwriting the first. A peer's token is
  revoked when its tunnel closes, which ends any pull in progress.
- **The list of items syncs too.** Adding or removing an item on one Mac does so
  on all of them; removing one leaves its files in place. A Mac ignores an
  item from a peer that it wouldn't accept from its own user, such as one
  overlapping an item it already syncs, or one it would name differently
  (another case, or a path through a link).

Paths in the home folder are portable (`~/Documents/Notes`), so Macs with
different user names agree. Symbolic links, permissions, and extended
attributes don't sync, nor do `.DS_Store` and the other bookkeeping files
Finder and Spotlight keep in folders.

## Layout

| Path | What |
|------|------|
| `SyncThing/` | The app: the menu bar menu (`StatusMenu`), the window (`SyncWindow`), updates (`Updater`, with Sparkle), the icons (`AppIcon.icon`, and `AppIconDebug.icon` for Debug), and per-build configuration |
| `Packages/SyncKit/` | Everything else: scanner, engine, store, HTTP server and client, watcher, and `SyncController` |

## Building

Open `SyncThing.xcodeproj` and run the **SyncThing** scheme. The app isn't
sandboxed, so it can sync any path; macOS asks for access to Documents,
Desktop, and similar folders the first time it touches them.

Run the SyncKit tests with:

```sh
swift test --package-path Packages/SyncKit
```

### Releases and updates

Building and publishing are separate steps (the `release` skill in
`.symphony/skills/release/` walks through both):

- `scripts/release.sh` builds a notarized Developer ID release into
  `~/Downloads/SyncThing-<version>/` and tags the commit `v<version>`.
  Nothing leaves the Mac.
- `scripts/publish.sh <version>` ships it: it signs the zip, adds it to
  `appcast.xml` with Sparkle's `generate_appcast`, pushes, and creates the
  GitHub release with both files.

Release builds update themselves with [Sparkle](https://sparkle-project.org)
from `https://github.com/bunchjesse/sync-thing/releases/latest/download/appcast.xml`,
checking once a day; the menu offers an update a check found, and the window
has the automatic-check setting. Sparkle orders builds by
`CURRENT_PROJECT_VERSION`, so every release raises it. Updates are signed
with an EdDSA key whose public half is `SUPublicEDKey` in `Info.plist`; the
private half is `~/Documents/SigningKeys/SyncThing/sparkle-private-key.txt`,
outside the repository and the Keychain. Keep a backup of it: without it no
installed copy accepts another update.

### Debug builds

Debug builds are a separate app, `SyncThingDebug.app` (`dev.bunch.SyncThingDebug`),
with an orange icon bearing a bug and a ladybug beside the menu bar arrows
(which fill rather than spin while syncing), so it can run next to the copy
in daily use. They never update themselves. They also form a separate sync
network: different defaults domain and Keychain access group, Keychain items,
Bonjour type (`_sync-thing-dbg._tcp` vs `_sync-thing._tcp`), protocol name, and
relay namespace (`dev.bunch.SyncThing.debug` vs `dev.bunch.SyncThing`).

Debug builds read two environment variables, so two copies can sync with each
other on one Mac:

```sh
APP=path/to/Debug/SyncThingDebug.app
open -n --env SYNCTHING_INSTANCE=a --env SYNCTHING_HOME=/tmp/a "$APP"
open -n --env SYNCTHING_INSTANCE=b --env SYNCTHING_HOME=/tmp/b "$APP"
```

### Relay

The relay is off by default. To use one, enter its `host[:port]` in the
SyncThing window's Macs section.
The relay must allow the build's namespace — for the deployment in
`personal-site`, add `dev.bunch.SyncThing` and `dev.bunch.SyncThing.debug` to
`RELAY_ALLOWED_NAMESPACES`.
