import 'dart:async';

/// A call a test holds open: `reached` completes when the call has arrived,
/// and the call goes on when `release` is called.
final class Hold {
  /// A hold on the first call that [matches] the name it is given.
  Hold([this.matches = _any]);

  static bool _any(String _) => true;

  /// Whether a call named by its key or path is the one to hold.
  final bool Function(String name) matches;

  final Completer<void> _reached = Completer<void>();
  final Completer<void> _release = Completer<void>();

  /// Completes when the held call has arrived.
  Future<void> get reached => _reached.future;

  /// Lets the held call go on.
  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  /// Called by the code under test at the held point: tells the test the call
  /// has arrived, and waits for [release].
  Future<void> arrive() {
    if (!_reached.isCompleted) _reached.complete();
    return _release.future;
  }
}
