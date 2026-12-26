import 'dart:math';

/// Shared app-process pacing for MangaDex API and At-Home requests.
class MangaDexRateLimits {
  MangaDexRateLimits({int Function()? nowMillis, Future<void> Function(int millis)? sleep})
    : _nowMillis = nowMillis ?? (() => DateTime.now().millisecondsSinceEpoch),
      _sleep = sleep ?? ((millis) => Future.delayed(Duration(milliseconds: millis)));

  static const _apiSpacingMillis = 200;
  static const _atHomeSpacingMillis = 1500;
  static const _cancellableSleepMillis = 100;
  static const _maxSeconds = (1 << 52) ~/ 1000;

  final int Function() _nowMillis;
  final Future<void> Function(int) _sleep;
  var _apiStartsAfter = 0;
  var _atHomeStartsAfter = 0;
  var _serverCooldownUntil = 0;

  Future<void> awaitApi(void Function() checkActive) => _await(false, checkActive);

  Future<void> awaitAtHome(void Function() checkActive) => _await(true, checkActive);

  /// [value] is the Unix time, in seconds, at which MangaDex accepts requests again.
  void extendFromRateLimitHeader(String? value) {
    final text = value?.trim() ?? '';
    if (!RegExp(r'^\d+$').hasMatch(text)) return;
    final seconds = int.tryParse(text);
    if (seconds == null) return;
    _serverCooldownUntil = max(_serverCooldownUntil, min(seconds, _maxSeconds) * 1000);
  }

  /// [value] is a relative number of seconds to wait before the next request.
  void extendFromDelayHeader(String? value) {
    final text = value?.trim() ?? '';
    if (!RegExp(r'^\d+$').hasMatch(text)) return;
    final seconds = int.tryParse(text);
    if (seconds == null) return;
    final until = _nowMillis() + min(seconds, _maxSeconds) * 1000;
    _serverCooldownUntil = max(_serverCooldownUntil, until);
  }

  Future<void> _await(bool atHome, void Function() checkActive) async {
    while (true) {
      checkActive();
      final now = _nowMillis();
      final deadline = [_apiStartsAfter, _serverCooldownUntil, if (atHome) _atHomeStartsAfter].reduce(max);
      if (deadline <= now) {
        _apiStartsAfter = now + _apiSpacingMillis;
        if (atHome) _atHomeStartsAfter = now + _atHomeSpacingMillis;
        return;
      }
      await _sleep(min(deadline - now, _cancellableSleepMillis));
    }
  }
}

final mangaDexSharedRateLimits = MangaDexRateLimits();
