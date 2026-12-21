import 'volatile_file_system.dart';

/// A disk that keeps a file's modification time to the whole second, as a
/// pre-3.13 Dart writes them on macOS and Windows and as a whole-second
/// filesystem stores them, with `fixed` as its clock: two commits inside one
/// second carry one time. Its crash states keep the step.
VolatileFileSystem wholeSecondDisk(DateTime fixed) => VolatileFileSystem(
  now: () => fixed,
  roundTo: Duration.microsecondsPerSecond,
);
