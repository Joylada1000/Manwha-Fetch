import 'dart:async';
import 'dart:collection';

import 'failures.dart';

/// Bounded single-consumer queue between download lanes and the publishing lane.
class Handoff<T> {
  Handoff(this.capacity);

  final int capacity;
  final _items = Queue<T>();
  var _changed = Completer<void>();
  var _closed = false;
  Object? _failure;

  void _signal() {
    _changed.complete();
    _changed = Completer<void>();
  }

  /// Waits for room.
  Future<void> send(T item) async {
    while (_failure == null && _items.length >= capacity) {
      await _changed.future;
    }
    if (_failure case final failure?) throw failure;
    _items.add(item);
    _signal();
  }

  /// Null once closed and drained.
  Future<T?> receive() async {
    while (_failure == null && _items.isEmpty && !_closed) {
      await _changed.future;
    }
    if (_failure case final failure?) throw failure;
    if (_items.isEmpty) return null;
    final item = _items.removeFirst();
    _signal();
    return item;
  }

  void close() {
    _closed = true;
    _signal();
  }

  /// Wakes every waiter with [failure] and drops queued items.
  void abort([Object failure = const BatchCancelledException('Batch cancelled.')]) {
    _failure ??= failure;
    _items.clear();
    _signal();
  }
}
