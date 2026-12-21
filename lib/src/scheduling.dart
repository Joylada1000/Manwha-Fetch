import 'async_mutex.dart';
import 'batch_cancellation.dart';
import 'batch_model.dart';
import 'batch_store.dart';
import 'chapter_file_names.dart';
import 'failures.dart';
import 'publication.dart';
import 'random_id.dart';

sealed class SchedulerObservation {
  const SchedulerObservation();
}

class ExactUnfinished extends SchedulerObservation {
  const ExactUnfinished();
}

class ExactTerminal extends SchedulerObservation {
  const ExactTerminal(this.state);
  final String state;
}

class DifferentIdentity extends SchedulerObservation {
  const DifferentIdentity(this.identity);
  final String identity;
}

class Absent extends SchedulerObservation {
  const Absent();
}

abstract interface class SchedulingBackend {
  int get sdkInt;
  String newIdentity(SchedulerBranch branch, String batchId);
  Future<bool> submit(SchedulerBranch branch, String identity, String batchId);
  Future<SchedulerObservation> query(SchedulerBranch branch, String identity, String batchId);
  Future<void> cancel(SchedulerBranch branch, String identity, String batchId);
}

typedef FolderAccessCheck = Future<bool> Function(String uri);

sealed class BatchRunResult {
  const BatchRunResult();
}

class BatchRunComplete extends BatchRunResult {
  const BatchRunComplete();
}

class BatchRunFailure extends BatchRunResult {
  const BatchRunFailure(this.message, [this.kind = BatchFailureKind.retryable]);

  final String message;
  final BatchFailureKind kind;

  bool get recoverable => kind == BatchFailureKind.retryable;

  @override
  bool operator ==(Object other) => other is BatchRunFailure && message == other.message && kind == other.kind;

  @override
  int get hashCode => Object.hash(message, kind);

  @override
  String toString() => 'BatchRunFailure(${kind.name}: $message)';
}

/// The current batch work must run again after the scheduler's backoff.
class BatchAdapterRetryException extends IoFailure {
  const BatchAdapterRetryException(Object cause) : super('Current batch work must retry after backoff.', cause);
}

typedef ChapterUpdate = BatchChapterRecord Function(BatchChapterRecord);

abstract interface class BatchProgress {
  /// Null once the batch no longer owns this chapter.
  Future<BatchChapterRecord?> chapter(int index);
  Future<BatchChapterRecord?> updateChapter(int index, ChapterUpdate update);
}

typedef ChapterCheckpoint = Future<void> Function(int index, BatchChapterRecord chapter);

abstract class BatchRunner {
  Future<BatchRunResult> run(BatchManifest manifest, BatchCancellation cancellation, BatchProgress progress);

  Future<List<BatchChapterRecord>> prepareRetry(
    BatchManifest manifest,
    BatchCancellation cancellation,
    ChapterCheckpoint checkpoint,
  ) async => [for (final chapter in manifest.chapters) resetForRetry(chapter)];

  static BatchChapterRecord resetForRetry(BatchChapterRecord chapter) {
    if (chapter.state == ChapterRunState.complete) {
      check(chapter.hasVerifiedPublication, 'Completed chapter has no verified publication record.');
      return chapter.copyWith(workDirectory: null, packagePath: null);
    }
    return chapter.copyWith(
      state: ChapterRunState.queued,
      failureKind: null,
      workDirectory: null,
      packagePath: null,
      publicationStateJson: null,
      error: null,
      pagesCompleted: 0,
      totalPages: null,
      publishedUri: null,
      publishedName: null,
      publishedLength: null,
      publishedSha256: null,
    );
  }
}

const uidtJobId = 0x4D46;

/// Owns batch state: every transition is committed to the manifest under one lock.
class SchedulingCoordinator {
  SchedulingCoordinator(this._store, this._backend, this._folderAccess, this._runner);

  static const _maxSubmissions = 2;

  final BatchStore _store;
  final SchedulingBackend _backend;
  final FolderAccessCheck _folderAccess;
  final BatchRunner _runner;
  final _mutex = AsyncMutex();
  final _runnerMutex = AsyncMutex();
  final _preparingRetries = <String>{};

  Future<BatchManifest> startBatch(BatchRequest request) => _mutex.withLock(() async {
    await _reconcileLocked();
    check(_activeOwner() == null, 'Another batch is still active.');
    await _requireFolderAccess(request.destinationUri);
    require(request.chapters.isNotEmpty, 'Select at least one chapter.');
    require(
      request.chapterConcurrency >= 1 && request.chapterConcurrency <= 4,
      'Chapter concurrency must be between 1 and 4.',
    );
    final id = randomUuid();
    final branch = _branch();
    final manifest = BatchManifest(
      batchId: id,
      storyUrl: request.storyUrl,
      storyName:
          request.chapters.map((it) => it.storyName?.trim() ?? '').where((it) => it.isNotEmpty).firstOrNull ??
          ChapterFileNames.storyNameFromUrl(request.storyUrl),
      outputFormat: request.outputFormat.wireName,
      destinationUri: request.destinationUri,
      chapters: [
        for (final chapter in request.chapters)
          BatchChapterRecord(
            title: chapter.title,
            url: chapter.url,
            number: chapter.number?.toPlainString(),
            mangaDexChapterId: chapter.mangaDexChapterId,
            scanlationGroupCredits: chapter.scanlationGroupCredits,
          ),
      ],
      state: BatchState.schedulePending,
      ownsActiveSlot: true,
      schedulerBranch: branch,
      schedulerIdentity: _backend.newIdentity(branch, id),
      scheduleAttempts: 1,
      chapterConcurrency: request.chapterConcurrency,
    );
    _store.save(manifest);
    return _submitAndConfirm(manifest);
  });

  Future<BatchManifest> retryBatch(String previousBatchId) async {
    final (previous, reservation, cancellation) = await _mutex.withLock(() async {
      await _reconcileLocked();
      check(_activeOwner() == null, 'Another batch is still active.');
      final old = _store.read(previousBatchId);
      require(old != null, 'The prior batch was not found.');
      check(old!.state.isTerminal && !old.ownsActiveSlot, 'Only a terminal batch can be retried.');
      check(old.chapters.isNotEmpty, 'The prior batch has no chapters to retry.');
      await _requireFolderAccess(old.destinationUri);
      final id = randomUuid();
      final branch = _branch();
      final fresh = old.copyWith(
        batchId: id,
        state: BatchState.retryPreparing,
        ownsActiveSlot: true,
        schedulerBranch: branch,
        schedulerIdentity: _backend.newIdentity(branch, id),
        scheduleAttempts: 1,
        error: null,
        sourceWorkBatchId: old.sourceWorkBatchId ?? old.batchId,
      );
      final cancellation = BatchExecutionRegistry.signal(id);
      _store.save(fresh);
      _preparingRetries.add(id);
      return (old, fresh, cancellation);
    });

    final id = reservation.batchId;
    try {
      final chapters = await _runnerMutex.withLock(() async {
        await _mutex.withLock(() => _requireReservation(reservation, cancellation));
        return _runner.prepareRetry(
          reservation,
          cancellation,
          (index, chapter) => _mutex.withLock(() {
            final current = _requireReservation(reservation, cancellation);
            require(chapter.sameIdentity(previous.chapters[index]), 'Retry checkpoint changed chapter identity.');
            _store.save(current.copyWith(chapters: _replaced(current.chapters, index, chapter)));
          }),
        );
      });
      return await _mutex.withLock(() {
        final current = _requireReservation(reservation, null);
        _requireValidPreparation(previous.chapters, chapters);
        check(!cancellation.cancelled, 'Retry reservation was cancelled before submission.');
        final pending = current.copyWith(
          chapters: chapters,
          state: BatchState.schedulePending,
          sourceWorkBatchId: null,
        );
        _store.save(pending);
        return _submitAndConfirm(pending);
      });
    } catch (failure) {
      final failed = await _mutex.withLock(() {
        final current = _store.read(id);
        if (failure is BatchCancelledException ||
            current == null ||
            !current.ownsActiveSlot ||
            current.schedulerIdentity != reservation.schedulerIdentity ||
            current.state != BatchState.retryPreparing) {
          return null;
        }
        final next = current.copyWith(
          state: BatchState.failed,
          ownsActiveSlot: false,
          error: failureMessage(failure) ?? 'Could not prepare the retry.',
        );
        _store.save(next);
        return next;
      });
      if (failed == null) rethrow;
      return failed;
    } finally {
      _preparingRetries.remove(id);
    }
  }

  Future<BatchManifest?> reconcile() => _mutex.withLock(_reconcileLocked);

  Future<BatchManifest?> readBatch(String batchId) => _mutex.withLock(() => _store.read(batchId));

  /// Called by a scheduled job to claim its batch. Null means it has nothing to run.
  Future<BatchManifest?> enterAdapter(
    SchedulerBranch branch,
    String batchId,
    String schedulerIdentity, {
    void Function()? onRetryQueryEligibility,
  }) async {
    final reservation = await _mutex.withLock(() async {
      final manifest = _store.read(batchId);
      if (manifest == null ||
          !manifest.ownsActiveSlot ||
          manifest.schedulerBranch != branch ||
          manifest.schedulerIdentity != schedulerIdentity) {
        return null;
      }
      if (!await _folderAccess(manifest.destinationUri)) {
        const message = 'Destination folder access was revoked before the batch started.';
        _store.save(_ended(manifest, BatchState.failed, message, ChapterRunState.failed, BatchFailureKind.permanent));
        return null;
      }
      if (manifest.state == BatchState.retryPreparing && manifest.sourceWorkBatchId == null) return manifest;
      switch (manifest.state) {
        case BatchState.schedulePending:
          final scheduled = manifest.copyWith(state: BatchState.scheduled, error: null);
          _store.save(scheduled);
          return scheduled;
        case BatchState.scheduled || BatchState.running:
          return manifest;
        default:
          return null;
      }
    });
    if (reservation == null ||
        reservation.state != BatchState.retryPreparing ||
        reservation.sourceWorkBatchId != null) {
      return reservation;
    }
    if (BatchExecutionRegistry.wasExplicitlyCancelled(batchId)) return null;

    bool isReservation(BatchManifest current) =>
        current.ownsActiveSlot &&
        current.state == BatchState.retryPreparing &&
        current.sourceWorkBatchId == null &&
        current.schedulerBranch == branch &&
        current.schedulerIdentity == schedulerIdentity;

    // Only the exact current invocation may ask the platform to retry while the query is in flight.
    onRetryQueryEligibility?.call();
    final SchedulerObservation observation;
    try {
      observation = await _backend.query(branch, schedulerIdentity, batchId);
    } catch (failure) {
      throw BatchAdapterRetryException(failure);
    }
    if (observation is! ExactUnfinished) {
      await _mutex.withLock(() {
        final current = _store.read(batchId);
        if (current == null || !isReservation(current)) return;
        _store.save(
          current.copyWith(
            state: observation is Absent ? BatchState.interrupted : BatchState.failed,
            ownsActiveSlot: false,
            error: 'Automatic retry work is no longer exact and unfinished. Retry from the app.',
          ),
        );
      });
      return null;
    }
    final stillReserved = await _mutex.withLock(() {
      final current = _store.read(batchId);
      if (current == null || !isReservation(current) || BatchExecutionRegistry.wasExplicitlyCancelled(batchId)) {
        return null;
      }
      if (current.chapters.any((it) => it.failureKind == BatchFailureKind.permanent)) {
        _store.save(
          current.copyWith(
            state: BatchState.failed,
            ownsActiveSlot: false,
            error: 'Automatic retry contains a permanently failed chapter.',
          ),
        );
        return null;
      }
      return current;
    });
    if (stillReserved == null) return null;
    try {
      return await _replayAutomaticPreparation(stillReserved);
    } on BatchCancelledException {
      rethrow;
    } catch (failure) {
      if (batchFailureKind(failure) == BatchFailureKind.permanent) return null;
      throw BatchAdapterRetryException(failure);
    }
  }

  Future<BatchManifest?> _replayAutomaticPreparation(BatchManifest reservation) => _runnerMutex.withLock(() async {
    bool isCurrent(BatchManifest current) =>
        current.ownsActiveSlot &&
        current.state == BatchState.retryPreparing &&
        current.schedulerIdentity == reservation.schedulerIdentity;
    try {
      final prepared = await _runner.prepareRetry(
        reservation,
        BatchExecutionRegistry.signal(reservation.batchId),
        (index, chapter) => _mutex.withLock(() {
          final current = _store.read(reservation.batchId);
          check(current != null && isCurrent(current), 'Retry reservation identity changed.');
          _store.save(current!.copyWith(chapters: _replaced(current.chapters, index, chapter)));
        }),
      );
      return await _mutex.withLock(() {
        final current = _store.read(reservation.batchId);
        if (current == null || !isCurrent(current) || prepared.length != current.chapters.length) return null;
        final next = current.copyWith(chapters: prepared, state: BatchState.scheduled, error: null);
        _store.save(next);
        return next;
      });
    } on BatchCancelledException {
      rethrow;
    } catch (failure) {
      if (batchFailureKind(failure) == BatchFailureKind.permanent) {
        await _mutex.withLock(() {
          final current = _store.read(reservation.batchId);
          if (current != null && isCurrent(current)) {
            _store.save(
              current.copyWith(state: BatchState.failed, ownsActiveSlot: false, error: failureMessage(failure)),
            );
          }
        });
      }
      rethrow;
    }
  });

  Future<BatchManifest?> finishBatch(String batchId, BatchRunResult result) => _mutex.withLock(() {
    final manifest = _store.read(batchId);
    if (manifest == null || manifest.state.isTerminal) return manifest;
    final BatchManifest next;
    if (BatchExecutionRegistry.wasExplicitlyCancelled(batchId)) {
      next = _ended(manifest, BatchState.cancelled, 'Cancelled by user.', ChapterRunState.cancelled, null);
    } else {
      switch (result) {
        case BatchRunComplete():
          check(
            manifest.chapters.every((it) => it.state == ChapterRunState.complete && it.hasVerifiedPublication),
            'Runner cannot complete a batch before every chapter is published.',
          );
          next = manifest.copyWith(state: BatchState.complete, ownsActiveSlot: false, error: null);
        case BatchRunFailure(kind: BatchFailureKind.cancelled, :final message):
          next = _ended(manifest, BatchState.cancelled, message, ChapterRunState.cancelled, BatchFailureKind.cancelled);
        case BatchRunFailure(recoverable: true, :final message):
          next = manifest.copyWith(state: BatchState.scheduled, ownsActiveSlot: true, error: message);
        case BatchRunFailure(:final message, :final kind):
          next = _ended(manifest, BatchState.failed, message, ChapterRunState.failed, kind);
      }
    }
    _store.save(next);
    return next;
  });

  Future<BatchRunResult> runAcceptedBatch(
    BatchManifest manifest,
    BatchCancellation cancellation, {
    void Function(BatchRunResult)? onRunnerResult,
  }) => _runnerMutex.withLock(() async {
    final running = await _mutex.withLock(() {
      final current = _store.read(manifest.batchId);
      if (current == null ||
          !current.ownsActiveSlot ||
          current.state.isTerminal ||
          current.schedulerIdentity != manifest.schedulerIdentity) {
        return null;
      }
      if (current.state == BatchState.running) return current;
      final next = current.copyWith(state: BatchState.running, error: null);
      _store.save(next);
      return next;
    });
    if (running == null) {
      const inactive = BatchRunFailure('Batch is no longer active.', BatchFailureKind.permanent);
      onRunnerResult?.call(inactive);
      return inactive;
    }

    var result = await _runner.run(running, cancellation, _StoreProgress(this, running.batchId, cancellation));
    onRunnerResult?.call(result);
    var finish = true;
    if (result case final BatchRunFailure failed when failed.recoverable && !cancellation.explicitlyCancelled) {
      try {
        await _prepareAutomaticRetry(running, cancellation, failed);
      } catch (failure) {
        final message = failureMessage(failure);
        if (cancellation.explicitlyCancelled) {
          result = BatchRunFailure(message ?? 'Batch cancelled.', BatchFailureKind.cancelled);
          onRunnerResult?.call(result);
        } else if (batchFailureKind(failure) == BatchFailureKind.permanent) {
          result = BatchRunFailure(message ?? 'Retry preparation failed.', BatchFailureKind.permanent);
          onRunnerResult?.call(result);
        } else {
          finish = false;
          result = BatchRunFailure(message ?? 'Retry preparation will resume after scheduler backoff.');
        }
      }
    }
    if (finish) await finishBatch(running.batchId, result);
    return result;
  });

  /// Called under the runner lock; the durable reservation makes interrupted cleanup replayable.
  Future<void> _prepareAutomaticRetry(
    BatchManifest running,
    BatchCancellation cancellation,
    BatchRunFailure result,
  ) async {
    final reservation = await _mutex.withLock(() {
      final current = _store.read(running.batchId);
      check(current != null, 'Batch disappeared before retry preparation.');
      if (!current!.ownsActiveSlot ||
          current.schedulerIdentity != running.schedulerIdentity ||
          current.state != BatchState.running ||
          cancellation.cancelled) {
        throw const BatchCancelledException('Batch is no longer eligible for retry preparation.');
      }
      final next = current.copyWith(state: BatchState.retryPreparing, sourceWorkBatchId: null, error: result.message);
      _store.save(next);
      return next;
    });
    final prepared = await _runner.prepareRetry(
      reservation,
      cancellation,
      (index, chapter) => _mutex.withLock(() {
        final current = _requireReservation(reservation, cancellation);
        _store.save(current.copyWith(chapters: _replaced(current.chapters, index, chapter)));
      }),
    );
    await _mutex.withLock(() {
      final current = _requireReservation(reservation, cancellation);
      _requireValidPreparation(current.chapters, prepared);
      _store.save(current.copyWith(chapters: prepared, state: BatchState.scheduled, error: result.message));
    });
  }

  Future<BatchChapterRecord?> _readChapter(String batchId, int index, BatchCancellation cancellation) =>
      _mutex.withLock(() => _runningChapter(batchId, index, cancellation)?.chapters[index]);

  BatchManifest? _runningChapter(String batchId, int index, BatchCancellation cancellation) {
    if (cancellation.cancelled) return null;
    final manifest = _store.read(batchId);
    if (manifest == null ||
        !manifest.ownsActiveSlot ||
        manifest.state != BatchState.running ||
        index < 0 ||
        index >= manifest.chapters.length) {
      return null;
    }
    return manifest;
  }

  Future<BatchChapterRecord?> _persistChapter(
    String batchId,
    int index,
    BatchCancellation cancellation,
    ChapterUpdate update,
  ) => _mutex.withLock(() {
    final manifest = _runningChapter(batchId, index, cancellation);
    if (manifest == null) return null;
    final previous = manifest.chapters[index];
    final next = update(previous);
    require(next.sameIdentity(previous), "Runner may not change a selected chapter's identity.");
    require(
      next.pagesCompleted >= 0 && (next.totalPages == null || next.totalPages! >= next.pagesCompleted),
      'Chapter page progress is invalid.',
    );
    require(
      next.state.isAllowedAfter(previous.state),
      'Invalid chapter state transition: ${previous.state.wireName} -> ${next.state.wireName}.',
    );
    if (next.state == ChapterRunState.complete && previous.state != ChapterRunState.complete) {
      final json = next.publicationStateJson;
      final publication = json == null ? null : PublicationRecord.decode(json);
      require(
        publication?.state == PublicationState.complete &&
            next.hasVerifiedPublication &&
            publication!.finalUri == next.publishedUri &&
            publication.expectedName == next.publishedName &&
            publication.expectedLength == next.publishedLength &&
            publication.expectedSha256.toLowerCase() == next.publishedSha256!.toLowerCase(),
        'Chapter cannot complete without a verified publication record.',
      );
    }
    _store.save(manifest.copyWith(chapters: _replaced(manifest.chapters, index, next)));
    return next;
  });

  void requestExplicitCancel(String batchId) => BatchExecutionRegistry.requestExplicitCancel(batchId);

  Future<BatchManifest?> cancelBatch(String batchId) {
    requestExplicitCancel(batchId);
    return _mutex.withLock(() async {
      final manifest = _store.read(batchId);
      if (manifest == null || manifest.state.isTerminal) {
        BatchExecutionRegistry.clear(batchId);
        return manifest;
      }
      final cancelled = _ended(
        manifest,
        BatchState.cancelled,
        'Cancelled by user.',
        ChapterRunState.cancelled,
        BatchFailureKind.cancelled,
      );
      _store.save(cancelled);
      BatchExecutionRegistry.clear(batchId);
      if (manifest.state != BatchState.retryPreparing &&
          await _backend.query(manifest.schedulerBranch, manifest.schedulerIdentity, batchId) is ExactUnfinished) {
        await _backend.cancel(manifest.schedulerBranch, manifest.schedulerIdentity, batchId);
      }
      return cancelled;
    });
  }

  Future<BatchManifest?> _reconcileLocked() async {
    final owners = _store.readAll().where((it) => it.ownsActiveSlot).toList();
    check(owners.length <= 1, 'Multiple batch manifests claim the active slot; recovery is blocked.');
    final owner = owners.singleOrNull;
    if (owner == null) return null;
    BatchManifest release(BatchState state, String? error) {
      final next = owner.copyWith(state: state, ownsActiveSlot: false, error: error);
      _store.save(next);
      return next;
    }

    if (owner.state.isTerminal) return release(owner.state, owner.error);
    if (owner.state == BatchState.retryPreparing) {
      if (_preparingRetries.contains(owner.batchId)) return owner;
      if (owner.sourceWorkBatchId != null) {
        return release(BatchState.interrupted, 'Retry preparation stopped before scheduling. Retry from the app.');
      }
      return switch (await _backend.query(owner.schedulerBranch, owner.schedulerIdentity, owner.batchId)) {
        ExactUnfinished() => owner,
        Absent() => release(BatchState.interrupted, 'Automatic retry work is no longer scheduled. Retry from the app.'),
        ExactTerminal() || DifferentIdentity() => release(
          BatchState.failed,
          'Automatic retry work is no longer exact and unfinished. Retry from the app.',
        ),
      };
    }
    final observation = await _backend.query(owner.schedulerBranch, owner.schedulerIdentity, owner.batchId);
    switch (observation) {
      case ExactUnfinished():
        if (owner.state != BatchState.schedulePending) return owner;
        final scheduled = owner.copyWith(state: BatchState.scheduled, error: null);
        _store.save(scheduled);
        return scheduled;
      case DifferentIdentity():
        throw StateError('A different batch occupies the scheduler identity; recovery is blocked.');
      case ExactTerminal(:final state):
        return release(BatchState.failed, 'Scheduled work ended as $state before the batch completed.');
      case Absent():
        if (owner.state != BatchState.schedulePending) {
          return release(BatchState.interrupted, 'Scheduled work stopped before completion. Retry from the app.');
        }
        if (owner.scheduleAttempts >= _maxSubmissions) {
          return release(BatchState.scheduleFailed, 'The scheduler did not retain the batch. Retry from the app.');
        }
        final retry = owner.copyWith(scheduleAttempts: owner.scheduleAttempts + 1);
        _store.save(retry);
        return _submitAndConfirm(retry);
    }
  }

  Future<BatchManifest> _submitAndConfirm(BatchManifest manifest) async {
    bool accepted;
    try {
      accepted = await _backend.submit(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId);
    } catch (_) {
      accepted = false;
    }
    BatchManifest commit(BatchState state, String? error, {bool owns = true}) {
      final next = manifest.copyWith(state: state, ownsActiveSlot: owns, error: error);
      _store.save(next);
      return next;
    }

    if (manifest.schedulerBranch == SchedulerBranch.uidt && accepted) return commit(BatchState.scheduled, null);
    final SchedulerObservation observation;
    try {
      observation = await _backend.query(manifest.schedulerBranch, manifest.schedulerIdentity, manifest.batchId);
    } catch (failure) {
      throw IoFailure('Could not verify scheduler state. The batch remains reserved for recovery.', failure);
    }
    return switch (observation) {
      ExactUnfinished() => commit(BatchState.scheduled, null),
      DifferentIdentity() => throw StateError(
        'A different batch occupies the scheduler identity; recovery is blocked.',
      ),
      ExactTerminal(:final state) => commit(
        BatchState.failed,
        'Scheduled work ended as $state before the batch completed.',
        owns: false,
      ),
      Absent() => commit(
        BatchState.scheduleFailed,
        '${accepted ? 'The scheduler did not retain this batch.' : 'The scheduler rejected this batch.'} '
        'Retry from the app.',
        owns: false,
      ),
    };
  }

  SchedulerBranch _branch() => _backend.sdkInt >= 34 ? SchedulerBranch.uidt : SchedulerBranch.workManager;

  Future<void> _requireFolderAccess(String uri) async {
    if (!await _folderAccess(uri)) {
      throw const FolderAccessException('Destination folder access was revoked. Choose the folder again.');
    }
  }

  BatchManifest? _activeOwner() {
    final owners = _store.readAll().where((it) => it.ownsActiveSlot).toList();
    check(owners.length <= 1, 'Multiple batch manifests claim the active slot.');
    return owners.singleOrNull;
  }

  BatchManifest _requireReservation(BatchManifest reservation, BatchCancellation? cancellation) {
    final current = _store.read(reservation.batchId);
    check(current != null, 'Retry reservation disappeared.');
    check(
      current!.ownsActiveSlot &&
          current.schedulerIdentity == reservation.schedulerIdentity &&
          current.state == BatchState.retryPreparing &&
          !(cancellation?.cancelled ?? false),
      'Retry reservation identity changed.',
    );
    return current;
  }

  /// Preparation may only reset chapters; it may never lose a completed publication proof.
  static void _requireValidPreparation(List<BatchChapterRecord> before, List<BatchChapterRecord> after) {
    check(before.length == after.length, 'Retry preparation changed chapter count.');
    for (var index = 0; index < before.length; index++) {
      final old = before[index];
      final next = after[index];
      check(
        old.sameIdentity(next) &&
            (next.state == ChapterRunState.complete || next.state == ChapterRunState.queued) &&
            (old.state != ChapterRunState.complete ||
                (next.state == ChapterRunState.complete &&
                    old.hasVerifiedPublication &&
                    next.hasVerifiedPublication &&
                    old.publishedUri == next.publishedUri &&
                    old.publishedName == next.publishedName &&
                    old.publishedLength == next.publishedLength &&
                    old.publishedSha256 == next.publishedSha256)),
        'Retry preparation changed chapter identity or a completed publication proof.',
      );
    }
  }

  /// A terminal batch: unfinished chapters take [chapterState].
  static BatchManifest _ended(
    BatchManifest manifest,
    BatchState state,
    String error,
    ChapterRunState chapterState,
    BatchFailureKind? kind,
  ) => manifest.copyWith(
    state: state,
    ownsActiveSlot: false,
    error: error,
    chapters: [
      for (final chapter in manifest.chapters)
        chapter.state.isTerminal
            ? chapter
            : chapter.copyWith(state: chapterState, error: error, failureKind: kind ?? chapter.failureKind),
    ],
  );

  static List<BatchChapterRecord> _replaced(List<BatchChapterRecord> chapters, int index, BatchChapterRecord value) =>
      [...chapters]..[index] = value;
}

class _StoreProgress implements BatchProgress {
  _StoreProgress(this._coordinator, this._batchId, this._cancellation);

  final SchedulingCoordinator _coordinator;
  final String _batchId;
  final BatchCancellation _cancellation;

  @override
  Future<BatchChapterRecord?> chapter(int index) => _coordinator._readChapter(_batchId, index, _cancellation);

  @override
  Future<BatchChapterRecord?> updateChapter(int index, ChapterUpdate update) =>
      _coordinator._persistChapter(_batchId, index, _cancellation, update);
}
