// The machine factor of this run, for the bound of each conformance check the
// test suites run. The row sets `SLOWDOWN`; the reference machine has none, and
// the web runs at the reference machine's factor, since it has no environment to
// read.
export 'kit_time_web.dart' if (dart.library.io) 'kit_time_native.dart';
