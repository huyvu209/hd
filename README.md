# Worse Query Files

**WQ Files** is a file browser, app data manager and cache cleaner for iOS 15
and later. On iOS 26 and 27 it is built on worse_query; on iOS 15, 16, 17 and 18, and
on iOS 27.3 beta 2 or later, it uses **hotd0g** instead. Both are sandbox
escapes: no jailbreak and no kernel exploit. See [Access routes](#access-routes).

> [!WARNING]
> **Apple patched worse_query in iOS 27.3 beta 2** (build 24C5049d). WQ Files
> falls back to hotd0g there, on iOS 15 to 18, and wherever the signature has
> no App Group. hotd0g needs no special entitlement (tested with a free
> certificate on iOS 15.8.8, 16, 17, 18 and iPadOS 27.0.1, and with paid
> development and distribution signatures on iPadOS 27.0.1); on iOS 18 and
> iOS 27 it needs a FileProvider carrier (iOS 15/16/17 don't). See
> [Signing: hotd0g](#signing-hotd0g-ios-161718).

<p align="center"><img src="screenshots/ipad-home.webp" width="520" alt="WQ Files home screen on iPad"></p>

**iOS 26 (26.0 to 26.7.3):** supported since 0.7; tested on 26.7.1. worse_query reaches the app, extension, daemon and app group
containers there, but not System Data or the system groups, so WQ Files hides
those two and the Cache Cleaner has no crash-log section. A full inode scan
would take most of an hour on iOS 26, so App Data, Extension Data and App
Groups are listed from the LaunchServices database instead (found once and
remembered). Internal Daemons aren't in that database: the first scan for them
takes long, later ones only check new files. Apps, backups, restores, clearing
app data, the Cache Cleaner and the file browser work as on iOS 27. App icons
don't: iOS 26 hands WQ Files only placeholder icons and doesn't let it read
other apps' bundles, so apps show a placeholder (see App Store Icons below).

**iOS 16, 17 and 18:** supported through hotd0g, which reaches
`/private/var/mobile/Containers` and `/private/var/mobile/Media`. Folders
under `/private/var/mobile/Library` are refused there: `Logs/CrashReporter`
on every iOS 15 to 18 device tested, and all of Library on iOS 18.7.8
([#98](https://github.com/kolbicz/WQFiles/issues/98)). iOS 27 opens them,
except some on iOS 27.2.1 (see the table below).
The container parents can
be listed directly after hotd0g grants them, so App Data, Extension Data,
Internal Daemons and App Groups appear without the hours-long
"Scan all files?" pass. App names come from the LaunchServices database, which
hotd0g can read on these releases. This support is experimental: it needs,
on iOS 18, a FileProvider carrier (iOS 15/16/17
reach the folders without one). It was tested with a free certificate on
iOS 16, 17 and 18; on iOS 15, 16 and 17 apps also show their own icons.

**iOS 15:** supported the same way; hotd0g was tested on an iPad (iPad5,3)
with iOS 15.8.8. lsd keeps the app database under `/private/var/containers`
there, out of hotd0g's reach, so app names come from LaunchServices itself
instead. The Shortcuts actions need iOS 16, so they are missing there;
everything else is the same as on iOS 16. On iOS 15 the editors (text, plist, hex, SQLite) show
their own Back button so they can ask about unsaved changes; swiping back
doesn't ask. Crash Logs can't be read there: hotd0g's grant for
`Library/Logs/CrashReporter` is refused. iOS 14 and older are not supported.

WQ Files is available in 44 languages (see [Translations](#translations)). It follows
the device language; **Language** in WQ Files' Settings picks another, used
from the next start.

## Tested devices

Tested by the maintainer on:

| Device | iOS | Route |
|---|---|---|
| iPhone 17 Pro Max (iPhone18,2) | 27.0.1 | worse_query |
| iPad Air 5 (iPad13,17) | iPadOS 27.0.1 | worse_query and hotd0g |
| iPhone 16 Pro Max (iPhone17,2) | 27.2.1 | worse_query |
| iPhone 14 Pro (iPhone15,2) | 26.7.1 | worse_query and hotd0g |
| iPhone 16 Pro Max (iPhone17,2) | 18.5 | hotd0g |
| iPhone 11 (iPhone12,1) | 18.0.1 | hotd0g (signed, and TrollStore Lite) |
| iPad Pro 10.5" (iPad7,3) | iPadOS 17.7.11 | hotd0g (TrollStore Lite) |
| iPhone 15 Pro Max (iPhone16,2) | 17.3.1 | hotd0g |
| iPhone 11 Pro (iPhone12,3) | 16.4.1 | hotd0g |
| iPad Air 2 (iPad5,3) | iPadOS 15.8.8 | hotd0g (signed, and TrollStore) |

hotd0g was tested with a free certificate, and with TrollStore Lite using
WQFiles-trollstore.tipa (WQFiles.ipa has no application-identifier, which
hotd0g needs at least on iOS 16 and 17). Users have also reported WQ Files
working on iOS 26.5, 26.7.3, 27.2 and 27.3 beta 1, and with hotd0g on 27.3
(per hotd0g's author) and 27.4 beta 1. On iOS 27.3 beta 2 or later,
and on iOS 15 to 18, hotd0g is used; see [Access routes](#access-routes) for
its signing requirements.

Works on a device or iOS version not listed here? Open an issue with the Log
(Settings → Log → Share).

**Not supported:** iOS 14 and older. Neither worse_query nor hotd0g is used
there, and WQ Files shows a notice instead of scanning.

## What it opens

- **App Data**: every app's data container (`Containers/Data/Application`),
  shown with the app's name, bundle ID and icon instead of a UUID.
- **App Groups**: shared group containers.
- **Extension Data** and **Internal Daemons**.
- **App Bundles**: each installed app's bundle container
  (`/var/containers/Bundle/Application`) with its `.app`, labeled with the
  app's name; also from Apps: long-press an app → **Open App Bundle**. Shown
  only where iOS lets WQ Files open these folders (the startup check tries;
  iOS 26 and 27.0.1 don't).
- **System Data**: `/var/containers/Data/System` (listing only; its contents
  are owned by root).
- **System Groups**: the parent cannot be listed on 27.0.1, so known container
  names are tried one by one; tap **+** to try another name. Covers the
  MobileGestalt cache and the configuration-profiles (Supervision) folder.
- **Go to Path** for any absolute path. The paths you opened there are listed
  under it (up to 20, newest first): tap one to open it again, tap its × or
  swipe it away to remove it. Below them are the escape's root folders:
  `/private/var/mobile/Containers`, `Media`, and `Library` (iOS 26 and later).
- **Home**: the house button next to Back returns to the start screen in one
  tap, on every folder level and from the Apps, Clean and Backups tabs.

With worse_query on iOS 26/27 the container parents can't be listed, so App
Data, Extension Data and App Groups come from the LaunchServices database,
which lists every installed app's and extension's containers. It is found once
(among the newest files, usually within seconds) and remembered. Internal
Daemons, and the app folders when the database can't be read, need a scan of
every file id (`fsgetpath`, the way KAMUI does it): minutes on a well-used
device the first time, so WQ Files asks before it starts and shows a scan
window; later scans only check new files.

With hotd0g (iOS 15 to 18, and patched iOS 27.3+) the parents are ordinary
folders once granted, so they are listed directly and no full scan is asked
for. If hotd0g can't reach them (for example a missing carrier), WQ Files
says why in the Log and in the Apps screen instead of starting a scan that
could not open what it found.

## Access routes

WQ Files can reach other apps' folders through two independent sandbox
escapes. **Settings → Troubleshooting → Access Route** picks which one is
used; the Log shows the choice.

| Route | Works on | Needs |
|---|---|---|
| **hotd0g** | iOS 15.0 and later, including iOS 27.3 beta 2+ (tested up to iPadOS 27.0.1) | No special entitlement (no Siri entitlement is used or required). A FileProvider carrier on iOS 18 and iOS 27 for the forged routes (iOS 15/16/17 need none); where worse_query works, the carrier is optional and only speeds up listing |
| **worse_query** (fallback) | iOS 26.0–26.7.3, iOS 27.0–27.3 beta 1 | An App Group entitlement |

Granting follows the structure of `hotd0g_wq.py`: **hotd0g is tried first**
and **worse_query is the fallback**. Each request walks the target and its
parents up to the reachable root, keeps a read-only token only as a fallback,
and keeps looking until it gets a read-write token
(`com.apple.app-sandbox.read-write`) from hotd0g or worse_query.

**Automatic** tries hotd0g first and falls back to worse_query; where
worse_query works, its container listing is still used. **Prefer hotd0g**
also lists container folders directly through hotd0g where it works.
**worse_query only** disables hotd0g.
Where worse_query is unavailable (iOS 15 to 18, no App Group, or iOS 27.3 beta 2+),
hotd0g is the only route and is tried first regardless. On iOS 15 to 18 the
**worse_query only** choice is hidden and ignored (a persisted value shows as
Automatic): worse_query does not exist there, so honoring it would leave the
app unable to open any other app's folder. The Log says so once on startup.

hotd0g works by connecting to Siri Shortcuts' XPC service, which resolves a
bookmark without the access check its siblings have. The service accepted
every signature tried so far: a build with no entitlements at all listed every
app when signed with a free Apple ID certificate (iOS 15.8.8, 16, 17, 18 and
iPadOS 27.0.1) and on iOS 16.4.1; a paid development profile and an Ad Hoc
distribution profile worked on iPadOS 27.0.1. No `com.apple.developer.siri`
entitlement is used or required.

The service itself can stop working: it isn't running (error 4097, seen on
iOS 16.5), or it got stuck after many folders were opened and refuses even
WQ Files' own folder (EPERM, seen on iOS 15.8.8 after several launches). The
Log then says `hotdog: the Siri Shortcuts service isn't working`, and the
startup check and the container lists say to restart the device, which
restarts the service.

### What hotd0g reaches

hotd0g's two primitives (PhotosFileProvider path traversal and LocalStorage
`fid=<inode>`) are limited to the mobile user's tree:

| Path | Reachable | Contains |
|---|---|---|
| `/private/var/mobile` | yes | the mobile home itself; Documents, tmp and anything else mobile-owned |
| `/private/var/mobile/Containers` | yes | app data, extension data, internal daemons, app groups |
| `/private/var/mobile/Media` | yes | DCIM, PhotoData, Books, downloads |
| `/private/var/mobile/Library` | iOS 27 only (refused on iOS 15 to 18); on iOS 27.2.1, Library and `Logs/CrashReporter` open, but `Caches` and `Preferences` are refused ([#101](https://github.com/kolbicz/WQFiles/issues/101)) | Mail, Messages, Safari, Notes, Preferences, caches, Mobile Documents |
| `/private/var/containers/Bundle/Application` | **no** | app bundles (`Info.plist`, `Assets.car`, icon PNGs) |
| `/private/var/containers/Data/System` | **no** | System Data |
| `/private/var/containers/Shared/SystemGroup` | **no** | system groups, including lsd's icon cache |
| `/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles` | yes via the plain bookmark route (as in `hotd0g_wq.py`) | ConfigurationProfiles (profiles, restrictions) |
| `/private/var/db`, `/private/var/root`, `/Applications` | **no** | outside the mobile tree / root-owned |

A token does not bypass Unix permissions: root-owned files under those mobile
roots stay unreadable, and hotd0g's README excludes Keychain, TCC-protected
data and live Health data. The Photos traversal can reach `Library` because it
is under the mobile home; it cannot climb past `/private/var/mobile` into
`/private/var/containers`.

**App icons therefore cannot come from the app bundles here.** WQ Files tries
the system's icon API and LaunchServices' `iconDataForVariant:` first, then
the bundle. On iOS 15, 16 and 17 the system answers, so apps show their own icons;
on releases that refuse those, use **App Store Icons** for App
Store apps and **Choose Icon** (an App Store app, or an image from Photos or
Files) for the rest. The system icon cache under
`/private/var/containers/Shared/SystemGroup/.../com.apple.IconsCache` is outside
hotd0g's reach.

App Bundles and System Data/System Groups are hidden on iOS 15 to 18 because
their parents are outside this reach.

## Tools

| Tool | What it does |
|---|---|
| [Apps](#apps) | Every app with its data size: back up, restore, import, clear, share |
| [App Groups](#app-groups) | Back up and restore the shared folders many apps keep their data in |
| [Cache Cleaner](#cache-cleaner) | Cache, temp and crash-log sizes per app, cleaned in one go |
| [Files](#files) | Browse, edit, move, compress and share files in any app's data |
| [Viewers and editors](#viewers-and-editors) | Plist, hex, SQLite, media, text and images |
| [Wi-Fi Sharing](#wi-fi-sharing) | A folder as a web page for a browser on the same Wi-Fi |
| [Log](#log) | What WQ Files changed, its errors and crash reports |
| [Settings](#settings) | Switches for deleting, Shortcuts, sizes, updates and the design |

### Apps

Every app with its data size. Show all apps, only Apple's, only others, only
backed-up ones, or only installed or offloaded ones (when nearly every app's
state can be read). Long-press an app to copy its bundle ID or container path.

- **Back Up**: copies the app's **Documents** and **Library**. `tmp` is left
  out on purpose.
- **Restore**: puts back the latest backup (also from **App Backups**:
  long-press the app → **Restore Backup**).
  - **Compare with Current Data…** in the restore question lists what changed,
    was deleted or is new since the backup, so you see what the restore
    replaces, brings back and removes. Comparing changes nothing; the Log gets
    the full list.
  - A restore first copies the current data so it can be put back (see
    **Keep Data Before Restore** in [Settings](#settings)). It leaves the
    current `tmp` alone.
  - If the app keeps writing and no clean copy can be made after three tries,
    nothing is changed and WQ Files asks: try again with the app closed, or
    **Restore Anyway** with a copy taken as it is. A file being written at
    that moment may then be incomplete; the copy is labelled "taken while the
    app was writing".
- **Clear Data**: deletes Documents, Library and tmp.
- **Share**: the latest backup, or any of them when there are several, as a
  ZIP over AirDrop, Files, Mail and so on.
- **Import as Backup…** (tap an app, then **File** or **Folder**): turns a
  folder or ZIP with `Documents`/`Library` into a normal verified backup of
  that app, ready to restore. It takes another device's shared backup or
  another tool's export.
  - Data that says it belongs to a different app asks first.
  - Apps Manager backups (`.adbk`) work too: the app's data folder is
    imported; its App Group data and its keychain items (encrypted by Apps
    Manager) are not.
- **Open Folder**: jumps to the app's data in [Files](#files).

#### Scanning

Apps and the Cache Cleaner keep their last results, also across launches,
and show when they were measured. Pull to refresh to measure again; there is
no automatic rescan.

- A scan keeps running when you switch tabs or leave the screen. **Pause
  Scan** keeps the progress; **Resume Scan** continues it.
- When iOS sends WQ Files to the background, the scan pauses and continues on
  return. If iOS ended the app, opening the screen again resumes the scan
  from its last checkpoint (saved about once a second), not from the start.
  An explicitly paused scan stays paused.
- Sizes can include earlier measurements: refresh for current ones. The Cache
  Cleaner checks every item again before deleting it, and resumed results are
  never preselected.

<details>
<summary>How scans are stored and scheduled</summary>

Completed inode ranges and directory measurements are saved in app-private
Application Support (excluded from backups). A restart may replay the current
directory and the work since the last checkpoint. Read-only scan orchestration
uses its own queue; directory measurement yields the serial mutation queue
between directories so other file operations can run. iOS still controls when
a suspended or terminated app can execute.

</details>

### App Groups

Many apps keep most of their data in an App Group rather than in their own
folder; WhatsApp, for example, keeps its chats in
`group.net.whatsapp.WhatsApp.shared`. Tap an app → **App Groups… (n)** to see
the groups whose names match it, with their sizes.

- Back up each group or **Back Up All**, restore a group's backup, or share
  it like an app backup. Group backups are kept in **App Backups** under the
  group's identifier.
- A group has its own **Import as Backup…**, which takes a group backup
  shared from WQ Files (its ZIP or the unpacked folder), so groups can move to
  another device too. An app's import refuses a group backup and says so.
- iOS doesn't say which app a group belongs to, so the match is by name.
  Other apps from the same developer can share a group, and restoring it
  changes it for all of them: WQ Files names the apps that probably use it and
  asks first.

### Cache Cleaner

Cache and temp size per app, plus crash logs. Search, **Select All**,
**Invert**, **None** and **Large Caches** (50 MB and more). Long-press an app
to copy its bundle ID or jump to its Caches, tmp or data folder.

**Crash Logs** covers both folders iOS keeps them in
(`/private/var/mobile/Library/Logs/CrashReporter` and the osanalytics system
group), as far as they open on the device; **Delete Crash Logs** empties each.
Where a folder is refused, the Log says so (see [Troubleshooting](#troubleshooting)).

**Your own folders and files:** long-press one inside an app's data (for
example Instagram's `Library/Application Support/Instagram/VideoUpload`, which
keeps uploaded videos) → **Add to Cache Cleaner**, and choose:

- **Always Select**: selected after every scan and by Select All, like caches.
- **Select by Hand**: listed, but only selected when you tap it.

It then appears as "Added by you": a folder is emptied, a file deleted. It is
stored by app, so it keeps working after the app moves to a new container.
Long-press it in the Cache Cleaner to switch **Select Automatically** or to
remove it.

### Files

Browse, read and share files in any app's data. Each file opens in the
fitting [viewer or editor](#viewers-and-editors); **Open As** switches
between them.

- **Basics**: create folders, import files (several at once) or whole
  folders, rename, delete (long-press, or swipe a row left; deleting always
  asks first). Long-press a folder to share it as a ZIP.
- **Sort** by name, date modified, date created or size from the ••• menu.
  Long lists sorted by name get an A–Z sidebar.
- **List or Icons** (••• menu): the list shows each file's size, kind ("JPEG
  image") and date; Icons shows a grid. **Thumbnails** (on by default) shows
  pictures and videos by their content in both, and in search results.
  Pictures over 40 MB keep their icon.
- **Select** (top right) several items to move, compress or delete them
  together.
- **Move** and **Copy to Folder…** work across apps: pick the items, open the
  target folder in any app's data, tap **Move Here**. Existing items are never
  replaced.
- **Long-press menu**: **Duplicate**, **Copy to Folder…** and **Get Info**
  (size, dates, owner, permissions, inode and a file's SHA-256; tap a row to
  copy it, or tap **Permissions** to change them).
- **••• menu**: **Search Inside Folders…** (names in all subfolders; tap
  **Select** in the results to move or delete several at once),
  **Largest Files** (the 100 biggest below the folder) and **Add to
  Favorites**. Favorites are listed on the start screen, at the top on new
  installations; the Favorites header's ••• menu moves them under Tools
  (classic design: under Tools).
- **ZIP**: **Compress** creates a ZIP next to the items. **Extract**
  (long-press a .zip, or tap it → **Extract and Open**) unpacks it into a new
  folder. Entries that would land outside that folder, encrypted ZIPs and
  symbolic links are refused or left out.
- **Recent**: the clock button on the start screen lists the last folders and
  files you opened, with their app. **Show All** has long-press actions (Add
  to Favorites, Copy Path, Remove).
- Saving writes back in place: same inode, owner and attributes.

### Viewers and editors

- **Plist editor**: browse dictionaries and arrays, edit values by type
  (switches for booleans, numbers, text, dates, data as hex), add, delete,
  rename and reorder. Saves in the file's own format (binary or XML).
- **Hex viewer and editor**: any file size (read in pages), go to offset,
  find hex bytes or text, overwrite bytes in place. Changed bytes are
  highlighted until saved; the file size never changes.
- **SQLite viewer and editor**: tables and views with row counts, rows, single
  rows in full, SQL queries and CSV export.
  - It works on a copy of the database and its `-wal` file; close the app
    first for an up-to-date copy.
  - **Edit** changes that copy: tap a value to change it, swipe a row to
    delete it, or run any SQL.
  - **Save** writes the copy back to the app. Force-quit the app first (WQ
    Files can't tell whether it's running). WQ Files runs SQLite's integrity
    check first and refuses if the app changed the database since it was
    opened; the previous database goes to Backups. The write is a transaction,
    so the app can recover even if WQ Files is interrupted.
- **Media player**: audio and video (mp3, m4a, wav, mp4, mov…) play in the
  system player. WQ Files streams the file to the player, so playback starts
  right away; formats that can't stream this way are copied to WQ Files'
  temporary folder first.
- **Text and images**: text is editable, images render, plists can also be
  edited as XML text. Syntax colors (up to 1 MB) for XML/plist, JSON, YAML,
  INI/TOML, CSS, SQL, Markdown, C/Objective-C, Swift, JavaScript/TypeScript,
  Java/Kotlin, Go, Rust, Python, shell, Ruby and Lua.

### Wi-Fi Sharing

A folder's ••• menu → **Share on Wi-Fi…** opens a web page for that folder in
any browser on the same Wi-Fi (address and QR code on screen).

- Browse, open and download files, and download folders as ZIP. With **Allow
  Uploads**, add files by button or drag and drop. A taken name is saved as
  "name 2"; turn on **Replace Existing Files** to replace the file instead
  (the old one is kept in File Backups). Folders are never replaced, and
  nothing is deleted.
- Password protected: user `wq`, a new random password each time, or a fixed
  one in **Settings → Sharing Password** (kept in the keychain).
- It stops when you close the screen or leave WQ Files. The page follows the
  design and theme.

> [!CAUTION]
> The connection is **not encrypted**: others on the same network can read
> the password and the files. Share only on a network you trust.

### Log

File writes, backups, deletions, restores and errors the app handled, plus
the App Group it received. If WQ Files crashed, the next start says so and
adds a crash report to the Log: the exception or signal, the stack, and for an
exception the last Log lines before it. Nothing is sent anywhere; share the
Log in an issue if you want the cause looked at.

### Settings

| Setting | Default | What it does |
|---|---|---|
| **Allow Deleting** | On | Off: nothing can be deleted, cleared or cleaned. Saving, moving and restoring still work. |
| **Allow Shortcuts to Read Files** | Off | Lets shortcuts list folders and backups and get files from any app's data. Copy and Move need it too. See [Shortcuts](#shortcuts). |
| **Allow Shortcuts to Change Files** | Off | Lets shortcuts copy, move, rename, save and delete files, clean caches, and back up and restore apps. See [Shortcuts](#shortcuts). |
| **Show Item Counts** | Off | Folders show how many items they hold. Every subfolder is listed for this, which slows down folders with many subfolders. |
| **Show Folder Sizes** | Off | Folders, App Data included, show their size, measured in the background with the rows on screen first. Kept for ten minutes; pull down to measure again. Sorting by size uses them once every folder is measured. |
| **Keep Data Before Restore** | On | Restoring an app or file backup first backs up what's there now, so a failed restore can be undone. Off: that backup is deleted once the restore succeeded. |
| **Reopen Last Folder** | Off (on for installations from before 0.9.72) | WQ Files starts in the folder you were in, once the startup check has passed. |
| **Check for Updates** | On | At most twice a day, downloads the public `source.json` from this repository and shows a note on the start screen when a newer version is out. Tapping it opens the release page. On a TrollStore install it offers the release's `WQFiles-trollstore.tipa` instead: **Install with TrollStore** (needs URL Scheme turned on in TrollStore's settings, or iOS opens Magnifier) or **Download in Browser** (TrollStore Lite: always the download). This is the only connection WQ Files makes itself (Wi-Fi Sharing only listens while its screen is open); nothing about the device or its data is sent. Off: WQ Files stays fully offline. |
| **New Design** | On | The start screen with container cards and Home, Apps, Clean and Backups tabs; Settings opens from the gear. Off: the classic design, one list with Containers, Tools and Settings. Takes effect right away. |
| **App Store Icons** | Off | Fetches app icons from Apple; see [App names and icons](#app-names-and-icons). |

### App names and icons

App names come from LaunchServices' own database, read from lsd's container
(the LaunchServices API itself refuses this app on 27.x). Apple services that
only have localized names use a built-in table. Apple services without an icon
get a symbol tile.

Other apps' icons can't be read with worse_query, so they show a neutral
placeholder. **Settings → App Store Icons** fetches them from Apple's public
App Store lookup instead: one request per 50 apps, in your region's store and
then the US store. This sends the bundle IDs of your apps and your region to
Apple. Icons are kept as small PNGs (a few KB each) and not backed up.
Sideloaded or removed apps keep the placeholder and are asked for again after
a week. Turning the setting off deletes the downloaded icons.

**Choose Icon…** (touch and hold an app in **Apps**) sets an app's icon by
hand: search the App Store by name (type it, then **Search the App Store**) and
pick an app, or use **From Photos** or **From Files** for an image of your own.
An own image is cropped to its centered square and kept on the device as a
256 × 256 PNG; nothing is sent for it. A chosen icon wins over every other
source, stays when App Store Icons is turned off, and **Reset Icon** removes it.

## Shortcuts

WQ Files adds thirteen actions to the Shortcuts app, for shortcuts and automations.
They run without opening WQ Files. They need iOS 16 or later.

**Step by step:** [Clean caches with Shortcuts](docs/clean-caches-with-shortcuts.md)
builds a shortcut that cleans the apps you choose, by tap or every night.

| Action | Takes | Gives |
|---|---|---|
| List Folder | folder path | the paths of its items |
| Get File | file path | the file |
| Save File | a file, folder path, optional name, Replace Existing | the new path |
| Copy File or Folder | item path, folder path | the new path |
| Move File or Folder | item path, folder path | the new path |
| Rename File or Folder | item path, new name | the new path |
| New Folder | name, folder path | the new path |
| Delete File or Folder | item path | nothing |
| Clean App Caches | bundle ID of an app or extension | bytes freed |
| Clean All App Caches | nothing (every app and extension, except those in Settings → Excluded Apps) | bytes freed |
| Back Up App Data | bundle ID of an app | the backup folder |
| Back Up App Group | identifier of an App Group | the backup folder |
| List App Backups | bundle ID of an app, or identifier of an App Group | the backup folders that Restore App Backup takes, newest first |
| Restore App Backup | a backup folder | the data folder |

- **Paths** are full paths, as **Copy Path** in the file browser gives them.
  **Bundle IDs** come from **Copy Bundle ID** in Apps or the Cache Cleaner,
  group identifiers from **Copy Identifier** in Apps → App Groups….
- **List Folder**, **Get File** and **List App Backups** need **Settings →
  Allow Shortcuts to Read Files**. Every other action needs **Settings → Allow
  Shortcuts to Change Files**; Delete, Clean App Caches and Clean All App
  Caches also need **Allow Deleting**. **Copy** and **Move** need both switches, because they can take a
  file out of an app's data. Both switches are off until you turn them on.
- No changing action works inside WQ Files' own container, except its
  Documents folder, where the backups are.
- With a switch on, a shortcut or automation reads or changes files without
  opening WQ Files and without asking. A shortcut that can read files can also
  send them anywhere, such as an app's login data to a website, so turn the
  switches on only if you run shortcuts you trust. Up to 0.9.40, reading was
  always allowed ([#85](https://github.com/kolbicz/WQFiles/issues/85)).
- The actions follow the app's rules: deleted files go to Recently Deleted, a
  replaced file is kept in Backups, Copy and Save File give "Name 2" for a
  name that is taken, and Move, Rename and New Folder refuse it. Container
  roots and WQ Files' own backup storage can't be deleted, moved or renamed.
- An action that had to wait more than 20 seconds because WQ Files was busy
  (a backup or restore) is not run; run the shortcut again.
- **Restore App Backup** replaces the data of an app or App Group without
  asking, so use it with care: the current data is backed up first and put back
  if anything fails, as in the app. It takes a backup folder from **List App
  Backups** or a Back Up action, and refuses a backup that is unverified or was
  changed after it was made; restore those in WQ Files, which asks first.
- Every action writes a line starting with `shortcut:` to the **Log**.

## Custom inspectors

Small JavaScript programs that show a file's contents your way ([#45](https://github.com/kolbicz/WQFiles/issues/45)).
WQ Files ships only the runtime; the inspectors are yours. Long-press a file →
**Open As → Custom Inspector…**. When one inspector matches the file's
extension it opens directly, otherwise you pick one.

**Installing:** open a `.zip` holding an inspector with WQ Files (share sheet,
AirDrop or the Files app → Share → WQ Files): it is checked and installed,
and installing one with the same name again updates it. Or copy the folder
into WQ Files' **Inspectors** folder yourself: **Settings → Inspectors** (in
the classic design under Tools) opens it, with Import Folder / Import Files in
its ⋯ menu, and the Files app shows it under On My iPhone → WQ Files. One
folder per inspector:

```
Inspectors/
  JSON Summary/
    manifest.json   { "name": "JSON Summary", "api": 1, "extensions": ["json"] }
    inspect.js
    data.json       optional reference data (lookup tables, schemas)
```

`manifest.json`: `name` (1–80 characters), `api` (must be `1`), `extensions`
(for example `["json", "plist"]`, or `["*"]` for any file). Optional: `script`
(default `inspect.js`), `data` (default `data.json` when present), `description`.

`inspect.js` defines `inspect(input, data)` and returns what to show:

```javascript
function inspect(input, data) {
  const record = JSON.parse(input.text);
  return {
    title: "My inspector",                       // optional
    sections: [
      { title: "Details", rows: [
          { label: "Name", value: record.name },
          { label: "Type", value: data.types[record.type] ?? "Unknown" } ] },
      { title: "Raw", text: input.text }           // monospaced text
    ]
  };
}
```

`input` has `name`, `extension`, `size`, `truncated`, `bytes` (a `Uint8Array`
of at most 8 MB of the file), `text` (the bytes as UTF-8, or `null`) and
`plist` (the file parsed as a property list, or `null`; dates become ISO 8601
strings, data becomes base64). Row values can be any JSON value; objects and
arrays are shown as JSON. `console.log(...)` lines appear under the result.

Tap a value to copy it; Share sends the whole result as text. Inspectors are
read-only: scripts run off the main thread with a 2-second limit and have no
access to files, the network or the app. Results are capped at 100 sections,
5,000 rows and 20,000 characters per text. Errors (with the line number) are
shown in place of the result. Two examples are in
[`examples/inspectors`](examples/inspectors).

## Themes

**Settings → Theme → Home** picks the start screen's layout: **Default** (glass cards), **Flow** (solid cards with wave lines; the default for new installations) or **Minimal**. An update keeps the layout that was in use. **Settings → Theme** also sets the colors of the new design: **Default**, **Custom Color** (pick one color, WQ Files derives the rest) or a theme you import. **Plain Background** works with all of them, and **Colored Cards** (on by default) tints the start screen's cards in the color of their icon. A theme also colors the Wi-Fi Sharing page.

A theme is a small JSON file with the extension `.wqtheme`. Open one with WQ Files (share sheet or Files app) or use **Import Theme…**; **Export Current Colors…** writes the colors you use now as a starting point. WQ Files comes with the two themes in [`themes/`](themes) (Midnight and Sunset) built in; an imported theme with the same name replaces the built-in one.

```json
{
  "name": "Midnight",
  "author": "you",
  "dark": {
    "background": ["#05070F", "#0B1226"],
    "glows": ["#2F6BFF9E", "#00C2FF66", "#7A5CFF55", "#00E0B03A"],
    "accent": "#5AA9FF",
    "card": "#1A2A5C33",
    "plain": "#05070F"
  },
  "light": {
    "background": ["#EEF3FF", "#DCE6FF"],
    "glows": ["#7FA8FF80", "#7FE0FF60"],
    "accent": "#2F6BFF"
  }
}
```

| Key | Meaning |
|---|---|
| `name` | 1–40 characters, required. A theme with the same name replaces the installed one. |
| `author` | Optional. |
| `dark`, `light` | Colors for each appearance. At least one is required; a missing one uses the other. |
| `background` | One color, or two for a top-to-bottom gradient. Required. |
| `glows` | Up to four soft color spots on the background, usually semi-transparent. |
| `accent` | Buttons, tabs and links. |
| `card` | A tint laid over the cards' blur. |
| `plain` | The solid color used with Plain Background (default: the first background color). |
| `tiles` | Top level, next to `name`: colors of the icon tiles (and Colored Cards) by name: `blue`, `sky`, `violet`, `indigo`, `mint`, `amber`, `orange`, `pink`, `gray`, or `all` for every tile not named. One color or two (gradient), e.g. `"tiles": {"sky": ["#8AD9FF", "#2C94E8"], "all": "#5B3FE0"}`. |

Colors are `#RRGGBB` or `#RRGGBBAA`. Unknown keys are ignored, files over 64 KB are refused, and WQ Files names the problem when a file isn't valid. Themes change colors only, not the layout.

## Safety

Before a regular file is overwritten or deleted, its contents are copied to
**Backups** inside the app (also reachable in the Files app). Long-press a
backup to restore it to its original location. **Recently Deleted** (in the
Backups tab, or under Tools in the classic design) lists the backed-up files whose original is gone,
newest first: restore one to where it was (missing folders are created), or
delete it from Backups for good. Deleting a folder deletes everything in it
after saying how many files that is; every file is copied to Backups first
(one backup for the whole folder), so it can be restored from Recently
Deleted. App and system containers themselves (and the folders above them)
can't be deleted. Symbolic links are removed as links. Clearing an app's
data and cleaning caches delete without a file-by-file backup; Apps offers to
back up Documents and Library first, while `tmp` is discarded and cannot be
restored. Close the target app before backup, restore, or clear. App copies are
verified by a source-stability digest, a destination-shape digest and stored
part content hashes (rechecked before restore and rollback), and purge
postconditions are rechecked, but the operations are not filesystem snapshots
if the target app keeps running. Target data is changed only in response to
explicit actions, or by a shortcut or automation once **Allow Shortcuts to
Change Files** is on; interrupted safety transactions may be recovered on startup.

File saves retain the original inode and verify descriptor identity and saved
contents. Locks are advisory: another app that ignores them can still write
concurrently, and in-place writes are not crash-atomic. Close the target app and
keep the durable backups. Recovery fails closed when required safety material is
missing. Generic overwrite/delete operations on backup-storage files are refused
to avoid recursively backing up backups; valid backups can still be restored.
App backups live in **App Backups** (also in the Files app); old ones are never
pruned automatically. Tap **Select** in **Backups** or **App Backups** to
choose one or more complete backup folders and delete them together; a single
folder can still be removed with **Delete Backup**. Automatic pruning is
intentionally left out so a safety copy is never discarded without a user
decision.

Editing another app's or the system's files can break things. Keep the backups
and only change what you understand.

## Troubleshooting

- **Startup check**: while the start screen is up, WQ Files checks in the
  background the App Group, whether it finds other apps' folders, whether its
  sandbox access really opens a sample of them, and whether the app database
  identifies them. A new iOS version can break any of these; instead of empty
  or wrong lists, WQ Files then covers everything with what failed (Try Again,
  Log, Continue Anyway). Problems that
  leave it partly usable (app names, an untested iOS version) are shown once as
  a warning. The result is in **Log** as `health: …`.

- **iOS 27.3 beta 2 or later** (including the 27.3 RC and release): Apple
  patched worse_query there, so WQ Files recognizes these builds by their
  build number and uses hotd0g automatically, as on iOS 15 to 18; no setting
  needs changing. hotd0g needs a FileProvider carrier on iOS 27 (see
  [Signing: hotd0g](#signing-hotd0g-ios-161718)). hotd0g's author reports it
  unfixed in 27.3, and users report it working on 27.4 beta 1: if no folder
  opens, restart the device, and if it still fails, please open an issue with
  the Log.

- **LiveContainer**: inside LiveContainer, iOS reports WQ Files' App Group as
  a stand-in folder in LiveContainer's own group, while access tokens are
  issued for the real group folder. WQ Files uses the real one (Log:
  `App group: LiveContainer stand-in …; using the real group folder …`).

- **Picking a folder does nothing**: **Import as Backup… → Folder** or
  **Import Folder** opens the Files sheet, but after **Open** nothing happens
  (no `import backup …` line in **Log**). This was traced to how the app was
  installed: put on the device directly over USB with `ios-deploy` or
  `ideviceinstaller`, iOS doesn't hand a picked folder back to the app, while
  picking a file still works. Seen on iOS 27.2.1
  ([#72](https://github.com/kolbicz/WQFiles/issues/72)). Install with
  AltStore, SideStore or another tool from
  [Signing](#signing-the-app-group) instead, or zip the folder and pick the
  ZIP with **File**.

- **Every folder refused (`token cache recovery failed`)**: WQ Files briefly
  swaps its own `Library/Caches` folder in the App Group to get each access
  token. If a swap was interrupted, or another app sharing the App Group
  changed that folder, it refuses every token instead of risking the
  contents. The Log line says what it found (swap marker, preserved Caches,
  what Caches is now). WQ Files now repairs this by itself (at most once a
  minute; Log: `grant: access cache repaired automatically`).
  **Settings → Troubleshooting → Reset Access Cache**
  (also on the startup check screen) puts the folder back; nothing is deleted.
  If it keeps coming back, another app signed with the same App Group is
  changing it.

- **Apps list is empty**: with worse_query, the Apps screen can need a full
  `fsgetpath` scan of the data volume. A missing/denied container parent, an
  unavailable inode probe, or an exhausted scan bound is logged as
  `enumerate: …` and `app scan: …` in **Log**. The current build only treats a
  *missing* parent as failure; a denied parent and a completion-probe miss
  still return the scanned subset, so refresh instead of assuming there are
  no apps. With hotd0g (iOS 15 to 18, no App Group, or patched iOS 27.3+) no scan
  is attempted: the Log says `enumerate …: worse_query is unavailable and
  hotd0g can't list it` and the Apps screen points to **hotd0g Local Setup**.
- **hotd0g can't connect** (`hotdog: VoiceShortcuts XPC interrupted` three
  times, then `… 4097`): the Siri Shortcuts service only answers apps it can
  match to an installed app. It identifies WQ Files by the bundle ID in its
  signature's `application-identifier` (`TEAMID.bundle.id`), or by the
  signing identifier when there is none, and cuts off the connection when
  iOS has no app installed under that ID. `com.apple.developer.siri` plays no
  part in this. The line before the 4097 says what the service sees:
  - `identifies WQ Files as "X" … installed as "Y"` with X ≠ Y (or X = `*`):
    the signer wrote another bundle ID (or a wildcard) into
    `application-identifier` than the one it installed WQ Files under. Sign it
    again with a tool that keeps the two the same. **Signulous** does this by
    default (its IDs look like `app.black2545.jasper7513`): re-sign with
    **Match provisioning identifier** turned on. iOS then installs WQ Files as
    a new app next to the old one, so export what you keep in it first
    ([#95](https://github.com/kolbicz/WQFiles/issues/95)).
  - `LaunchServices record: no`: iOS hasn't registered WQ Files yet, for
    example right after a TrollStore install or a jailbreak. Restart the
    device; on a jailbroken device `uicache` registers it too.
  - X = Y and `record: yes`: the service is stuck (seen as
    `NSPOSIXErrorDomain (1)` on iOS 15 after many folders were opened).
    Restart the device; reopening WQ Files doesn't help. On a jailbroken
    device, killing `siriactionsd` (for example with CocoaTop) works too:
    launchd starts it again on the next connection. If it keeps coming back
    while jailbroken, a tweak injected into `siriactionsd` may be the cause:
    turn off tweak injection for it with
    [Choicy](https://github.com/opa334/Choicy) (Daemons → siriactionsd), then
    kill it once more.

  If it still fails, please open an issue with the Log, your iOS version and
  the tool you signed with.
- **Crash Logs only partly deleted**: iOS keeps crash logs in
  `/private/var/mobile/Library/Logs/CrashReporter` (what **Analytics Data** in
  iOS Settings mostly shows) and in the osanalytics system group. Since 0.9.62
  the Cache Cleaner deletes both, but only the ones that open: through
  worse_query on iOS 27.0.1 and 27.2.1 the first is refused, and the Log says
  `cache scan: Crash Logs can't be read at …`. **Prefer hotd0g** opened it on
  iPadOS 27.0.1.
- **hotd0g says a carrier is missing**: a carrier is needed only on iOS 18 and
  iOS 27; on iOS 15/16/17 hotd0g reaches the folders without one. Where it is
  needed and iCloud Drive is on, hotd0g uses the `Mobile Documents` /
  `com~apple~CloudDocs` FileProvider bookmark automatically, so no picker
  appears. With iCloud Drive off, choose any folder under **On My iPhone** once
  in **Settings → Troubleshooting → hotd0g Local Setup**; the selected folder
  is bookmarked, not read, and saving it runs a real test. On iOS 26/27,
  worse_query already provides access, so a missing carrier is not a problem:
  **Prefer hotd0g** simply keeps using worse_query and does not ask for a
  folder. Set one up only for the faster direct listing.
- **hotd0g Ready but folders still empty**: open **Log** and look for
  `hotdog: grant failed …` (the Photos/LocalStorage/plain attempts and their
  reason). iOS 18 may refuse a specific path even though the container parent
  opened; send the Log.
- **`NO TOKEN`**: the container path was visible but `wq_grant` could not
  obtain a sandbox token. Common causes are a signer that dropped the App
  Group, an app-group cache-swap failure, or a container the app-group query
  refuses. See the `grant failed`/`enumerate` lines in **Log**.
- **`(no label)`**: a token was obtained, but the container identifier
  (`com.apple.containermanager.identifier` xattr or the container metadata
  plist) could not be read. On iOS 27.2 the attribute can't be read at all,
  so WQ Files also asks the container manager for a path-to-identifier map
  and then looks the container up in the LaunchServices database, which lists
  the data container of every app and most extensions. If the identifier is
  still missing (for example a system/daemon container with none, or an
  extension the database doesn't list), the folder stays browsable but cannot
  be backed up or cleared until identity is available.

## Install with AltStore, SideStore or FlekStore

<h3 align="center">
<a href="https://altdirect.app/?url=https://raw.githubusercontent.com/kolbicz/WQFiles/main/source.json"><img src="https://altdirect.app/assets/png/AltSource_Blue.png" width="200"></a>
&nbsp;
<a href="https://github.com/kolbicz/WQFiles/releases/latest/download/WQFiles.ipa"><img src="https://altdirect.app/assets/png/Download_Blue.png" width="200"></a>
&nbsp;
<a href="https://flekstore.com/WQFiles"><img src="screenshots/flekstore-badge.png" width="200" alt="Install from FlekSt0re"></a>
</h3>

Tap **Add AltSource** on your iPhone to add the source in AltStore, SideStore,
LiveContainer and others (via [AltDirect](https://altdirect.app)), or add it by hand:

```
https://raw.githubusercontent.com/kolbicz/WQFiles/main/source.json
```

Or download `WQFiles.ipa` from [Releases](https://github.com/kolbicz/WQFiles/releases) and sign it yourself.
With TrollStore or TrollStore Lite, install `WQFiles-trollstore.tipa` instead.

**[Sideload WQ Files properly](docs/sideloading.md)** compares the tools
(AltStore, SideStore, Impactor, Sideloadly, LiveContainer, certificate
signers, Signulous, TrollStore) and covers every signing problem reported so
far.

**Install from FlekSt0re** opens WQ Files on [FlekStore](https://flekstore.com/WQFiles).

## Signing: the App Group

On iOS 26 and 27 (before 27.3 beta 2) WQ Files uses an **App Group**:
worse_query asks for access through your app's group container. Without one,
WQ Files falls back to hotd0g (the startup check then shows App Group as
skipped; see [Signing: hotd0g](#signing-hotd0g-ios-161718)). worse_query
doesn't need hotd0g's carrier and is the default where it works, so give
WQ Files an App Group where you can. The app
uses whichever group it receives, so the group name doesn't matter. The top
of **Log** shows the group it got, or "No App Group" when it got none.

- **AltStore, SideStore or [Impactor](https://github.com/claration/impactor)
  with your Apple ID** (free or paid): they create the App Group
  automatically. This is the easiest way. Impactor runs on macOS, Windows and
  Linux; it's confirmed to work with a paid developer account. **Sideloadly**
  works with a paid developer account (tested). With a free Apple ID it may
  not add the App Group; WQ Files then uses hotd0g instead (tested with a
  free certificate on iPadOS 27.0.1), or use one of the tools above to get
  worse_query.
- **Feather, ESign and similar tools with a certificate (.p12) and a
  provisioning profile:** the profile has to contain an App Group. Wildcard
  profiles (App ID `*`), which most certificate sellers provide, can't contain
  one, so signing fails with an entitlement error, or the app reports "No App
  Group".
- **Your own developer account:** in the Apple Developer portal create an App
  Group (Identifiers → App Groups), create an explicit App ID with the **App
  Groups** capability and that group assigned, then create a provisioning
  profile for that App ID. Sign the IPA with that profile, keeping the App
  Group entitlement.

<a id="signing-hotd0g-ios-161718"></a>
### Signing: hotd0g (iOS 15/16/17/18)

hotd0g needs no special entitlement, and WQ Files does **not** use or
require `com.apple.developer.siri`. A build with no entitlements at all
reached every app with each of:

| Signature | `get-task-allow` | Tested on | Result |
|---|---|---|---|
| Free Apple ID certificate (AltStore, SideStore, Sideloadly) | 1 | iOS 15.8.8, 16, 17, 18, iPadOS 27.0.1 | works |
| Paid development profile (Xcode) | 1 | iPadOS 27.0.1 | works |
| Ad Hoc distribution profile (Feather, ESign and similar sign this way) | 0 | iPadOS 27.0.1 | works |

If the Log shows `hotdog: VoiceShortcuts XPC … 4097`, the entitlement isn't
the cause: follow **hotd0g can't connect** under
[Troubleshooting](#troubleshooting), which is the one current procedure (the
signer has to keep the bundle ID in `application-identifier` the same as the
one WQ Files is installed under).

Carrier: needed on iOS 18 and iOS 27; iOS 15/16/17 reach the folders without
one. With iCloud Drive on, hotd0g finds the bookmark itself. Otherwise open
**Settings → Troubleshooting → hotd0g Local Setup** and choose any folder
under **On My iPhone** once. The folder is bookmarked, not read. On iOS 26/27
worse_query already works, so this is optional there — only for hotd0g's
faster direct listing.

Building locally:
The default `entitlements.plist` is enough for both worse_query and hotd0g.
`entitlements-hotd0g.plist` is kept for existing build scripts and has the
same App Group entitlement; neither file contains `com.apple.developer.siri`.

## Build and signing

`./build.sh` compiles an arm64 binary and ad-hoc signs it with an App Group
entitlement (`group.cz.kolbi.wqfiles`). worse_query needs an App Group, so
re-sign with a tool that keeps one (without it, WQ Files falls back to hotd0g); the app uses whichever group it actually
receives and shows it at the top of the **Log**. If it reports "No App Group",
the signer dropped it. hotd0g needs no Siri entitlement; no entitlement file
here contains `com.apple.developer.siri` (see above).

The Shortcuts actions are App Intents, which exist in Swift only:
`WQShortcuts.swift` is compiled with `swiftc`, and Xcode's
`appintentsmetadataprocessor` writes the `Metadata.appintents` folder the
Shortcuts app reads, so the build needs a full Xcode, not only the Command
Line Tools. The build fails if an action is missing from that metadata.

iOS 27 goes by the SDK the binary names
([#111](https://github.com/kolbicz/WQFiles/pull/111)). On the iPhone Duo's
open screen an app built with SDK 26 runs in a phone-sized window with black
bars, one built with SDK 27.0 still leaves a strip on the right for the status
bar, and only SDK 27.1 or later fills the screen. Built with an older Xcode,
`build.sh` therefore stamps SDK 27.1 into the binary after linking
(`vtool -set-build-version`), keeping the iOS 15.0 minimum; iOS 15 to 18 don't
read the stamp. With Xcode 27.1 or later nothing is stamped. The build fails if
the finished binary names an older SDK.

The deployment minimum is iOS 15.0. App Intents (iOS 16) are weak-linked, and
the Swift object links the toolchain's compatibility libraries for iOS 15. Builds first run the host regression suite,
then stage and validate the archive, metadata, signature and App Group before
replacing `WQFiles.ipa` in the project directory. Set `WQ_SKIP_PREFLIGHT=1` for
fixture builds that do not have a test tree. For a separate output, set
`WQFILES_FINAL_IPA` to an absolute path in an existing directory. The source
updater validates the IPA's embedded metadata before atomically replacing
`source.json`; its version/build arguments must match the artifact, and an
existing release description is preserved when no new notes are supplied.

## Regression tests

Run `./tests/run_all_tests.sh` on macOS with Xcode and Python 3. It runs
portable Foundation fixture executables, the Python release fixtures, static
browser checks, and strict iOS arm64 compilation/linkage. Logs and generated
files stay under `.work/tests/`; the existing IPA is not replaced. With only
Command Line Tools installed, set `WQ_SKIP_IOS_CHECK=1` to run the host tests.
Set `WQ_ASAN=1` to compile the host fixtures with AddressSanitizer.

For UIKit navigation and recovery checks on a disposable, booted simulator, run
`WQ_SIMULATOR_UDID=<device-id> ./tests/run_scan_ui_tests.sh`. It runs the real
Apps/Clean controllers with fixture task results, switches tabs, rebuilds a
screen, backgrounds the app via Settings, terminates/relaunches it, and checks
that foreground I/O can run between measurement steps. It does not open
Simulator.app or exercise the sandbox technique. A screenshot and build artifacts
are retained under `.work/tests/`.

The host recovery fixtures also terminate a scan process without a shutdown
callback and verify recovery in a new process, including out-of-order inode
chunks, changed root identity, failed writes, and rapid pause/resume races.

These tests use disposable files and entitlement/access doubles. They do not
issue sandbox tokens or mutate installed app containers. Real iOS signing,
token issuance, navigation/lifecycle timing, power-loss behavior and app-side
concurrent writes still require supported-device validation.

## Translations

WQ Files is in 44 languages: English, Arabic, Bengali, Bulgarian, Catalan, Croatian, Czech, Danish, Dutch,
Estonian, Filipino, Finnish, French, German, Greek, Hebrew, Hindi, Hungarian, Icelandic, Indonesian, Italian,
Japanese, Korean, Latvian, Lithuanian, Malay, Norwegian Bokmål, Persian, Polish, Portuguese (Brazil), Romanian,
Russian, Serbian, Simplified Chinese, Slovak, Slovenian, Spanish, Swedish, Tamil, Thai, Turkish, Ukrainian, Urdu
and Vietnamese. New languages and corrections are welcome as pull requests:

- **Correct a translation:** edit the line in `<language>.lproj/Localizable.strings`
  (for example `it.lproj`). The English text on the left is the key; change
  only the text on the right.
- **Add a language:** copy `en.lproj` to a folder named with the language code
  (`fr.lproj`, `pt-PT.lproj`…), translate the right-hand side, and add the code
  to `CFBundleLocalizations` in `Info.plist` and to `LANGUAGES` in
  `tests/test_localization.py`. The language then appears in WQ Files'
  Language setting by itself.
- Keep every placeholder (`%@`, `%lu`, `%.1f`…) in the same order as in the
  English text, and leave paths, file names and `WQ Files` as they are.
  `python3 -m unittest tests.test_localization` checks this.

German, Italian, Spanish, Portuguese, Polish, Turkish and Thai, and the newest Chinese, Arabic, Korean and Japanese strings, are
machine translations so far: corrections from native speakers are especially
welcome.

## Credit and license

- Sandbox escapes: [worse_query](https://github.com/forcequitOS/worse_query) by
  forcequit ([@forcequitOS](https://x.com/forcequitOS)) and
  [hotd0g](https://github.com/lostfnm/hotd0g) by lost
  ([@lost_fnm](https://x.com/lost_fnm)), both GPL-3.0-or-later; hotd0g with
  ideas from [blobswap](https://github.com/rooootdev/blobswap) and
  [M7C10](https://github.com/iOSVNNews/M7C10). This app reimplements both.
- Container enumeration with `fsgetpath`: from
  [KAMUI](https://github.com/murk-sus/kamui-escape) by murk-sus.
- Simplified Chinese translation: [iosrxwy](https://github.com/iosrxwy)
  ([#38](https://github.com/kolbicz/WQFiles/pull/38)).
- Arabic translation: [hfip](https://github.com/hfip)
  ([#39](https://github.com/kolbicz/WQFiles/issues/39)).
- Korean translation: [hooray804](https://github.com/hooray804)
- Russian translation: [Reinascape](https://github.com/Reinascape)
  ([#40](https://github.com/kolbicz/WQFiles/pull/40)).
- Vietnamese translation: [romlayvn-93](https://github.com/romlayvn-93)
  ([#62](https://github.com/kolbicz/WQFiles/pull/62)).

WQ Files is GPL-3.0-or-later (see `LICENSE`).
