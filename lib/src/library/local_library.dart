import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../chapter.dart';
import '../chapter_number.dart';
import '../publication.dart';
import 'library.dart';

/// Lists [folderId]'s children in [treeUri], or the root when null.
typedef LocalFolderLister = Future<List<SafDocument>> Function(String treeUri, String? folderId);

/// Copies a SAF document to a private file.
typedef LocalDocumentCopier = Future<void> Function(String uri, String path);

/// Scans a Mihon-style local library:
/// `<root>/<Manga Title>/{cover.jpg, Chapter 001.cbz, ...}`.
class LocalLibrary {
  LocalLibrary({required this.list, required this.copyDocument, required this.coverCache});

  final LocalFolderLister list;
  final LocalDocumentCopier copyDocument;
  final Directory coverCache;

  static const _directoryMime = 'vnd.android.document/directory';
  static const _coverNames = ['cover.jpg', 'cover.jpeg', 'cover.png', 'cover.webp'];
  static final _number = RegExp(r'(\d+(?:\.\d+)?)');

  Future<List<Series>> scan(String treeUri) async {
    final root = await list(treeUri, null);
    final found = <Series>[];
    for (final folder in root.where(_isDirectory)) {
      final entries = await list(treeUri, folder.id);
      final files = entries.where((it) => !_isDirectory(it) && _isChapter(it.name)).toList()
        ..sort((a, b) => _compareChapters(a.name, b.name));
      if (files.isEmpty) continue;
      String? coverUrl;
      final cover = _cover(entries);
      if (cover != null) {
        try {
          coverUrl = await _cacheCover(cover);
        } catch (_) {
          // A broken cover should not hide the readable chapters.
        }
      }
      final title = folder.name.trim().isEmpty ? 'Untitled' : folder.name;
      final chapters = [
        for (final file in files)
          MangaChapter(
            title: p.basenameWithoutExtension(file.name),
            url: 'local://chapter/${Uri.encodeComponent(file.id)}',
            number: _chapterNumber(file.name),
            storyName: title,
          ),
      ];
      found.add(
        Series(
          url: localSeriesUrl(folder.id),
          title: title,
          coverUrl: coverUrl,
          chapters: chapters,
          folders: [
            SeriesFolder(treeUri: treeUri, id: folder.id, uri: folder.uri, name: folder.name, treeRoot: false),
          ],
          downloads: {for (var i = 0; i < files.length; i++) chapters[i].url: (uri: files[i].uri, name: files[i].name)},
          saved: true,
        ),
      );
    }
    found.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return found;
  }

  static bool _isDirectory(SafDocument document) => document.metadata['mime_type'] == _directoryMime;

  static bool _isChapter(String name) {
    final extension = p.extension(name).toLowerCase();
    return extension == '.cbz' || extension == '.zip';
  }

  static SafDocument? _cover(List<SafDocument> entries) {
    for (final name in _coverNames) {
      final match = entries.where((it) => !_isDirectory(it) && it.name.toLowerCase() == name).firstOrNull;
      if (match != null) return match;
    }
    return null;
  }

  static ChapterNumber? _chapterNumber(String name) {
    final match = _number.firstMatch(p.basenameWithoutExtension(name));
    return match == null ? null : ChapterNumber.tryParse(match.group(1));
  }

  static int _compareChapters(String a, String b) {
    final left = _chapterNumber(a);
    final right = _chapterNumber(b);
    if (left != null && right != null) {
      final byNumber = left.compareTo(right);
      if (byNumber != 0) return byNumber;
    }
    final byName = a.toLowerCase().compareTo(b.toLowerCase());
    return byName != 0 ? byName : a.compareTo(b);
  }

  Future<String> _cacheCover(SafDocument cover) async {
    coverCache.createSync(recursive: true);
    final extension = p.extension(cover.name).toLowerCase();
    final file = File(
      p.join(coverCache.path, '${sha1.convert(cover.uri.codeUnits)}${extension.isEmpty ? '.jpg' : extension}'),
    );
    if (!file.existsSync() || (cover.size != null && file.lengthSync() != cover.size)) {
      await copyDocument(cover.uri, file.path);
    }
    return Uri.file(file.path).toString();
  }
}
