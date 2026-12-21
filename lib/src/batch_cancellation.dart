import 'dart:async';

import 'failures.dart';

/// Cancellation signal for one batch, with children for its chapters.
class BatchCancellation {
  BatchCancellation() : _parent = null;

  BatchCancellation._child(BatchCancellation parent) : _parent = parent {
    _unlinkParent = parent.onCancel(() => cancel(explicit: false));
  }

  final BatchCancellation? _parent;
  final _callbacks = <int, void Function()>{};
  var _nextCallbackId = 0;
  void Function()? _unlinkParent;
  var _cancelled = false;
  var _explicit = false;

  bool get cancelled => _cancelled || (_parent?.cancelled ?? false);

  /// True when the user asked for it, as opposed to the system stopping the job.
  bool get explicitlyCancelled => _explicit || (_parent?.explicitlyCancelled ?? false);

  int get callbackCount => _callbacks.length;

  bool _recoverable = false;

  /// Set when a stopped job is expected to be rescheduled.
  bool get recoverableInterruption => _recoverable || (_parent?.recoverableInterruption ?? false);

  void markRecoverableInterruption() => _recoverable = true;

  BatchCancellation child() => BatchCancellation._child(this);

  void cancel({required bool explicit}) {
    if (explicit) _explicit = true;
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = _callbacks.values.toList();
    _callbacks.clear();
    settle();
    callbacks.forEach(_dispatch);
  }

  /// Unlinks a completed child so a long-lived parent does not retain it.
  void settle() {
    _unlinkParent?.call();
    _unlinkParent = null;
  }

  /// Runs [callback] once on cancellation. Returns a function that unregisters it.
  void Function() onCancel(void Function() callback) {
    if (cancelled) {
      _dispatch(callback);
      return () {};
    }
    final id = _nextCallbackId++;
    _callbacks[id] = callback;
    return () => _callbacks.remove(id);
  }

  void throwIfCancelled([String message = 'Batch cancelled.']) {
    if (cancelled) throw BatchCancelledException(message);
  }

  /// Waits for [duration], or throws as soon as this signal is cancelled.
  Future<void> delay(Duration duration) async {
    throwIfCancelled();
    final done = Completer<void>();
    final timer = Timer(duration, done.complete);
    final unregister = onCancel(() {
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    timer.cancel();
    unregister();
    throwIfCancelled();
  }

  /// Callbacks never run inside `cancel`, so a misbehaving one cannot block or break the caller.
  static void _dispatch(void Function() callback) => scheduleMicrotask(() {
    try {
      callback();
    } catch (_) {
      // Teardown is best effort; the cancelled flag is already visible.
    }
  });
}

/// Live cancellation signals by batch ID.
abstract final class BatchExecutionRegistry {
  static final _signals = <String, BatchCancellation>{};

  static BatchCancellation signal(String batchId) => _signals.putIfAbsent(batchId, BatchCancellation.new);

  static void requestExplicitCancel(String batchId) => signal(batchId).cancel(explicit: true);

  static bool wasExplicitlyCancelled(String batchId) => _signals[batchId]?.explicitlyCancelled ?? false;

  static void clear(String batchId, [BatchCancellation? expected]) {
    if (expected == null || identical(_signals[batchId], expected)) _signals.remove(batchId);
  }
}
