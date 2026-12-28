// The path of a handle a native store made.
library;

import 'package:cellar/cellar.dart';

/// Reads the path of a handle whose static type is what `capabilities`
/// answers, for tests that run on a native store alone.
extension HandlePath on MaterializedObject {
  /// The file of this handle. Any other kind of handle fails the test here.
  String get path => (this as MaterializedFile).path;
}
