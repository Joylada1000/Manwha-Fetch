# Panelist (Flutter)

Find a series (MangaDex search, or a link from any supported source), download chapters as
CBZ or PDF into a folder you choose, and read them in the app.

Android only (`com.joylada.panelist`). The app is Dart and Flutter; the small Kotlin layer in
`android/` exists only because Android's folder access, job scheduling, notifications and image
decoding have no Dart API.

```sh
flutter test
flutter build apk --debug
```

Some tests also use `magick`, and `pdfinfo` / `pdftoppm` / `unzip` when present.

## Downloads

Each queued series takes one of 12 slots. A slot has its own manifest folder and Android job,
so it keeps the single-batch guarantees; one lock serializes writes to the chosen folder.
Every series is scheduled as soon as it is added (Android 14 refuses new download jobs from a
background app) and waits inside its job until fewer than "Series at once" are transferring.
Turns are granted in the order jobs start, which after a restart may not be the order added.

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
