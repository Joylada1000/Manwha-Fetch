# Panelist (Flutter)

Find a series (Discover across MangaDex, Go-Manga and Up-Manga, or a link from any supported
source), download chapters as CBZ or PDF into a folder you choose, and read them in the app.

Android only (`com.joylada.panelist`). The app is Dart and Flutter; the small Kotlin layer in
`android/` exists only because Android's folder access, job scheduling, notifications and image
decoding have no Dart API.

```sh
flutter test
flutter build apk --debug
```

Some tests also use `magick`, and `pdfinfo` / `pdftoppm` / `unzip` when present.

## Downloads

On first launch the app asks for a Main Download Folder before opening Home. You can create a
new folder under a parent or pick an existing folder. The choice is persisted and checked on
every launch; if access is revoked, the app asks for a replacement without clearing the old
setting or touching existing downloads.

- **Story folders:** the first download for a story asks `Organize your download?` with
  **Create Folder** or **Use Main Folder**. A dedicated folder uses the sanitized story title,
  handles duplicate names safely, and gets a real JPEG `cover.jpg` when missing (an existing
  `cover.jpg` is never overwritten and cover failures never block chapter downloads). The
  association is keyed to the stable story URL, reused for later chapters and saved across
  restarts.
- **Settings > Storage:** shows the current Main Download Folder and its accessibility, with
  **Change Main Download Folder**, **Validate folder access**, and **Open folder** where the
  device supports it. Changing the main folder does not move, delete or modify existing
  downloads; existing story associations stay attached where still accessible.

Each queued series takes one of 12 slots. A slot has its own manifest folder and Android job,
so it keeps the single-batch guarantees; one lock serializes writes to the chosen folder.
Every series is scheduled as soon as it is added (Android 14 refuses new download jobs from a
background app) and waits inside its job until fewer than "Series at once" are transferring.
Turns are granted in the order jobs start, which after a restart may not be the order added.

## Chapter management

- **Rename story:** open a story's details page and tap the edit icon in the app
  bar. When the story has one dedicated folder, the folder itself is renamed and
  downloaded chapter links (and local-library progress) are relinked. The folder
  is left unchanged if the name collides, the folder is shared with another
  story, it is split across several destination folders, or a download for that
  story is active. Saved stories with no folder on disk only change their title.
  Empty names are rejected; two stories may share a display name without merging
  their data.
- **Rename chapter:** open a downloaded series and use the rename icon next to a
  chapter. The chosen file name is applied through Storage Access Framework and
  persisted; the chapter's reading progress, bookmarks and identity are kept.
- **Destination:** the download bar shows where chapters will land. **Change**
  picks a folder for that batch only; the Settings default stays untouched, and
  existing downloads are never moved.

## Reading

A chapter is unpacked once, then reader content opens as soon as page metadata
is ready instead of waiting for every page to decode. A prioritized window
decodes the current page first, then pages ahead in the reading direction and a
small look-behind, using two bounded workers. Decoded images stay in a
device-tiered RAM budget (48 MiB on low-RAM devices, 96 MiB up to 4 GB total
memory, 128 MiB otherwise); when full, the page farthest from the current one
is evicted first. Page metadata (ratio and source dimensions) is persisted in
`sizes.txt` beside the cached pages and missing pages are probed in one batched
native call. Decode sizes are clamped to the source dimensions, so low-resolution
scans are never upscaled into larger bitmaps.

Pages waiting on the window show a dark placeholder; pages that fail to decode
fall back to lazy file images instead of crashing. Pending pages are not
duplicated by disk prefetch: only failed fallback pages are preloaded ahead of
the reader position (three pages in continuous mode, two in one-page mode) and
kept inside a bounded window. One-page mode keeps adjacent pages built for
smoother swipes. File-image providers are evicted by their resolved cache key,
and Flutter's shared image cache is capped at 32 MiB. Android memory-pressure
notifications trim both the RAM window and fallback providers around the current
page. Held images are released when the reader closes or changes chapter.

Near the start or end of a chapter (within five pages), the reader warms one
adjacent downloaded chapter in the background: its pages are unpacked and page
metadata is probed, sharing in-flight work with a normal open.

## Performance

- Library persistence (JSON encode + disk write) runs on a background isolate,
  serialized; reading progress records never block the UI thread.
- Screens rebuild only when visible download state actually changes, not on
  every queue poll.
- Chapter unpacking and PDF page rendering run off the UI isolate; CBZ pages
  stream from the archive to disk in natural, case-insensitive name order.
  Reader pages are decoded on demand at display size into a bounded, prioritized
  RAM window, while failed pages use preloaded disk images evicted around the
  reading window.
- Page metadata is resolved in one native batch per chapter and persisted for
  later opens.
- Reader page changes update only the progress/page notifier, not the whole
  reader; scroll progress writes are debounced and flushed at scroll end.

## Reader controls

The reader's top and bottom bars hide after three seconds without reader activity. While
they are hidden, one or two taps do nothing; three taps inside 500 ms bring the bars
back. Three quick taps while the bars are visible still dismiss them immediately.

## Library covers

Open a series from the Library and tap **Add cover** to choose an image from the device.
For a story with one dedicated folder, the image is converted to a real JPEG and replaces
that folder's `cover.jpg`; stale `cover.png`/`cover.webp` aliases are removed so other apps
see the new cover. The old cover is restored if the replacement fails. Stories without a
folder (or whose folder is shared) keep an app-only private cover. Tap **Change cover** to
replace it. Local folder rescans and source refreshes keep the chosen cover.

## Compression

Settings > Compression controls new CBZ downloads:

- **Original** keeps downloaded image bytes unchanged, with no WebP conversion.
- **WebP** converts CBZ pages to lossy WebP at quality 80, preserving page order and
  dimensions. It stores `.webp` entries in a standard CBZ, replacing the original
  archive only after conversion and archive validation succeed. If conversion fails,
  the readable original CBZ is kept. PDFs and already downloaded chapters are not
  converted.

WebP settings and archive conventions follow reCBZ2 (GPL-3.0), using Android's native
`Bitmap` encoder instead of bundling Python/Pillow. Android controls the encoder's internal
compression method. See `THIRD_PARTY_NOTICES.md` and `LICENSES/reCBZ2-GPL-3.0.txt`.

## Layout

- `lib/src/` is the download engine, plain Dart: parsers, URL policy, page transfer,
  packaging, safe publication, scheduling state and the batch runner.
- `lib/src/library/` is the shelf, reading progress, catalog lookup and page unpacking.
- `lib/src/ui/` is the Library, Discover, Downloads, series and reader screens.
- `lib/src/android/platform.dart` and `android/app/src/main/kotlin/` are the bridge to what
  Dart cannot do: the Storage Access Framework, image decoding, raster PDF, job scheduling
  and notifications.

The process has one Flutter engine (`AppEngine`). The activity draws it, and background
jobs start it without a view.

## Version notes

- **0.2.13:** Long-pressing any Library cover opens a three-action menu: **Link Website**,
  **Rename**, and **Change Cover**. Link Website searches the existing Discover sources or
  accepts a pasted source link, confirms the match, and stores the website relationship
  separately from real downloads. You can manually mark chapters as downloaded elsewhere,
  refresh the website chapter list, see newly detected chapters, mark updates seen, change
  websites, or unlink. Manual marks use the story's stable library ID, survive rescans,
  relinking, restarts, and cache clearing, and never auto-mark the linked chapter list or
  replace existing downloaded files. Matching prefers stable chapter IDs and canonical URLs,
  with number-only fallback for local libraries only when numbering is compatible and
  unambiguous. Combined downloaded counts and status labels show both file and manual
  origins, while reading, deleting, and renaming remain tied to real files.
- **0.2.12:** Discover now has a sliding source selector for MangaDex, Go-Manga and
  Up-Manga. MangaDex keeps its API search and language filter; Go-Manga and Up-Manga
  search and browse their public HTML catalogs with the same pagination, retry and
  dedupe flow. Pasted links still open supported stories. Series opened from Discover
  hide Rename story and Change cover, and offer Download story cover to save the source
  cover image to device Downloads; Library keeps both story actions. Startup shows
  an animated Panelist loading screen while the engine initializes, then crossfades
  into the app with reduced-motion support.
- **0.2.10:** MangaDex chapter language setting (Settings > MangaDex, default
  English; used for new searches and series), Discover search pagination with
  Load more, retry and dedupe, and bounded chapter-feed retries with explicit
  failures for incomplete, repeated or malformed feeds. Rate-limit cooldowns
  are preserved and HTTP 429 responses are not retried.
- **0.2.9:** prioritized bounded RAM page window opens content before full decode,
  device-tiered memory budgets, batched and persisted page metadata (`sizes.txt`),
  decode-size clamping, natural CBZ page ordering, streaming CBZ extraction,
  adjacent-chapter warm-up, memory-pressure trimming and a capped Flutter image cache.
