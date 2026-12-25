# Gimme

A native iOS background downloader with a Liquid Glass interface (neutral
black/white/gray, purple accent). Browse any site in the built-in browser,
tap **Download**, and the file keeps downloading in the background — even if
you leave the app or iOS kills it. Finished files land in the **Library**
tab and in the Files app (Gimme → Downloads, or a folder you pick).
Five icon-only tabs: Browser, Downloads, Library, Torrent, Settings.

## Features

- **Browser tab** — full WKWebView browser: address/search bar (DuckDuckGo
  search for plain queries), back/forward/reload/stop, loading progress,
  bookmarks, history (last 100 pages), start page, long-press a link →
  **Download Link** / Copy Link.
- **Liquid Glass design** — real Liquid Glass surfaces on iOS 26+,
  frosted-material fallback on iOS 17–25. Settings has an **App Color**
  picker (Blue / Purple / Green / Orange / Pink accent, Purple default), an
  **Appearance** style picker (**Liquid Glass** default, **Dark**, **Light**,
  **Purple** solid surfaces), and a Dark / Light / System color-scheme
  control (Dark/Light styles force their scheme; Liquid Glass and Purple
  follow the segmented choice). All persisted and applied immediately.
- **Big purple Download button** — scans the current page for videos, audio,
  and file links, lists what it found, and lets you pick one (or download the
  page link itself). Tapping a download link in the page is also intercepted
  automatically (attachment responses and file types the browser can't show).
- **Logged-in downloads work** — when you download from the browser, Gimme
  attaches that site's cookies, the page as Referer, and the browser
  User-Agent to the background download. Those headers are stored only in
  Gimme's own Documents folder on your device (inside `downloads.json`) so
  pause/resume/retry keep working. Clear them anytime via Settings →
  Clear Cookies & Cache (note: already-queued downloads keep the headers they
  were created with until you delete them).
- **Downloads tab** — big glass paste bar (link icon pastes the clipboard,
  round arrow button starts; magnet links route to the Torrent tab), then
  **Transfers**: queue with progress %, size, and speed; pause/resume (real
  resume data when the server supports it), cancel, retry,
  swipe/context-menu delete, rename, share, search, sort (newest/name/size),
  All / Active / Completed / Paused / Failed filter chips with counts,
  select-all-completed delete, clear completed. Folder button opens the
  download folder in the Files app.
- **Statistics cards** — two big glass cards at the top of Downloads:
  **Storage** (available space, remaining bytes across active/queued
  downloads, size stored in Gimme; warns when queued downloads won't fit,
  and downloads with a known size are blocked up front if they exceed free
  space) and **Total Speed** (live summed speed, threads badge, overall
  progress line, Active/Completed/Files tiles), plus a compact row with
  failed count, all-time total downloaded (persisted counter, survives
  deleting records), and a mini bar chart of completions per day for the
  last 7 days.
- **Library tab** — where finished downloads stay: grid of glass cards with
  image/video thumbnails (icon tiles for audio/docs/archives), category
  chips (All / Videos / Images / Audio / Docs / Other) with counts, search,
  sort, tap to play/preview, long-press to share/rename/copy link/delete.
  It also scans the current download folder, so files copied there in the
  Files app (or left after deleting a record) show up too.
- **Changeable download folder** — Settings → Download folder → **Choose
  folder…** picks any folder in Files (iCloud Drive or On My iPhone);
  Gimme remembers it via a security-scoped bookmark (iOS sandbox rules) and
  saves finished downloads there. **Reset to default** goes back to
  Gimme → Downloads. If the picked folder ever becomes unreachable, Gimme
  falls back to the default folder so files are never lost. Library always
  shows the current folder.
- **Torrent tab (queue stage)** — import `.torrent` files (parsed properly:
  name, total size, file count, SHA-1 infohash of the raw info dict) or
  paste magnet links (hex or base32 infohash, display name, trackers);
  Eco / Smart / Turbo / Adaptive mode picker stored for the engine.
  Magnet links tapped in the browser, pasted in Downloads, or shared to
  Gimme route here automatically. **Honest status: there is no BitTorrent
  engine yet** — LibTorrent-Swift has no SPM package, so integrating it as
  an Xcode subproject is a later CI stage. Torrents queue up at 0% (pause/
  resume/delete work) and nothing pretends to download. When the engine
  lands: torrents share pieces with peers during download and stop on
  completion, and iOS can suspend the engine in the background.
  Sideload-only feature; it would not pass App Store review.
- **True background downloads** — `URLSessionConfiguration.background`, so
  downloads survive backgrounding and the app being killed; the list is
  persisted and reconciled on relaunch. Local notification + haptic when a
  download finishes or fails; app/tab badge shows active count.
- **Built-in player** — tap a finished video/audio file to play it in-app;
  images and documents open in QuickLook; share sheet for everything.
- **Share extension** — share a link from Safari or any app → **Gimme** and
  the download starts. (Uses the URL scheme below; no app group, so sideload
  signing stays simple.)
- **Settings tab** — app color, appearance style + color scheme, allow
  cellular downloads, max simultaneous downloads (1–5, extras queue),
  notifications on/off, download folder picker, background keep-alive
  (below), clear cookies/cache/history, storage, version.
- **Download Engine setting** — simultaneous connections per file:
  Auto / 1 / 2 / 4 / 8 / 16 (shown as the threads badge on the Total Speed
  card). Honest footnote: today this sets `httpMaximumConnectionsPerHost`
  and applies after restarting Gimme; true segmented range downloading
  ("Smart Turbo" piece splitting) is a later engine stage, not in this
  build.
- **Background keep-alive (optional, off by default)** — uses location
  updates (`UIBackgroundModes: location`, Always authorization, ~100 m
  accuracy) to keep the Gimme process awake in the background so the queue
  and speeds stay live. Honest trade-offs: background URLSession downloads
  already continue without it, it uses more battery, and it would not pass
  App Store review — sideload only. Your location is discarded in the
  delegate callback: never stored, logged, or sent anywhere.
- **Files app** — finished files are visible under Gimme → Downloads.

## Install (sideload)

1. Download `Gimme-unsigned.ipa` from this repo's Releases
   ("Gimme BETA (build N)").
2. Install it with **SideStore** or **AltStore** using your own Apple ID
   (the IPA is unsigned; your sideload tool re-signs it, including the share
   extension).
3. First download will ask for notification permission — allow it if you want
   "download complete" alerts.

Requires iOS 17 or newer.

## URL scheme

```
gimme://download?url=<percent-encoded direct link>
gimme://torrent?magnet=<percent-encoded magnet link>
```

Example: `gimme://download?url=https%3A%2F%2Fexample.com%2Ffile.zip`

Opens Gimme and starts that download. This is also how the share extension
hands links to the app.

## Limits (honest ones)

- **Direct file links only.** Gimme downloads files; it does not rip streams.
  DRM and `blob:`/segmented streams (Netflix, Spotify, most big streaming
  sites, many "video downloader" bait pages) can't be grabbed — Gimme tells
  you instead of faking it.
- Some sites hide their real file URLs behind JavaScript players or one-time
  tokens; if the Download scan finds nothing, that site is one of those.
- Pause/resume needs server range support; without it, resume restarts the
  file from zero.
- If a site's login session expires, a queued/paused download from it may
  fail with HTTP 401/403 — reopen the site in the browser, log in again, and
  start it fresh.

## Not included (possible v2)

- **Cloud connectors (Google Drive / Dropbox upload)** — deliberately left
  out: they need your own OAuth/API credentials registered with Google/
  Dropbox, which can't be baked into a sideloaded IPA for someone else.
  Possible later if you register your own API app.

## Building

No Mac needed: GitHub Actions (macOS runner) generates the Xcode project with
XcodeGen from `ios/project.yml`, builds unsigned, packages
`Gimme-unsigned.ipa`, and publishes it as a prerelease. Push to `ios/**` or
run the workflow manually.
