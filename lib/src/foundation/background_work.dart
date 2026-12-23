/// The work an instance started that no caller awaits.
final class BackgroundWork {
  final Set<Future<void>> _running = {};

  /// Tracks [work] until it ends. Its error stays with whoever started it.
  void add(Future<void> work) {
    late final Future<void> tracked;
    tracked = work
        .then<void>((_) {}, onError: (Object _) {})
        .whenComplete(() => _running.remove(tracked));
    _running.add(tracked);
  }

  /// Whether nothing tracked is running.
  bool get isIdle => _running.isEmpty;

  /// Completes when nothing tracked is running, work added meanwhile included.
  Future<void> get idle async {
    while (_running.isNotEmpty) {
      await Future.wait(_running.toList());
    }
  }
}
