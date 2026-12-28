/// The elapsed-time reading of a browser.
library;

import 'dart:js_interop';

@JS('performance.now')
external double _performanceNow();

/// The time elapsed since the page or the worker started. It never goes back,
/// and most browsers stop it while the device sleeps.
///
/// A `Stopwatch` compiled to JavaScript reads the wall clock in a worker, which
/// has no `window`; this reads `performance.now()` in a page and in a worker.
Duration monotonicNow() =>
    Duration(microseconds: (_performanceNow() * 1000).floor());
