import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'batch_model.dart';
import 'chapter_file_names.dart';
import 'failures.dart';

/// Durability primitives, replaceable in tests.
class ManifestIo {
  const ManifestIo();

  /// `flushSync` is fsync on Android.
  void sync(RandomAccessFile file) => file.flushSync();
  void rename(File source, String destination) => source.renameSync(destination);
  void delete(File file) => file.deleteSync();
}

/// One app-private manifest is the batch record and the active-owner guard.
///
/// Every method is synchronous, so no other work can interleave with a commit.
class BatchStore {
  BatchStore(this.root, [this._io = const ManifestIo()]);

  static const _manifestName = 'manifest.json';
  static const _tempName = 'manifest.json.tmp';
  static const _legacySchema = 1;
  static const _schemaWithConcurrency = 6;

  final Directory root;
  final ManifestIo _io;

  BatchManifest? read(String batchId) {
    _requireSafeBatchId(batchId);
    final directory = Directory(p.join(root.path, batchId));
    final file = File(p.join(directory.path, _manifestName));
    return file.existsSync() ? _readFinal(directory, file) : null;
  }

  List<BatchManifest> readAll() {
    if (!root.existsSync()) return [];
    return [
      for (final directory in root.listSync().whereType<Directory>())
        if (File(p.join(directory.path, _manifestName)) case final file when file.existsSync())
          _readFinal(directory, file),
    ];
  }

  /// When the batch last changed.
  DateTime modified(String batchId) => File(p.join(root.path, batchId, _manifestName)).statSync().modified;

  void save(BatchManifest manifest) {
    _requireSafeBatchId(manifest.batchId);
    require(manifest.schemaVersion == batchManifestSchemaVersion, 'Unsupported batch manifest schema.');
    final directory = Directory(p.join(root.path, manifest.batchId))..createSync(recursive: true);
    final temp = File(p.join(directory.path, _tempName));
    try {
      final file = temp.openSync(mode: FileMode.write);
      try {
        file.writeStringSync(jsonEncode(manifest.toJson()));
        _io.sync(file);
      } finally {
        file.closeSync();
      }
      _io.rename(temp, p.join(directory.path, _manifestName));
    } catch (_) {
      if (temp.existsSync()) _io.delete(temp);
      rethrow;
    }
  }

  BatchManifest _readFinal(Directory directory, File file) {
    final BatchManifest manifest;
    try {
      manifest = _decode(file.readAsStringSync());
    } on IoFailure {
      rethrow;
    } catch (failure) {
      // Malformed JSON and wrong field types alike.
      throw IoFailure('Batch manifest is malformed.', failure);
    }
    if (manifest.batchId != p.basename(directory.path)) {
      throw const IoFailure('Batch manifest identity does not match its directory.');
    }
    final staleTemp = File(p.join(directory.path, _tempName));
    if (staleTemp.existsSync()) _io.delete(staleTemp);
    return manifest;
  }

  BatchManifest _decode(String text) {
    final json = jsonDecode(text) as Map<String, Object?>;
    final schemaVersion = json['schemaVersion'] as int? ?? _legacySchema;
    if (schemaVersion < _legacySchema || schemaVersion > batchManifestSchemaVersion) {
      throw const IoFailure('Unsupported batch manifest schema.');
    }
    var concurrency = 1;
    if (schemaVersion >= _schemaWithConcurrency) {
      final value = json['chapterConcurrency'];
      if (value is! int || value < 1 || value > 4) {
        throw const IoFailure('Batch manifest has invalid chapter concurrency.');
      }
      concurrency = value;
    }
    final storyUrl = json['storyUrl'] as String;
    return BatchManifest(
      batchId: json['batchId'] as String,
      storyUrl: storyUrl,
      storyName: _optional(json['storyName']) ?? ChapterFileNames.storyNameFromUrl(storyUrl),
      outputFormat: json['outputFormat'] as String,
      destinationUri: json['destinationUri'] as String,
      chapters: [for (final item in json['chapters'] as List) _decodeChapter(item as Map<String, Object?>)],
      state: BatchState.values.firstWhere((it) => it.wireName == json['state']),
      ownsActiveSlot: json['ownsActiveSlot'] as bool,
      schedulerBranch: SchedulerBranch.values.firstWhere((it) => it.wireName == json['schedulerBranch']),
      schedulerIdentity: json['schedulerIdentity'] as String,
      scheduleAttempts: json['scheduleAttempts'] as int,
      error: _optional(json['error']),
      sourceWorkBatchId: _optional(json['sourceWorkBatchId']),
      chapterConcurrency: concurrency,
    );
  }

  BatchChapterRecord _decodeChapter(Map<String, Object?> item) {
    final wireState = item['state'] ?? ChapterRunState.queued.wireName;
    final state = ChapterRunState.values.where((it) => it.wireName == wireState).firstOrNull;
    if (state == null) throw const IoFailure('Batch manifest has an invalid chapter state.');
    final wireKind = _optional(item['failureKind']);
    final credits = item['scanlationGroupCredits'];
    return BatchChapterRecord(
      title: item['title'] as String,
      url: item['url'] as String,
      number: _optional(item['number']),
      state: state,
      workDirectory: _optional(item['workDirectory']),
      packagePath: _optional(item['packagePath']),
      publicationStateJson: _optional(item['publicationStateJson']),
      error: _optional(item['error']),
      publishedUri: _optional(item['publishedUri']),
      publishedName: _optional(item['publishedName']),
      publishedLength: item['publishedLength'] as int?,
      publishedSha256: _optional(item['publishedSha256']),
      pagesCompleted: item['pagesCompleted'] as int? ?? 0,
      totalPages: item['totalPages'] as int?,
      retryCleanupPending: item['retryCleanupPending'] as bool? ?? false,
      failureKind: wireKind != null
          ? BatchFailureKind.values.firstWhere(
              (it) => it.wireName == wireKind,
              orElse: () => BatchFailureKind.retryable,
            )
          : switch (state) {
              ChapterRunState.failed => BatchFailureKind.retryable,
              ChapterRunState.cancelled => BatchFailureKind.cancelled,
              _ => null,
            },
      mangaDexChapterId: _optional(item['mangaDexChapterId']),
      scanlationGroupCredits: credits is List
          ? [
              for (final credit in credits)
                if (credit.toString().trim() case final text when text.isNotEmpty) text,
            ]
          : const [],
    );
  }

  static String? _optional(Object? value) => value is String && value.isNotEmpty ? value : null;

  static void _requireSafeBatchId(String batchId) => require(
    batchId.trim().isNotEmpty && batchId != '.' && batchId != '..' && p.basename(batchId) == batchId,
    'Batch ID is invalid.',
  );
}
