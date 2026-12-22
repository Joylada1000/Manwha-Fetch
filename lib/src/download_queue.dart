import 'dart:async';
import 'dart:io';

import 'batch_cancellation.dart';
import 'batch_model.dart';
import 'batch_store.dart';
import 'failures.dart';
import 'scheduling.dart';

/// Series that may wait or run at the same time.
const queueSlots = 12;

/// Lets [limit] holders in at a time, in arrival order. The limit is re-read on every release.
class Gate {
  Gate(this.limit);

  final int Function() limit;
  final _waiting = <Completer<void>>[];
  var _running = 0;

  bool get full => _running >= limit();

  Future<void> enter(BatchCancellation cancellation) async {
    cancellation.throwIfCancelled();
    if (!full && _waiting.isEmpty) {
      _running++;
      return;
    }
    final turn = Completer<void>();
    _waiting.add(turn);
    final unregister = cancellation.onCancel(() {
      if (_waiting.remove(turn)) turn.completeError(const BatchCancelledException('Cancelled while queued.'));
    });
    try {
      await turn.future;
    } finally {
      unregister();
    }
  }

  void leave() {
    _running--;
    admit();
  }

  /// Call after raising the limit.
  void admit() {
    while (!full && _waiting.isNotEmpty) {
      _running++;
      _waiting.removeAt(0).complete();
    }
  }
}

/// One single-batch scheduler: its own manifests and its own platform job.
typedef Slot = ({int index, BatchStore store, SchedulingCoordinator coordinator});

/// The download queue: independent slots, each with the one-active-batch guarantees.
class DownloadQueue {
  DownloadQueue(Directory root, SchedulingCoordinator Function(int slot, BatchStore store, Directory root) create)
    : slots = [
        for (var i = 0; i < queueSlots; i++)
          () {
            // Slot 0 keeps the original location.
            final directory = i == 0 ? root : Directory('${root.path}-$i');
            final store = BatchStore(directory);
            return (index: i, store: store, coordinator: create(i, store, directory));
          }(),
      ];

  final List<Slot> slots;

  /// Every batch, most recently changed first.
  List<BatchManifest> readAll() {
    final all = [
      for (final slot in slots)
        for (final batch in slot.store.readAll()) (batch, slot.store.modified(batch.batchId)),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final (batch, _) in all) batch];
  }

  Slot? slotOf(String batchId) => slots.where((it) => it.store.read(batchId) != null).firstOrNull;

  Slot _slot(String batchId) => slotOf(batchId) ?? (throw ArgumentError('The batch was not found.'));

  /// Settles every slot against the scheduler. One broken slot does not hide the others.
  Future<void> reconcile() async {
    Object? failure;
    for (final slot in slots) {
      try {
        await slot.coordinator.reconcile();
      } catch (error) {
        failure ??= error;
      }
    }
    if (failure != null) throw failure;
  }

  var _adding = Future<void>.value();

  /// Schedules [request] in a free slot.
  Future<BatchManifest> add(BatchRequest request) {
    // One at a time, so two quick requests cannot pick the same slot.
    final result = _adding.then((_) {
      final free = slots.where((slot) => !slot.store.readAll().any((it) => it.ownsActiveSlot)).firstOrNull;
      if (free == null) throw StateError('The queue is full. Wait for a series to finish.');
      return free.coordinator.startBatch(request);
    });
    _adding = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<BatchManifest> retry(String batchId) => _slot(batchId).coordinator.retryBatch(batchId);

  Future<BatchManifest?> cancel(String batchId) async => slotOf(batchId)?.coordinator.cancelBatch(batchId);

  Future<BatchManifest?> read(String batchId) async => slotOf(batchId)?.coordinator.readBatch(batchId);
}
