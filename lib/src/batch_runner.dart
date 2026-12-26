import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'async_mutex.dart';
import 'batch_cancellation.dart';
import 'batch_model.dart';
import 'chapter.dart';
import 'chapter_fetcher.dart';
import 'chapter_file_names.dart';
import 'chapter_packager.dart';
import 'compression.dart';
import 'failures.dart';
import 'handoff.dart';
import 'manga_dex_chapter_resolver.dart';
import 'manga_parser.dart';
import 'manga_source.dart';
import 'page_transfer.dart';
import 'publication.dart';
import 'scheduling.dart';

typedef ImageParser = List<String> Function(String html, String chapterUrl);

/// A chapter that finished downloading and waits for packaging and publication.
class _Ready {
  const _Ready(this.index, this.chapter, this.cancellation, this.file, this.pages);

  final int index;
  final BatchChapterRecord chapter;
  final BatchCancellation cancellation;
  final File file;

  /// Null when an earlier run already built [file].
  final List<File>? pages;
}

/// State shared by the lanes of one `run`.
class _Run {
  _Run(this.manifest, this.cancellation, this.progress, this.format, this.directory, this.tree);

  final BatchManifest manifest;
  final BatchCancellation cancellation;
  final BatchProgress progress;
  final ChapterOutputFormat format;
  final Directory directory;
  final SafDocumentTree tree;
  Object? safFailure;
  final retryAfterGate = RetryAfterGate();
  final ready = Handoff<_Ready>(1);
  final children = <BatchCancellation>{};
  late final failures = List<String?>.filled(manifest.chapters.length, null);
  late final failureKinds = List<BatchFailureKind?>.filled(manifest.chapters.length, null);
  var nextChapter = 0;
  (Object, StackTrace)? fatal;

  /// The first fatal failure stops every lane.
  void stopSiblings(Object failure, [StackTrace? stack]) {
    if (fatal != null) return;
    fatal = (failure, stack ?? StackTrace.current);
    for (final child in [...children]) {
      child.cancel(explicit: false);
    }
    ready.abort(failure);
  }
}

/// Bounded concurrent chapter lanes shared by WorkManager and UIDT.
class UpMangaBatchRunner extends BatchRunner {
  UpMangaBatchRunner({
    required this._batchRoot,
    required this._folderAccess,
    required this._openTree,
    required this._packager,
    this._compressionMode,
    this._fetcher = const ChapterFetcher(),
    ImageParser? parseImages,
    this._transfer = const PageTransfer(),
    Future<void> Function(String batchId, String text)? reportProgress,
    MangaDexChapterResolver? mangaDexResolver,
    AsyncMutex? folderLock,
  }) : _folderLock = folderLock ?? AsyncMutex(),
       _parseImages = parseImages ?? const MangaParser().parseImages,
       _reportProgress = reportProgress ?? ((_, _) async {}),
       _mangaDex = mangaDexResolver ?? MangaDexChapterResolver(pageTransfer: _transfer);

  /// Serializes every write to the destination folder, across lanes and across runners.
  final AsyncMutex _folderLock;
  final Directory _batchRoot;
  final FolderAccessCheck _folderAccess;
  final SafDocumentTree Function(String uri) _openTree;
  final ChapterPackager _packager;
  final CompressionMode Function()? _compressionMode;
  final ChapterFetcher _fetcher;
  final ImageParser _parseImages;
  final PageTransfer _transfer;
  final Future<void> Function(String, String) _reportProgress;
  final MangaDexChapterResolver _mangaDex;

  @override
  Future<List<BatchChapterRecord>> prepareRetry(
    BatchManifest manifest,
    BatchCancellation cancellation,
    ChapterCheckpoint checkpoint,
  ) async {
    check(manifest.ownsActiveSlot && manifest.state == BatchState.retryPreparing, 'Retry reservation is not active.');
    final format = _format(manifest);
    _checkActive(cancellation);
    final batchDirectory = _batchDirectory(manifest.sourceWorkBatchId ?? manifest.batchId);
    final tree = _openTree(manifest.destinationUri);

    final prepared = <BatchChapterRecord>[];
    for (final (index, chapter) in manifest.chapters.indexed) {
      _checkActive(cancellation);
      final json = chapter.publicationStateJson;
      final journal = json == null
          ? null
          : _CheckpointJournal(
              PublicationRecord.decode(json),
              cancellation,
              (record) => checkpoint(index, chapter.copyWith(publicationStateJson: record?.encode())),
            );
      final recovered = journal == null
          ? null
          : await _folderLock.withLock(() => SafChapterPublisher(tree, journal, cancellation).recover());

      void requireMatchesProof() {
        check(chapter.hasVerifiedPublication, 'Completed chapter has no verified publication record.');
        if (json == null) return;
        check(recovered != null, 'Completed chapter publication journal is invalid.');
        check(_matches(chapter, recovered!), 'Completed chapter does not match its durable publication proof.');
      }

      Future<void> cleanUp() => _cleanupChapterPaths(batchDirectory, index, format, chapter, cancellation);

      if (chapter.retryCleanupPending) {
        if (chapter.state == ChapterRunState.complete) requireMatchesProof();
        await cleanUp();
        final next = chapter.copyWith(
          retryCleanupPending: false,
          workDirectory: null,
          packagePath: null,
          publicationStateJson: journal?.current?.encode(),
        );
        await checkpoint(index, next);
        prepared.add(next);
        continue;
      }
      final BatchChapterRecord next;
      if (chapter.state == ChapterRunState.complete) {
        requireMatchesProof();
        next = chapter.copyWith(
          workDirectory: null,
          packagePath: null,
          publicationStateJson: journal?.current?.encode() ?? json,
        );
      } else {
        BatchChapterRecord? completed;
        if (journal != null) {
          check(
            const {
              ChapterRunState.publishing,
              ChapterRunState.failed,
              ChapterRunState.cancelled,
            }.contains(chapter.state),
            'Publication journal is outside a retryable terminal stage.',
          );
          if (recovered != null) {
            final current = journal.current;
            check(
              current != null &&
                  current.state == PublicationState.complete &&
                  current.token == recovered.token &&
                  current.finalUri == recovered.uri,
              'Recovered publication proof is inconsistent.',
            );
            completed = chapter.copyWith(
              state: ChapterRunState.complete,
              workDirectory: null,
              packagePath: null,
              publicationStateJson: current!.encode(),
              publishedUri: recovered.uri,
              publishedName: recovered.name,
              publishedLength: recovered.length,
              publishedSha256: recovered.sha256,
              error: null,
              failureKind: null,
            );
          }
        }
        next = completed ?? BatchRunner.resetForRetry(chapter);
      }
      // The marker makes the cleanup below replayable if the process dies during it.
      await checkpoint(index, next.copyWith(retryCleanupPending: true));
      await cleanUp();
      await checkpoint(index, next);
      prepared.add(next);
    }
    await _folderLock.withLock(() => SafChapterPublisher(tree, const _NoopJournal(), cancellation).qualify());
    return prepared;
  }

  @override
  Future<BatchRunResult> run(BatchManifest manifest, BatchCancellation cancellation, BatchProgress progress) async {
    try {
      _checkActive(cancellation);
      if (!await _folderAccess(manifest.destinationUri)) {
        throw const FolderAccessException('Destination folder access was revoked. Choose it again.');
      }
      final format = _format(manifest);
      final directory = _batchDirectory(manifest.batchId);
      await directory.create(recursive: true);
      final run = _Run(manifest, cancellation, progress, format, directory, _openTree(manifest.destinationUri));

      // Resolve every durable provider journal before any chapter can create a new document.
      await _safLocked(run, () async {
        for (var index = 0; index < manifest.chapters.length; index++) {
          _checkActive(cancellation);
          final current = await _chapter(progress, index);
          if (current.publicationStateJson == null) continue;
          final journal = _ProgressJournal(progress, index);
          final recovered = await SafChapterPublisher(run.tree, journal, cancellation).recover();
          if (recovered == null) {
            check(await journal.read() == null, 'Prior publication ownership could not be resolved.');
            continue;
          }
          if (current.state == ChapterRunState.complete) {
            check(
              current.hasVerifiedPublication && _matches(current, recovered),
              'Completed chapter does not match its durable publication proof.',
            );
          } else {
            await _markComplete(run, index, recovered);
          }
          await journal.clear(recovered.token);
        }
        await SafChapterPublisher(run.tree, const _NoopJournal(), cancellation).qualify();
      });

      final unregister = cancellation.onCancel(run.ready.abort);
      try {
        final workers = Future.wait([
          for (var i = 0; i < min(manifest.chapterConcurrency, manifest.chapters.length); i++) _download(run),
        ]);
        final finalizer = _finalize(run);
        await workers;
        run.ready.close();
        await finalizer;
      } finally {
        unregister();
      }
      if (run.fatal case (final failure, final stack)) Error.throwWithStackTrace(failure, stack);
      _checkActive(cancellation);

      final failures = run.failures.nonNulls.toList();
      if (failures.isEmpty) return const BatchRunComplete();
      return BatchRunFailure(
        failures.join('\n'),
        run.failureKinds.contains(BatchFailureKind.permanent) ? BatchFailureKind.permanent : BatchFailureKind.retryable,
      );
    } on BatchCancelledException {
      return cancellation.explicitlyCancelled
          ? const BatchRunFailure('Batch cancelled.', BatchFailureKind.cancelled)
          : const BatchRunFailure('Batch stopped and can resume.');
    } on _ProgressFailure catch (failure) {
      return BatchRunFailure(failure.message);
    } catch (failure) {
      return BatchRunFailure(failureMessage(failure) ?? 'Chapter processing failed.', batchFailureKind(failure));
    }
  }

  /// One download lane: claims chapters until none remain.
  Future<void> _download(_Run run) async {
    try {
      while (run.fatal == null && !run.cancellation.cancelled && run.nextChapter < run.manifest.chapters.length) {
        await _downloadChapter(run, run.nextChapter++);
      }
    } catch (failure, stack) {
      if (!run.cancellation.cancelled) run.stopSiblings(failure, stack);
    }
  }

  Future<void> _downloadChapter(_Run run, int index) async {
    final selected = run.manifest.chapters[index];
    final existing = await _chapter(run.progress, index);
    if (existing.state == ChapterRunState.failed) {
      final error = existing.error?.trim().isNotEmpty ?? false ? existing.error! : 'Chapter failed previously.';
      run.failures[index] = '${selected.title}: $error';
      run.failureKinds[index] = existing.failureKind ?? BatchFailureKind.retryable;
      return;
    }
    final child = run.cancellation.child();
    run.children.add(child);
    if (run.fatal != null) child.cancel(explicit: false);
    var handedOff = false;
    try {
      _checkActive(run.cancellation);
      final journal = _ProgressJournal(run.progress, index);
      final publisher = SafChapterPublisher(run.tree, journal, child);
      final current = await _chapter(run.progress, index);
      if (current.state == ChapterRunState.complete) {
        if (!current.hasVerifiedPublication) {
          throw const IoFailure('Completed chapter has no verified publication record.');
        }
        if (current.publicationStateJson != null) {
          await _safLocked(run, () async {
            final recovered = await publisher.recover();
            check(recovered != null, 'Completed chapter publication journal is invalid.');
            check(_matches(current, recovered!), 'Completed chapter does not match its durable publication proof.');
            await journal.clear(recovered.token);
          });
        }
        await _discardWork(run, index, current);
        return;
      }
      if (current.state.isTerminal) {
        throw IoFailure('Chapter ${index + 1} is ${current.state.name} and cannot be resumed.');
      }

      final work = _workDirectory(run.directory, index);
      final output = _packageFile(run.directory, index, run.format);
      File? resumable;
      List<File>? pages;
      if (current.state == ChapterRunState.publishing) {
        final recovered = await _safLocked(run, publisher.recover);
        if (recovered != null) {
          await _safLocked(run, () async {
            await _markComplete(run, index, recovered);
            await journal.clear(recovered.token);
          });
          await _discardWork(run, index, current);
          return;
        }
        _requireExpectedPath(current.packagePath, output.path);
        if (await output.exists() && await output.length() > 0) resumable = output;
      }
      _requireExpectedPath(current.workDirectory, work.path);
      if (resumable == null) pages = await _downloadPages(run, index, selected, current, work, output, child);
      _checkActive(run.cancellation);
      await run.ready.send(_Ready(index, selected, child, output, pages));
      handedOff = true;
    } on _PublicationSafetyFailure {
      rethrow;
    } on _ProgressFailure {
      rethrow;
    } catch (failure) {
      if (run.fatal != null) return;
      if (failure is BatchCancelledException && run.cancellation.cancelled) return;
      if (failure is _LostBatchOwnership) {
        run.stopSiblings(failure);
        return;
      }
      await _failChapter(run, index, selected, child, failure);
    } finally {
      if (!handedOff) {
        run.children.remove(child);
        child.settle();
      }
    }
  }

  Future<List<File>> _downloadPages(
    _Run run,
    int index,
    BatchChapterRecord selected,
    BatchChapterRecord current,
    Directory work,
    File output,
    BatchCancellation child,
  ) async {
    final batchId = run.manifest.batchId;
    final label = 'chapter ${index + 1} of ${run.manifest.chapters.length}';
    await _cleanup(work);
    if (current.state != ChapterRunState.queued) {
      await _update(
        run,
        index,
        (it) => it.copyWith(
          state: ChapterRunState.queued,
          workDirectory: null,
          packagePath: null,
          publicationStateJson: null,
          error: null,
        ),
      );
    }
    await _update(
      run,
      index,
      (it) => it.copyWith(
        state: ChapterRunState.downloading,
        workDirectory: work.path,
        packagePath: null,
        publicationStateJson: null,
        error: null,
        pagesCompleted: 0,
        totalPages: null,
      ),
    );
    if (!await _folderAccess(run.manifest.destinationUri)) {
      throw const FolderAccessException('Destination folder access was revoked before chapter download.');
    }
    await _reportProgress(batchId, 'Downloading $label');
    final pageDirectory = Directory(p.join(work.path, 'pages'));
    Future<void> onPageComplete(int completed, int total) async {
      if (completed % 4 != 0 && completed != total) return;
      final chapter = await _update(
        run,
        index,
        (it) => it.copyWith(pagesCompleted: completed == 0 ? 0 : max(it.pagesCompleted, completed), totalPages: total),
      );
      await _reportProgress(batchId, 'Downloading $label: ${chapter.pagesCompleted} of $total pages');
    }

    final List<File> pages;
    final mangaDexId = selected.mangaDexChapterId;
    if (mangaDexId != null) {
      pages = await _mangaDex.download(mangaDexId, pageDirectory, child, run.retryAfterGate, onPageComplete);
    } else {
      final fetched = await _fetcher.fetch(selected.url, child);
      final imageUrls = _parseImages(fetched.html, fetched.finalUrl);
      child.throwIfCancelled();
      await _update(run, index, (it) => it.copyWith(totalPages: imageUrls.length, pagesCompleted: 0));
      pages = await _transfer.downloadChapter(
        imageUrls,
        pageDirectory,
        child,
        retryAfterGate: run.retryAfterGate,
        onPageComplete: onPageComplete,
        sourceUrl: MangaUrlPolicy.sourceForDocumentOrNull(selected.url) == null ? null : selected.url,
      );
    }
    _checkActive(run.cancellation);
    await _update(run, index, (it) => it.copyWith(state: ChapterRunState.packaging, packagePath: output.path));
    return pages;
  }

  /// The single publishing lane: packages and publishes one chapter at a time.
  Future<void> _finalize(_Run run) async {
    try {
      while (true) {
        final item = await run.ready.receive();
        if (item == null) return;
        await _finalizeChapter(run, item);
      }
    } catch (failure, stack) {
      if (!run.cancellation.cancelled) run.stopSiblings(failure, stack);
    }
  }

  Future<void> _finalizeChapter(_Run run, _Ready item) async {
    final index = item.index;
    final child = item.cancellation;
    try {
      _checkActive(run.cancellation);
      final journal = _ProgressJournal(run.progress, index);
      final publisher = SafChapterPublisher(run.tree, journal, child);
      if (item.pages case final pages?) {
        await _reportProgress(
          run.manifest.batchId,
          'Packaging chapter ${index + 1} of ${run.manifest.chapters.length}',
        );
        await _packager.packageChapter(
          pages,
          run.format,
          item.file,
          cancellation: child,
          mangaDexCredits: item.chapter.scanlationGroupCredits,
          compression: _compressionMode?.call() ?? CompressionMode.original,
        );
      }
      await _update(
        run,
        index,
        (it) => it.copyWith(state: ChapterRunState.publishing, packagePath: item.file.path, error: null),
      );
      final candidate = ChapterFileNames.candidate(
        index + 1,
        run.manifest.storyName ?? ChapterFileNames.storyNameFromUrl(run.manifest.storyUrl),
        run.format,
        chapterNumber: item.chapter.number,
        mangaDexCredits: item.chapter.scanlationGroupCredits,
      );
      final length = await item.file.length();
      final digest = (await sha256.bind(item.file.openRead()).first).toString();
      await _safLocked(run, () async {
        try {
          final published = await publisher.publish(item.file.openRead(), candidate, length, digest);
          await _markComplete(run, index, published);
          await journal.clear(published.token);
        } catch (failure) {
          if (failure is BatchCancelledException && run.cancellation.cancelled) rethrow;
          try {
            await _settlePublicationLocked(run, index);
          } catch (recoveryFailure) {
            run.safFailure ??= recoveryFailure;
            throw _PublicationSafetyFailure(failure);
          }
          rethrow;
        }
      });
      await _discardWork(run, index, await _chapter(run.progress, index));
    } catch (failure) {
      if (failure is BatchCancelledException && run.cancellation.cancelled) rethrow;
      if (failure is _ProgressFailure || failure is _PublicationSafetyFailure || failure is _LostBatchOwnership) {
        rethrow;
      }
      await _failChapter(run, index, item.chapter, child, failure);
    } finally {
      run.children.remove(child);
      child.settle();
    }
  }

  /// Records a chapter-local failure; peers keep going.
  Future<void> _failChapter(
    _Run run,
    int index,
    BatchChapterRecord selected,
    BatchCancellation child,
    Object failure,
  ) async {
    await _safLocked(run, () async {
      try {
        await _settlePublicationLocked(run, index);
      } catch (recoveryFailure) {
        run.safFailure ??= recoveryFailure;
        throw _PublicationSafetyFailure(recoveryFailure);
      }
    });
    child.cancel(explicit: false);
    final message = failureMessage(failure) ?? 'Chapter processing failed.';
    final kind = batchFailureKind(failure);
    final record = await _update(
      run,
      index,
      (it) => it.state == ChapterRunState.complete
          ? it
          : it.copyWith(state: ChapterRunState.failed, error: message, failureKind: kind),
    );
    if (record.state == ChapterRunState.complete) {
      if (!record.hasVerifiedPublication) {
        throw const _PublicationSafetyFailure(IoFailure('Completed chapter has no verified publication record.'));
      }
      run.failures[index] = '${selected.title}: published, but cleanup failed: $message';
    } else {
      run.failureKinds[index] = kind;
      run.failures[index] = '${selected.title}: $message';
    }
  }

  Future<void> _settlePublicationLocked(_Run run, int index) async {
    final journal = _ProgressJournal(run.progress, index);
    if (await journal.read() == null) return;
    final recovered = await SafChapterPublisher(run.tree, journal, run.cancellation).recover();
    if (recovered == null) {
      check(await journal.read() == null, 'Prior publication ownership could not be resolved.');
      return;
    }
    await _markComplete(run, index, recovered);
    await journal.clear(recovered.token);
    await _discardWork(run, index, await _chapter(run.progress, index));
  }

  Future<T> _safLocked<T>(_Run run, Future<T> Function() action) => _folderLock.withLock(() {
    if (run.safFailure case final failure?) throw _PublicationSafetyFailure(failure);
    return action();
  });

  Future<void> _markComplete(_Run run, int index, PublishedChapter result) async {
    final json = (await _chapter(run.progress, index)).publicationStateJson;
    final journal = json == null ? null : PublicationRecord.decode(json);
    require(
      journal?.state == PublicationState.complete &&
          journal!.token == result.token &&
          journal.finalUri == result.uri &&
          journal.expectedName == result.name &&
          journal.expectedLength == result.length &&
          journal.expectedSha256.toLowerCase() == result.sha256.toLowerCase(),
      'Published chapter has no matching durable verification record.',
    );
    await _update(
      run,
      index,
      (it) => it.copyWith(
        state: ChapterRunState.complete,
        publishedUri: result.uri,
        publishedName: result.name,
        publishedLength: result.length,
        publishedSha256: result.sha256,
        error: null,
      ),
    );
  }

  /// Deletes a published chapter's private files and forgets their paths.
  Future<void> _discardWork(_Run run, int index, BatchChapterRecord record) async {
    await _cleanupChapterPaths(run.directory, index, run.format, record);
    await _update(run, index, (it) => it.copyWith(workDirectory: null, packagePath: null, error: null));
  }

  Future<BatchChapterRecord> _chapter(BatchProgress progress, int index) =>
      _guardProgress(() => progress.chapter(index));

  Future<BatchChapterRecord> _update(_Run run, int index, ChapterUpdate change) {
    _checkActive(run.cancellation);
    return _guardProgress(() => run.progress.updateChapter(index, change));
  }

  static ChapterOutputFormat _format(BatchManifest manifest) =>
      ChapterOutputFormat.tryParse(manifest.outputFormat) ?? (throw const IoFailure('Batch output format is invalid.'));

  static bool _matches(BatchChapterRecord chapter, PublishedChapter published) =>
      chapter.publishedUri == published.uri &&
      chapter.publishedName == published.name &&
      chapter.publishedLength == published.length &&
      chapter.publishedSha256?.toLowerCase() == published.sha256.toLowerCase();

  Directory _batchDirectory(String batchId) {
    require(
      batchId.trim().isNotEmpty && p.basename(batchId) == batchId && batchId != '.' && batchId != '..',
      'Batch identity is invalid.',
    );
    return Directory(p.join(p.canonicalize(_batchRoot.path), batchId));
  }

  static Directory _workDirectory(Directory batch, int index) => Directory(p.join(batch.path, 'chapter-${index + 1}'));

  static File _packageFile(Directory batch, int index, ChapterOutputFormat format) =>
      File(p.join(_workDirectory(batch, index).path, 'chapter.${format.extension}'));

  Future<void> _cleanupChapterPaths(
    Directory batch,
    int index,
    ChapterOutputFormat format,
    BatchChapterRecord record, [
    BatchCancellation? cancellation,
  ]) async {
    if (cancellation != null) _checkActive(cancellation);
    final work = _workDirectory(batch, index);
    _requireExpectedPath(record.workDirectory, work.path);
    _requireExpectedPath(record.packagePath, _packageFile(batch, index, format).path);
    await _cleanup(work);
  }

  static Future<void> _cleanup(Directory directory) async {
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  /// Manifest paths are only trusted when they are the ones this batch would use.
  static void _requireExpectedPath(String? recorded, String expected) => require(
    recorded == null || p.canonicalize(recorded) == p.canonicalize(expected),
    'Persisted chapter path is outside its batch work directory.',
  );

  static void _checkActive(BatchCancellation cancellation) => cancellation.throwIfCancelled('Batch cancelled.');
}

Future<BatchChapterRecord> _guardProgress(Future<BatchChapterRecord?> Function() action) async {
  final BatchChapterRecord? record;
  try {
    record = await action();
  } on BatchCancelledException {
    rethrow;
  } catch (failure) {
    throw _ProgressFailure(failure);
  }
  return record ?? (throw const _LostBatchOwnership());
}

/// Publication journal stored inside the running chapter record.
class _ProgressJournal implements PublicationJournal {
  _ProgressJournal(this._progress, this._index);

  final BatchProgress _progress;
  final int _index;

  @override
  Future<void> save(PublicationRecord record) => _guardProgress(
    () => _progress.updateChapter(_index, (it) {
      require(it.state == ChapterRunState.publishing, 'Publication journal is outside the publishing stage.');
      return it.copyWith(publicationStateJson: record.encode());
    }),
  );

  @override
  Future<PublicationRecord?> read() async {
    final chapter = await _guardProgress(() => _progress.chapter(_index));
    try {
      final json = chapter.publicationStateJson;
      return json == null ? null : PublicationRecord.decode(json);
    } catch (failure) {
      throw _ProgressFailure(failure);
    }
  }

  @override
  Future<void> clear(String token) async {
    final current = await read();
    if (current == null) return;
    check(current.token == token, 'Publication journal token changed.');
    await _guardProgress(
      () => _progress.updateChapter(_index, (it) {
        final json = it.publicationStateJson;
        check(json != null && PublicationRecord.decode(json).token == token, 'Publication journal token changed.');
        return it.copyWith(publicationStateJson: null);
      }),
    );
  }
}

/// Journal used during retry preparation, committing through the checkpoint.
class _CheckpointJournal implements PublicationJournal {
  _CheckpointJournal(this.current, this._cancellation, this._commit);

  PublicationRecord? current;
  final BatchCancellation _cancellation;
  final Future<void> Function(PublicationRecord?) _commit;

  @override
  Future<void> save(PublicationRecord record) {
    _cancellation.throwIfCancelled('Batch cancelled.');
    current = record;
    return _commit(record);
  }

  @override
  Future<PublicationRecord?> read() async => current;

  @override
  Future<void> clear(String token) {
    check(current?.token == token, 'Publication journal token changed.');
    current = null;
    return _commit(null);
  }
}

class _NoopJournal implements PublicationJournal {
  const _NoopJournal();

  @override
  Future<void> save(PublicationRecord record) async {}

  @override
  Future<PublicationRecord?> read() async => null;

  @override
  Future<void> clear(String token) async {}
}

class _PublicationSafetyFailure extends IoFailure {
  const _PublicationSafetyFailure(Object cause)
    : super('Could not resolve failed chapter publication; stopping batch.', cause);
}

class _ProgressFailure extends IoFailure {
  const _ProgressFailure(Object cause) : super('Batch progress could not be saved.', cause);
}

class _LostBatchOwnership extends BatchCancelledException {
  const _LostBatchOwnership() : super('Batch was cancelled or is no longer active.');
}
