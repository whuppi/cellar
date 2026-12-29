/// Whether this program was compiled before it runs. The VM's own compiler works
/// on the thread of the program it runs, so there a loop is held up by the
/// compile of itself, which no released application has.
const bool isCompiledAhead =
    bool.fromEnvironment('dart.vm.product') ||
    bool.fromEnvironment('dart.library.js_interop');

/// The least difference the clock of this program can show, which a browser makes
/// coarse.
Duration clockStep() {
  final clock = Stopwatch()..start();
  var step = const Duration(days: 1);
  for (var i = 0; i < 20; i++) {
    final from = clock.elapsed;
    var now = from;
    while (now == from) {
      now = clock.elapsed;
    }
    if (now - from < step) step = now - from;
  }
  return step;
}
