# Third-party notices

## reCBZ2

Compression settings and archive conventions follow the WebP mode of
[reCBZ2](https://github.com/BelardoA/reCBZ2) (`WebpLossy`):

- lossy WebP, quality 80
- original image dimensions, no grayscale conversion
- `.webp` page names, stored ZIP entries, archive comment `repacked with reCBZ`

This app uses Android's native `Bitmap` WebP encoder and Dart ZIP code rather than
bundling or executing reCBZ2's Python/Pillow code. Android's encoder controls its internal
compression method rather than exposing reCBZ2's `method` setting. reCBZ2 is licensed under the
GNU General Public License version 3.0; a copy is included at
`LICENSES/reCBZ2-GPL-3.0.txt`.

The app's source is distributed in this project alongside the license notice so
that recipients can review and rebuild the corresponding implementation.
