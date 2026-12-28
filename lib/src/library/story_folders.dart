import 'library.dart';

/// A folder created inside a Storage Access Framework tree.
typedef CreatedFolder = ({String treeUri, String uri, String id, String name});

/// Creates a child folder under a tree-roots parent and returns its URI.
///
/// The returned `treeUri` may be a tree-scoped document URI covered by the
/// parent tree grant rather than a separately persisted tree.
typedef FolderCreator = Future<CreatedFolder?> Function(
  String parentTreeUri,
  String name,
);

/// Opens a folder in the platform's file manager where supported.
typedef FolderOpener = Future<bool> Function(String treeUri);

/// Outcome of resolving the automatic download folder for a story.
///
/// [needsChoice] is true only for a new story with no persisted association.
typedef StoryFolderDecision = ({
  bool needsChoice,
  ({String uri, String name})? destination,
});

/// What the reader picked in the story-organization dialog.
enum StoryFolderAction { createFolder, useMainFolder }

/// Asks the reader how a new story should be organized before downloading.
typedef StoryFolderChooser =
    Future<StoryFolderAction?> Function(Series series);

const storyFolderMimeType = 'vnd.android.document/directory';

final _invalidFolderCharacters = RegExp(r'[\\/:*?"<>|\x00-\x1f]');

/// Turns a story title into a safe display name for a filesystem folder.
///
/// Invalid filesystem characters become spaces, whitespace is collapsed,
/// trailing dots/spaces are removed and the result is bounded in length.
String sanitizeDownloadFolderName(
  String title, {
  String fallback = 'Story',
  int maxLength = 80,
}) {
  final cleaned = title
      .replaceAll(_invalidFolderCharacters, ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');
  final clipped = cleaned.length > maxLength
      ? cleaned.substring(0, maxLength).trim().replaceAll(RegExp(r'[. ]+$'), '')
      : cleaned;
  if (clipped.isEmpty || clipped == '.' || clipped == '..') return fallback;
  return clipped;
}

/// Picks a folder name that does not collide with [existingNames].
///
/// Collisions are compared case-insensitively and receive a ` (2)`, ` (3)`…
/// suffix without exceeding [maxLength].
String uniqueDownloadFolderName(
  String desired,
  Iterable<String> existingNames, {
  int maxLength = 80,
}) {
  final taken = {for (final name in existingNames) name.trim().toLowerCase()};
  if (!taken.contains(desired.trim().toLowerCase())) return desired;
  var suffix = 2;
  while (true) {
    final marker = ' ($suffix)';
    final room = maxLength - marker.length;
    var base = desired;
    if (base.length > room) {
      base = base.substring(0, room).trim().replaceAll(RegExp(r'[. ]+$'), '');
    }
    if (base.isEmpty) base = 'Story';
    final candidate = '$base$marker';
    if (!taken.contains(candidate.toLowerCase())) return candidate;
    suffix++;
  }
}

/// True when [name] is usable as-is as a SAF display name.
bool isValidDownloadFolderName(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') return false;
  if (_invalidFolderCharacters.hasMatch(trimmed)) return false;
  if (trimmed.endsWith('.') || trimmed.endsWith(' ')) return false;
  return trimmed.length <= 120;
}
