import 'package:cellar/backend.dart';
import 'package:test/test.dart';

/// Answers [store], which the end of the running test disposes: after the
/// test's body and each `addTearDown` that comes later, and before the
/// `tearDown` of a group. A test may dispose it earlier, since a second dispose
/// does nothing.
T endsWithTest<T extends StorageBackend>(T store) {
  addTearDown(store.dispose);
  return store;
}
