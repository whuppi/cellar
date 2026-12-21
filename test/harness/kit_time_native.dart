// vm-only: the row's `SLOWDOWN`, read from the environment of the test run.
import 'dart:io';

/// The factor the row's machine gives the bound of each check.
final double kitTimeFactor = double.parse(
  Platform.environment['SLOWDOWN'] ?? '1',
);
