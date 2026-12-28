<p align="center"><img src="assets/logo-rounded.png" width="260" alt="Gimme logo"></p>

<h1 align="center">Gimme - iOS Downloader</h1>

<p align="center">Browse anything, tap <b>Download</b>, keep the file. Background downloads, torrents, ZIP stream-extract, Liquid Glass.</p>

<p align="center"><a href="https://github.com/Lazurass/Gimme-iOS/releases">Releases</a> · <a href="https://github.com/Lazurass/Gimme-iOS/issues">Issues</a></p>

A native iOS background downloader with a Liquid Glass interface (neutral
black/white/gray, purple accent). Browse any site in the built-in browser,
tap **Download**, and the file keeps downloading in the background — even if
you leave the app or iOS kills it. Finished files land in the **Library**
tab and in the Files app (Gimme → Downloads, or a folder you pick).
Six icon-only tabs: Browser, Downloads, Library, Store, Torrent, Settings.

## Features

- **Browser tab** — full WKWebView browser: address/search bar (DuckDuckGo
  search for plain queries), back/forward/reload/stop, loading progress,
  bookmarks, history (last 100 pages), start page, long-press a link →
  **Download Link** / Copy Link.
- **Liquid Glass design** — real Liquid Glass (`glassEffect`) on the tab
  bar, toolbars, and header cards on iOS 26+, translucent glass-look
  rows with specular edges (no per-row blur, so scrolling stays fast),
  over a coloured glow backdrop for the glass to refract;
  frosted-material fallback on iOS 17–25. Settings has an **App Color**
  picker (Blue / Purple / Green / Orange / Pink accent, Purple default), an
  **Appearance** style picker (**Liquid Glass** default, **Dark**, **Light**,
  **Purple** solid surfaces), and a Dark / Light / System color-scheme
  control (Dark/Light styles force their scheme; Liquid Glass and Purple
  follow the segmented choice). All persisted and applied immediately.
- **Social downloads** — paste or share a **YouTube, TikTok, Instagram,
  X, or Facebook** post link (or tap Download while browsing one) and
  Gimme resolves it to a quality picker: progressive + higher video-only
  and audio-only options on YouTube, bitrate options on TikTok/X, HD/SD
  on Facebook, video/photo carousels on Instagram. **Spotify** track links
  grab the official 30-second preview clip with artist/title metadata.
  Files are named from the post title, and finished social videos/photos
  also save into your **Photos** library (Settings toggle, on by default;
  audio previews stay in Library). Works from the paste bar, the browser
  Download button, the clipboard watcher, and the share extension.
- **Store tab (IPA repos)** — an App Store for sideload sources: paste
  any AltStore / SideStore / Feather / ESign repo link (`…/repo.json`,
  bare domains and `altstore://` source links work too) and its apps
  appear with icons, subtitles, versions, and sizes. The **FastSign**
  repo (`https://fastsign.dev/repo.json`) comes preloaded. Featured
  apps, search across all sources, per-source filter chips, and an app
  page with screenshots, description, and full version history.
  **GET / IPA** downloads through the normal engine (segmented,
  background, named `AppName-version.ipa`); **Install** hands the IPA
  link to AltStore, SideStore, or Feather when one is installed, and
  otherwise shares an already-downloaded copy or offers download /
  copy-link. Sources persist, refresh with pull-to-refresh, and keep a
  last-good cached copy so the store still browses offline; a source
  that fails shows its real error instead of fake apps.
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
- **Torrent tab (real engine)** — Gimme's own pure-Swift BitTorrent
  engine (no third-party code): import `.torrent` files or paste magnet
  links (hex/base32, metadata fetched from peers via ut_metadata) and
  they actually download — HTTP + UDP trackers, DHT peer discovery,
  peer exchange, rarest-first piece picking, SHA-1 verification of
  every piece, multi-file torrents, pause/resume with on-disk piece
  re-check, upload to peers while downloading, stop on completion.
  Eco / Smart / Turbo / Adaptive caps peers at 20 / 50 / 80 / 50.
  Finished files land in the current download folder. Honest limits:
  TCP peers only (no uTP, no protocol encryption), BitTorrent v1 only
  (v2-only torrents say so), private torrents use trackers only (no
  DHT/PEX), and iOS can suspend the engine in the background — it
  resumes and re-announces on return. Magnet links tapped in the
  browser, pasted in Downloads, or shared to Gimme route here and
  start automatically. Sideload-only feature; it would not pass App
  Store review.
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
- **Segmented speed boost (Download Engine)** — simultaneous connections
  per file: Auto (= 8) / 1 / 2 / 4 / 8 / 16, shown as the threads badge
  and an "N×" chip on segmented rows. Files over 8 MB are probed with a
  one-byte Range request; when the server supports ranges the file splits
  into parallel segment downloads writing into a preallocated partial
  file, with per-segment state persisted so pause/resume and app relaunch
  resume where they left off. 429/503 responses honour `Retry-After` with
  backoff (max 3 retries per segment). Small files, unknown sizes, and
  servers without range support fall back to the background
  single-connection session. Honest background note: segmented downloads
  run in-process (background-task grace period, and the keep-alive toggle
  helps); if iOS kills Gimme they pause and auto-resume on next launch,
  unlike single-connection background downloads which survive being killed.
- **Live Activity** — aggregate download progress on the Lock Screen and
  Dynamic Island (filename or "N downloads", percent, speed, bytes),
  updated about every 2 seconds, ending when downloads finish/pause.
  Requires Live Activities enabled for Gimme; your sideload signer must
  sign the embedded `GimmeWidgets` extension (SideStore/AltStore do).
- **ZIP stream-extract** — Settings → ZIP downloads. Stream-extract
  (default) range-downloads a ZIP file-by-file straight into a folder:
  the archive itself is never stored, so a 20 GB ZIP needs 20 GB free,
  not 40 GB. Or pick download → extract → delete ZIP, or normal.
  Stream-extract needs a server with HTTP Range support, verifies
  CRC-32 per file, and resumes by skipping finished files.
- **Archive extraction** — long-press a completed file → **Extract**.
  Supported: **ZIP / IPA** (stored + deflate, ZIP64), **TAR** (ustar, GNU
  long names, pax paths), **GZ** and **TAR.GZ / TGZ**, **ISO** (ISO9660
  with Joliet long names preferred, Rock Ridge names when present,
  multi-extent files; UDF-only ISOs are not supported), and **RAR**
  (RAR4/RAR5 via UnrarKit, which wraps the official UnRAR engine under
  its license — see below). **7z and Zstandard (.zst) are not supported**
  and say so. Extraction goes to a new folder next to the archive with
  progress + cancel; entry paths are checked against zip-slip traversal
  in every format, symlinks are never created, and password-protected
  archives fail with an honest error (no password prompt yet).
- **Scheduler** — Settings → Scheduler: only download inside a time
  window (default 00:00–07:00). Outside it, new downloads wait as
  **Scheduled** (chip shows the window); **Start Now** overrides per
  download. A 30-second timer plus app-active checks start queued
  downloads when the window opens. Honest limit: iOS can't wake Gimme at
  an exact time if it's been killed — scheduled downloads start when the
  window opens while the app is alive, or on next launch.
- **Duplicate detector** — adding a link that's already downloaded or
  downloading prompts **Download Anyway / Cancel** (paste bar, browser,
  clipboard). Other paths mark the record with a **Duplicate** chip.
  Matches by URL, filename+size, or SHA-256 once computed.
- **Verify checksum** — long-press a completed file → SHA-256 + MD5
  (streamed, with progress), copy buttons, and a paste-expected field
  with match/mismatch. The SHA-256 is stored on the record and feeds the
  duplicate detector.
- **Clipboard watcher** (Settings, on by default) — when you open Gimme
  with a fresh http(s) link or magnet link copied, it offers
  **Download / Open in Browser / Dismiss**, once per link. Checked only
  when the app becomes active (iOS forbids background pasteboard
  polling); iOS may show its paste banner.
- **PDF tools** — long-press a PDF → page count/size + thumbnail strip,
  split into per-page PDFs, extract a page range (e.g. `1-3,5`), rotate
  all pages 90°, re-save a copy (PDFKit has no real compression, so it's
  labelled re-save, not compress), extract text to `.txt`, and merge
  with other PDFs from the download folder. Outputs land in the current
  download folder.
- **Extract audio** — long-press a video → **Extract Audio (.m4a)**
  saves an `.m4a` next to your downloads with progress. iOS has no
  native MP3 encoder, so m4a is the honest format. Videos with no audio
  track say so.
- **Split Video** — Library → **Split Video** (or long-press any video):
  pick from Library/Downloads, Files, or Photos, then split into equal
  parts by length (15s/30s/1 min/90s/3 min/custom) or by number of
  parts, with a part-count and size preview. Parts export in order
  (`name-part1.mp4`, `name-part2.mp4`, …), save to Photos, and are
  always kept in `Split/<name>/` in your download folder.
- **Wi-Fi Transfer** — Library or Settings → starts a local HTTP server
  on port 8080 and shows `http://<phone-ip>:8080` plus a QR code. Any
  device on the same Wi-Fi can download files from your download folder
  or upload files into it. **No password** — anyone on the network can
  use it while the screen is open; it stops when you close the sheet or
  background the app. Only files inside the download folder are served
  (path traversal is blocked).
- **File locker** — long-press a Library file → **Lock File** moves it
  into app-private storage (not visible in the Files app). The Library's
  **Locked** section requires Face ID / passcode to view, open, unlock
  (moves back), or delete. Honest note: this is hiding plus an auth
  gate, **not encryption** — anyone with full device/backup access could
  still read the files.
- **Clean filenames** (Settings, on by default) — on completion,
  `Movie.Name.2024.1080p.WEB-DL.x264.mkv` becomes `Movie Name (2024).mkv`:
  dots/underscores become spaces, release tags (1080p/720p/2160p/WEB-DL/
  BluRay/x264/x265/HEVC/AAC…) are stripped, the year moves into
  parentheses, and episode tags like `S01E02` stay intact. Also available
  manually via long-press → **Clean Name**. Missing extensions are
  restored from the response Content-Type or URL (no more extensionless
  random-token filenames).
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
   and Live Activity widget extensions).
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

## Building

No Mac needed: GitHub Actions (macOS runner) generates the Xcode project with
XcodeGen from `ios/project.yml`, builds unsigned, packages
`Gimme-unsigned.ipa`, and publishes it as a prerelease. Push to `ios/**` or
run the workflow manually.

## Third-party

- **UnrarKit** (https://github.com/abbeycode/UnrarKit, branch `v2.11`,
  via Swift Package Manager) wraps the **UnRAR** source by Alexander
  Roshal under the UnRAR license: free to use for extracting RAR
  archives; the UnRAR source may not be used to recreate the RAR
  compression algorithm. Everything else (ZIP/TAR/GZ/ISO extraction,
  segmented engine, Wi-Fi server) is Gimme's own code on Apple
  frameworks.

