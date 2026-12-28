import 'package:flutter/material.dart';

import '../library/library.dart';
import 'theme.dart';
import 'widgets.dart';

enum LibraryStoryAction { linkWebsite, rename, changeCover }

/// Modal story context menu. Returns the chosen action only; callers run the
/// existing Rename/Change Cover flows after the menu has dismissed.
Future<LibraryStoryAction?> showLibraryStoryMenu(BuildContext context, Series series) =>
    showGeneralDialog<LibraryStoryAction>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Dismiss story menu',
      barrierColor: Colors.black.withValues(alpha: 0.58),
      transitionDuration: const Duration(milliseconds: 210),
      pageBuilder: (context, animation, secondaryAnimation) => _LibraryStoryMenu(series),
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        if (MediaQuery.disableAnimationsOf(context)) return child;
        final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween(begin: const Offset(0, 0.06), end: Offset.zero).animate(curved),
            child: ScaleTransition(
              scale: Tween(begin: 0.97, end: 1.0).animate(curved),
              alignment: Alignment.bottomCenter,
              child: child,
            ),
          ),
        );
      },
    );

class _LibraryStoryMenu extends StatelessWidget {
  const _LibraryStoryMenu(this.series);

  final Series series;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Material(
            key: const ValueKey('library-story-menu'),
            color: paper,
            elevation: 16,
            shadowColor: Colors.black,
            borderRadius: BorderRadius.circular(28),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    spacing: 14,
                    children: [
                      SizedBox(
                        width: 48,
                        height: 68,
                        child: Cover(url: series.displayCoverUrl, title: series.title, radius: 8),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 4,
                          children: [
                            Text(
                              series.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 17),
                            ),
                            Text(
                              series.websiteLink == null ? 'Story options' : 'Linked to ${series.websiteLink!.title}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: faint, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Divider(color: line, height: 1),
                  _MenuAction(
                    key: const ValueKey('library-action-link'),
                    icon: Icons.link,
                    label: 'Link Website',
                    subtitle: series.websiteLink == null
                        ? 'Find this story on a manga website'
                        : 'Manage linked chapters and updates',
                    onTap: () => Navigator.pop(context, LibraryStoryAction.linkWebsite),
                  ),
                  _MenuAction(
                    key: const ValueKey('library-action-rename'),
                    icon: Icons.edit_outlined,
                    label: 'Rename',
                    onTap: () => Navigator.pop(context, LibraryStoryAction.rename),
                  ),
                  _MenuAction(
                    key: const ValueKey('library-action-cover'),
                    icon: Icons.add_photo_alternate_outlined,
                    label: 'Change Cover',
                    onTap: () => Navigator.pop(context, LibraryStoryAction.changeCover),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _MenuAction extends StatelessWidget {
  const _MenuAction({super.key, required this.icon, required this.label, required this.onTap, this.subtitle});

  final IconData icon;
  final String label;
  final String? subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
    minTileHeight: 54,
    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    leading: Icon(icon, color: accent),
    title: Text(label, style: const TextStyle(fontWeight: FontWeight.w700)),
    subtitle: subtitle == null ? null : Text(subtitle!, style: const TextStyle(color: faint, fontSize: 12)),
    onTap: onTap,
  );
}
