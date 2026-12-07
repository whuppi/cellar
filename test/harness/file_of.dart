// vm-only: the native suites read a handle's path.
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

/// The [MaterializedFile] a native stack hands out; fails the test, with the
/// type it got, when the handle is a [MaterializedUri].
MaterializedFile fileOf(MaterializedObject handle) => switch (handle) {
  final MaterializedFile file => file,
  MaterializedUri(:final uri) => fail('expected a file, got the URI $uri'),
};
