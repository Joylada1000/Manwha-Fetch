import 'dart:async';

/// Fair, non-reentrant lock for asynchronous critical sections.
class AsyncMutex {
  Future<void> _tail = Future.value();

  Future<T> withLock<T>(FutureOr<T> Function() action) async {
    final previous = _tail;
    final released = Completer<void>();
    _tail = released.future;
    await previous;
    try {
      return await action();
    } finally {
      released.complete();
    }
  }
}
