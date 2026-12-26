import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'batch_cancellation.dart';
import 'chapter_file_names.dart';
import 'failures.dart';
import 'random_id.dart';

/// One document in the destination folder. [metadata] holds every other provider column.
class SafDocument {
  const SafDocument({required this.uri, required this.id, required this.name, this.size, this.metadata = const {}});

  factory SafDocument.fromJson(Map<Object?, Object?> json) => SafDocument(
    uri: json['uri'] as String,
    id: json['id'] as String,
    name: json['name'] as String,
    size: json['size'] as int?,
    metadata: (json['metadata'] as Map? ?? const {}).cast<String, String?>(),
  );

  final String uri;
  final String id;
  final String name;
  final int? size;
  final Map<String, String?> metadata;

  Map<String, Object?> toJson() => {'uri': uri, 'id': id, 'name': name, 'size': size, 'metadata': metadata};

  bool sameIdentity(SafDocument other) => uri == other.uri && id == other.id;
  bool sharesIdentity(SafDocument other) => uri == other.uri || id == other.id;

  @override
  bool operator ==(Object other) =>
      other is SafDocument &&
      uri == other.uri &&
      id == other.id &&
      name == other.name &&
      size == other.size &&
      metadata.length == other.metadata.length &&
      metadata.entries.every((it) => other.metadata.containsKey(it.key) && other.metadata[it.key] == it.value);

  @override
  int get hashCode => Object.hash(uri, id, name, size);

  @override
  String toString() => 'SafDocument($id, $name, $size)';
}

abstract interface class DocumentSink {
  Future<void> add(Uint8List bytes);
  Future<void> close();
}

abstract interface class SafDocumentTree {
  Future<List<SafDocument>> list();
  Future<SafDocument?> create(String name, String mimeType);
  Future<DocumentSink?> openWrite(SafDocument document);
  Future<Stream<List<int>>?> openRead(SafDocument document);
  Future<SafDocument?> rename(SafDocument document, String name);
  Future<bool> delete(SafDocument document);
}

enum PublicationState {
  createPending('CREATE_PENDING'),
  writing('WRITING'),
  readyToRename('READY_TO_RENAME'),
  cleanupPending('CLEANUP_PENDING'),
  complete('COMPLETE');

  const PublicationState(this.wireName);
  final String wireName;
}

class PublicationRecord {
  const PublicationRecord({
    required this.token,
    required this.state,
    required this.snapshot,
    required this.partialName,
    this.createdUri,
    this.createdId,
    required this.expectedName,
    required this.expectedLength,
    required this.expectedSha256,
    this.finalUri,
  });

  factory PublicationRecord.decode(String text) {
    final json = jsonDecode(text) as Map<String, Object?>;
    String? optional(String key) => switch (json[key]) {
      final String value when value.isNotEmpty => value,
      _ => null,
    };
    return PublicationRecord(
      token: json['token'] as String,
      state: PublicationState.values.firstWhere((it) => it.wireName == json['state']),
      snapshot: [for (final item in json['snapshot'] as List) SafDocument.fromJson(item as Map)],
      partialName: json['partialName'] as String,
      createdUri: optional('createdUri'),
      createdId: optional('createdId'),
      expectedName: json['expectedName'] as String,
      expectedLength: json['expectedLength'] as int,
      expectedSha256: json['expectedSha256'] as String,
      finalUri: optional('finalUri'),
    );
  }

  final String token;
  final PublicationState state;
  final List<SafDocument> snapshot;
  final String partialName;
  final String? createdUri;
  final String? createdId;
  final String expectedName;
  final int expectedLength;
  final String expectedSha256;
  final String? finalUri;

  PublicationRecord copyWith({
    PublicationState? state,
    String? createdUri,
    String? createdId,
    String? expectedName,
    String? finalUri,
  }) => PublicationRecord(
    token: token,
    state: state ?? this.state,
    snapshot: snapshot,
    partialName: partialName,
    createdUri: createdUri ?? this.createdUri,
    createdId: createdId ?? this.createdId,
    expectedName: expectedName ?? this.expectedName,
    expectedLength: expectedLength,
    expectedSha256: expectedSha256,
    finalUri: finalUri ?? this.finalUri,
  );

  String encode() => jsonEncode({
    'token': token,
    'state': state.wireName,
    'partialName': partialName,
    'createdUri': ?createdUri,
    'createdId': ?createdId,
    'expectedName': expectedName,
    'expectedLength': expectedLength,
    'expectedSha256': expectedSha256,
    'finalUri': ?finalUri,
    'snapshot': [for (final item in snapshot) item.toJson()],
  });
}

/// Implementations must atomically persist every record before returning.
abstract interface class PublicationJournal {
  Future<void> save(PublicationRecord record);
  Future<PublicationRecord?> read();
  Future<void> clear(String token);
}

typedef PublishedChapter = ({String uri, String name, int length, String sha256, String token});

/// Publishes through a partial document; only touches documents whose URI and ID are proven owned.
class SafChapterPublisher {
  SafChapterPublisher(this._tree, this._journal, this._cancellation);

  static const _maxRenameAttempts = 5;
  static const _octetStream = 'application/octet-stream';

  final SafDocumentTree _tree;
  final PublicationJournal _journal;
  final BatchCancellation _cancellation;

  /// Proves, with two disposable probes, that the provider never overwrites on rename.
  Future<void> qualify() async {
    _checkCancellation();
    final before = _stableSnapshot(await _tree.list());
    final aName = '.upm-probe-${randomUuid()}-a';
    final bName = '.upm-probe-${randomUuid()}-b';
    final cleanup = <SafDocument>[];
    bool isNew(SafDocument it) => !before.any(it.sharesIdentity);
    try {
      _checkCancellation();
      final probeA = await _tree.create(aName, _octetStream);
      check(probeA != null, 'Provider refused probe A creation');
      if (isNew(probeA!)) cleanup.add(probeA);
      _checkCancellation();
      final probeB = await _tree.create(bName, _octetStream);
      check(probeB != null, 'Provider refused probe B creation');
      if (isNew(probeB!)) cleanup.add(probeB);
      await _requireOwnedNew(probeA, before);
      await _requireOwnedNew(probeB, before);
      final current = _stableSnapshot(await _tree.list());
      final originalA = _only(current, probeA, 'Provider probe A is not uniquely enumerable');
      final originalB = _only(current, probeB, 'Provider probe B is not uniquely enumerable');
      await _verifyEmpty(originalA);
      await _verifyEmpty(originalB);
      _checkSnapshotPresent(before, current);
      _checkCancellation();
      final renamed = await _tryRename(originalA, bName);
      final after = _stableSnapshot(await _tree.list());
      final stableB = _only(after, originalB, 'Provider changed or lost probe B during rename collision');
      check(stableB == originalB, 'Provider changed probe B metadata during collision rename');
      await _verifyEmpty(stableB);
      _checkSnapshotPresent(before, after);
      if (renamed == null) {
        final unchangedA = _only(after, originalA, 'Provider refusal left probe A ambiguous');
        check(unchangedA == originalA, 'Provider refusal mutated probe A');
        await _verifyEmpty(unchangedA);
        return;
      }
      check(
        renamed.uri != originalB.uri && renamed.id != originalB.id,
        'Provider replaced probe B during rename collision',
      );
      check(isNew(renamed), 'Provider returned a pre-existing document for probe rename');
      final document = _only(after, renamed, 'Provider rename result is not uniquely enumerable');
      check(document == renamed, 'Provider rename result metadata is inconsistent');
      check(document.name != bName, 'Provider did not disambiguate colliding rename');
      await _verifyEmpty(document);
      if (!renamed.sameIdentity(originalA)) {
        check(!after.any(originalA.sameIdentity), 'Old probe A identity remains ambiguous');
      }
      cleanup.removeWhere(originalA.sameIdentity);
      cleanup.add(document);
    } finally {
      (Object, StackTrace)? failure;
      final seen = <(String, String)>{};
      for (final probe in cleanup.where((it) => seen.add((it.uri, it.id)) && isNew(it))) {
        try {
          await _deleteOwnedProbe(probe);
        } catch (error, stack) {
          failure ??= (error, stack);
        }
      }
      try {
        _checkSnapshotPresent(before, _stableSnapshot(await _tree.list()));
      } catch (error, stack) {
        failure ??= (error, stack);
      }
      if (failure case (final error, final stack)) Error.throwWithStackTrace(error, stack);
    }
  }

  /// Copies [input] into the folder under a free variant of [expectedName].
  Future<PublishedChapter> publish(
    Stream<List<int>> input,
    String expectedName,
    int expectedLength,
    String expectedSha256,
  ) async {
    require(expectedLength >= 0, 'Package length is invalid.');
    check(await _journal.read() == null, 'A prior publication needs recovery or chapter-state commit');
    final token = randomUuid();
    _checkCancellation();
    final snapshot = _stableSnapshot(await _tree.list());
    final record = PublicationRecord(
      token: token,
      state: PublicationState.createPending,
      snapshot: snapshot,
      partialName: '.${randomUuid()}.partial',
      expectedName: expectedName,
      expectedLength: expectedLength,
      expectedSha256: expectedSha256.toLowerCase(),
    );
    _checkCancellation();
    await _journal.save(record);
    _checkCancellation();
    final created = await _tree.create(record.partialName, _octetStream);
    check(created != null, 'Provider refused partial document');
    PublicationRecord? owned;
    var renameAttempted = false;
    try {
      await _requireOwnedNew(created!, snapshot);
      owned = record.copyWith(state: PublicationState.writing, createdUri: created.uri, createdId: created.id);
      await _journal.save(owned);
      _checkCancellation();
      await _copy(input, created, record);
      final renameTarget = (await _tree.list()).where(created.sameIdentity).singleOrNull;
      check(renameTarget != null, 'Created partial is missing before publication rename');
      check(renameTarget!.name == record.partialName, 'Created partial name changed before publication rename');
      await _assertSnapshotUnchanged(snapshot, renameTarget);
      await _verifyFinal(renameTarget, record.partialName, expectedLength, record.expectedSha256);
      final ready = owned.copyWith(state: PublicationState.readyToRename);
      await _journal.save(ready);
      _checkCancellation();

      Future<String> freeName() async =>
          ChapterFileNames.withCollisionSuffix(expectedName, (await _tree.list()).map((it) => it.name));
      var finalName = await freeName();
      SafDocument? renamed;
      for (var attempt = 0; attempt < _maxRenameAttempts; attempt++) {
        _checkCancellation();
        await _journal.save(ready.copyWith(expectedName: finalName));
        renameAttempted = true;
        renamed = await _tryRename(renameTarget, finalName);
        if (renamed != null) break;
        final afterRefusal = _stableSnapshot(await _tree.list());
        await _assertSnapshotUnchanged(snapshot, renameTarget);
        check(
          afterRefusal.where(renameTarget.sameIdentity).singleOrNull == renameTarget,
          'Provider mutated or lost the partial after refusing rename',
        );
        check(
          afterRefusal.any((it) => it.name == finalName && !it.sameIdentity(renameTarget)),
          'Provider refused publication rename without a visible name collision',
        );
        finalName = await freeName();
      }
      check(renamed != null, 'Provider repeatedly refused publication rename');
      final finalDocument = renamed!;
      final intentName = (await _journal.read())!.expectedName;
      check(finalDocument.name == intentName, 'Provider returned an unexpected publication name');
      await _verifyFinal(finalDocument, intentName, expectedLength, record.expectedSha256);
      await _assertSnapshotUnchanged(snapshot, finalDocument);
      if (!finalDocument.sameIdentity(renameTarget)) {
        check(
          !(await _tree.list()).any(renameTarget.sameIdentity),
          'Provider retained the old partial after returning a new published identity',
        );
      }
      await _journal.save(
        (await _journal.read())!.copyWith(
          state: PublicationState.complete,
          createdUri: finalDocument.uri,
          createdId: finalDocument.id,
          finalUri: finalDocument.uri,
        ),
      );
      return (
        uri: finalDocument.uri,
        name: finalDocument.name,
        length: expectedLength,
        sha256: record.expectedSha256,
        token: token,
      );
    } catch (_) {
      if (!renameAttempted && owned != null) {
        try {
          await _cleanupOwned(owned);
        } catch (_) {
          // The journal keeps the partial for recovery; report the original failure.
        }
      }
      rethrow;
    }
  }

  Future<void> _copy(Stream<List<int>> input, SafDocument target, PublicationRecord record) async {
    final output = await _tree.openWrite(target);
    check(output != null, 'Provider refused document output');
    var written = 0;
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    try {
      await for (final chunk in input) {
        _checkCancellation();
        written += chunk.length;
        check(written <= record.expectedLength, 'Package exceeds expected length');
        hasher.add(chunk);
        await output!.add(chunk is Uint8List ? chunk : Uint8List.fromList(chunk));
      }
      _checkCancellation();
    } finally {
      await output!.close();
    }
    hasher.close();
    check(
      written == record.expectedLength && digest.value.toString() == record.expectedSha256,
      'Package length or hash mismatch',
    );
  }

  /// Recovery deletes only a journal-proven owned partial; unresolved create windows fail closed.
  Future<PublishedChapter?> recover() async {
    final record = await _journal.read();
    if (record == null) return null;
    _checkCancellation();
    PublishedChapter published(String uri, String name) =>
        (uri: uri, name: name, length: record.expectedLength, sha256: record.expectedSha256, token: record.token);

    if (record.state == PublicationState.cleanupPending) {
      await _finishCleanup(record);
      return null;
    }
    if (record.state == PublicationState.complete) {
      final uri = record.finalUri;
      check(uri != null, 'Completed publication has no final URI');
      final document = (await _tree.list()).where((it) => it.uri == uri).singleOrNull;
      check(document != null, 'Published document is missing or ambiguous');
      await _verifyFinal(document!, record.expectedName, record.expectedLength, record.expectedSha256);
      await _assertSnapshotUnchanged(record.snapshot, null);
      return published(uri!, record.expectedName);
    }
    if (record.state == PublicationState.readyToRename) {
      final current = _stableSnapshot(await _tree.list());
      _checkSnapshotPresent(record.snapshot, current);
      Future<PublishedChapter> adopt(SafDocument document) async {
        await _verifyFinal(document, record.expectedName, record.expectedLength, record.expectedSha256);
        await _assertSnapshotUnchanged(record.snapshot, document);
        await _journal.save(
          record.copyWith(
            state: PublicationState.complete,
            createdUri: document.uri,
            createdId: document.id,
            finalUri: document.uri,
          ),
        );
        return published(document.uri, document.name);
      }

      final partial = current.where((it) => it.uri == record.createdUri && it.id == record.createdId).singleOrNull;
      if (partial != null) {
        if (partial.name == record.expectedName) return adopt(partial);
        check(partial.name == record.partialName, 'Journaled publication identity has an unexpected name');
        await _cleanupOwned(record);
        return null;
      }
      final renamed = current
          .where((it) => it.name == record.expectedName && !record.snapshot.any(it.sharesIdentity))
          .toList();
      if (renamed.length == 1) return adopt(renamed.single);
      check(renamed.isEmpty, 'Multiple renamed publication candidates are ambiguous');
    }
    if (record.createdUri == null || record.createdId == null) {
      final current = _stableSnapshot(await _tree.list());
      _checkSnapshotPresent(record.snapshot, current);
      final matches = current.where((it) => it.name == record.partialName).toList();
      check(
        !matches.any((it) => record.snapshot.any(it.sharesIdentity)),
        'Pending partial name belongs to a pre-existing document',
      );
      if (matches.isEmpty) {
        await _journal.clear(record.token);
        return null;
      }
      check(matches.length == 1, 'Multiple pending partial documents make ownership ambiguous');
      final candidate = matches.single;
      check(candidate.size == 0, 'Unjournaled pending partial is not empty');
      await _verifyEmpty(candidate);
      final claimed = record.copyWith(
        state: PublicationState.writing,
        createdUri: candidate.uri,
        createdId: candidate.id,
      );
      await _journal.save(claimed);
      await _cleanupOwned(claimed);
      return null;
    }
    await _cleanupOwned(record);
    return null;
  }

  Future<void> _cleanupOwned(PublicationRecord record) async {
    _checkCancellation();
    final intent = record.copyWith(state: PublicationState.cleanupPending);
    try {
      await _journal.save(intent);
    } on BatchCancelledException {
      rethrow;
    } catch (_) {
      PublicationRecord? persisted;
      try {
        persisted = await _journal.read();
      } catch (_) {
        // Unreadable journal: the prior record still proves ownership.
      }
      if (persisted?.token != intent.token || persisted?.state != PublicationState.cleanupPending) {
        try {
          await _finishCleanup(record);
        } catch (_) {
          // Report the commit failure.
        }
      }
      rethrow;
    }
    await _finishCleanup(intent);
  }

  Future<void> _finishCleanup(PublicationRecord record) async {
    _checkCancellation();
    final uri = record.createdUri;
    final id = record.createdId;
    check(uri != null, 'Cleanup intent has no owned document URI');
    check(id != null, 'Created URI lacks ownership ID');
    bool touches(SafDocument it) => it.uri == uri || it.id == id;
    final matches = (await _tree.list()).where(touches).toList();
    check(
      matches.length <= 1 && matches.every((it) => it.uri == uri && it.id == id),
      'Cannot prove partial ownership for cleanup',
    );
    if (matches.singleOrNull case final found?) {
      await _requireOwnedNew(found, record.snapshot);
      _checkCancellation();
      check(await _tree.delete(found), 'Could not clean failed partial');
      check(!(await _tree.list()).any(touches), 'Failed partial remains');
    }
    await _assertSnapshotUnchanged(record.snapshot, null);
    await _journal.clear(record.token);
  }

  Future<SafDocument?> _tryRename(SafDocument document, String name) async {
    try {
      return await _tree.rename(document, name);
    } on BatchCancelledException {
      rethrow;
    } catch (_) {
      return null; // A provider may refuse by throwing; callers verify what changed.
    }
  }

  Future<void> _assertSnapshotUnchanged(List<SafDocument> snapshot, SafDocument? owned) async {
    _checkCancellation();
    final now = _stableSnapshot(await _tree.list());
    _checkSnapshotPresent(snapshot, [
      for (final it in now)
        if (owned == null || !it.sameIdentity(owned)) it,
    ]);
  }

  Future<void> _verifyFinal(SafDocument document, String name, int length, String hash) async {
    check(document.name == name && document.size == length, 'Final document metadata mismatch');
    final (count, digest) = await _read(document, 'Cannot verify final document');
    check(count == length && digest == hash.toLowerCase(), 'Final bytes do not match package');
  }

  Future<void> _verifyEmpty(SafDocument document) async {
    check(document.size == 0, 'Provider probe is not zero bytes');
    final (count, _) = await _read(document, 'Cannot read provider probe');
    check(count == 0, 'Provider probe bytes changed');
  }

  Future<(int, String)> _read(SafDocument document, String refusal) async {
    _checkCancellation();
    final input = await _tree.openRead(document);
    check(input != null, refusal);
    var count = 0;
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    await for (final chunk in input!) {
      _checkCancellation();
      count += chunk.length;
      hasher.add(chunk);
    }
    hasher.close();
    return (count, digest.value.toString());
  }

  Future<void> _deleteOwnedProbe(SafDocument document) async {
    check(
      (await _tree.list()).where(document.sameIdentity).length == 1,
      'Provider probe ownership was lost before cleanup',
    );
    check(await _tree.delete(document), 'Could not clean provider probe');
    check(!(await _tree.list()).any(document.sharesIdentity), 'Provider probe cleanup was incomplete');
  }

  Future<void> _requireOwnedNew(SafDocument document, List<SafDocument> snapshot) async {
    check(!snapshot.any(document.sharesIdentity), 'Provider returned a pre-existing document');
    _checkCancellation();
    check((await _tree.list()).where(document.sameIdentity).length == 1, 'Created document is not uniquely enumerable');
  }

  static SafDocument _only(List<SafDocument> documents, SafDocument identity, String message) {
    final matches = documents.where(identity.sameIdentity).toList();
    check(matches.length == 1, message);
    return matches.single;
  }

  static void _checkSnapshotPresent(List<SafDocument> before, List<SafDocument> after) => check(
    before.every((old) => after.where((it) => it == old).length == 1),
    'Provider mutated, hid, or lost a pre-existing document',
  );

  static List<SafDocument> _stableSnapshot(List<SafDocument> documents) {
    check(
      documents.map((it) => it.uri).toSet().length == documents.length &&
          documents.map((it) => it.id).toSet().length == documents.length,
      'Provider enumeration contains duplicate document identity',
    );
    return [...documents]..sort((a, b) => a.id.compareTo(b.id));
  }

  void _checkCancellation() => _cancellation.throwIfCancelled('Publication cancelled');
}

class _DigestSink implements Sink<Digest> {
  late final Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
