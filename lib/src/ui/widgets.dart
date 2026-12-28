import 'dart:io';

import 'package:flutter/material.dart';

import '../manga_source.dart';
import 'theme.dart';

/// A cover image, or a lettered tile when there is none.
class Cover extends StatelessWidget {
  const Cover({super.key, required this.url, required this.title, this.radius = 12});

  final String? url;
  final String title;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: HSLColor.fromAHSL(1, (title.hashCode % 360).toDouble(), 0.35, 0.24).toColor(),
      child: Center(
        child: Text(
          title.isEmpty ? '?' : String.fromCharCode(title.runes.first).toUpperCase(),
          style: const TextStyle(fontSize: 34, fontWeight: FontWeight.w800, color: text),
        ),
      ),
    );
    final source = url;
    final placeholder = const ColoredBox(color: paper);
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: source == null
          ? fallback
          : source.startsWith('file://')
          ? Image.file(
              File.fromUri(Uri.parse(source)),
              fit: BoxFit.cover,
              cacheWidth: 512,
              errorBuilder: (_, _, _) => fallback,
            )
          : Image.network(
              source,
              fit: BoxFit.cover,
              cacheWidth: 512,
              headers: {
                if (MangaUrlPolicy.sourceForDocumentOrNull(source) == null && source.contains('webtoon168.com'))
                  'Referer': 'https://god-doujin.com/',
              },
              errorBuilder: (_, _, _) => fallback,
              loadingBuilder: (_, child, progress) => progress == null ? child : placeholder,
            ),
    );
  }
}

/// Cover with a title under it.
class SeriesTile extends StatefulWidget {
  const SeriesTile({
    super.key,
    required this.title,
    required this.coverUrl,
    this.subtitle,
    required this.onTap,
    this.onLongPress,
    this.newChapters = 0,
  });

  final String title;
  final String? coverUrl;
  final String? subtitle;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final int newChapters;

  static const grid = SliverGridDelegateWithMaxCrossAxisExtent(
    maxCrossAxisExtent: 150,
    childAspectRatio: 0.47,
    crossAxisSpacing: 12,
    mainAxisSpacing: 16,
  );

  @override
  State<SeriesTile> createState() => _SeriesTileState();
}

class _SeriesTileState extends State<SeriesTile> {
  var _pressed = false;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedScale(
      scale: _pressed ? 0.97 : 1,
      duration: reduced ? Duration.zero : const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onHighlightChanged: (value) {
          if (_pressed != value) setState(() => _pressed = value);
        },
        borderRadius: BorderRadius.circular(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 0.68,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: Cover(url: widget.coverUrl, title: widget.title),
                  ),
                  if (widget.newChapters > 0)
                    Positioned(
                      top: 6,
                      right: 6,
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(10)),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          child: Text(
                            '${widget.newChapters} new',
                            style: const TextStyle(color: ink, fontSize: 10, fontWeight: FontWeight.w800),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              widget.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (widget.subtitle case final subtitle?)
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: faint, fontSize: 12),
              ),
          ],
        ),
      ),
    );
  }
}

/// Centred explanation for an empty or failed view.
class Notice extends StatelessWidget {
  const Notice({super.key, required this.icon, required this.message, this.action});

  final IconData icon;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 16,
        children: [
          Icon(icon, size: 48, color: faint),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(color: faint),
          ),
          ?action,
        ],
      ),
    ),
  );
}

void showProblem(BuildContext context, String message) => ScaffoldMessenger.of(context)
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(message)));
