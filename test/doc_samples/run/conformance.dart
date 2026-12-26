import 'package:cellar/backend.dart';
// #region conformance
import 'package:cellar/testing.dart';

Future<void> main() async {
  final report = await StorageBackendConformance(
    create: (_) => MyBackend(),
  ).run();
  if (!report.passed) throw StateError(report.toString());
}
// #endregion

/// Stands for the class that the reader writes.
class MyBackend extends ForwardingBackend {
  MyBackend() : super(store());

  /// The store under every new backend. A test puts a broken one here.
  static StorageBackend Function() store = () =>
      PartStoreBackend(store: MemoryPartStore());

  /// The kit wants the error of a disposed backend from the stream, and the
  /// base class throws it from the call.
  @override
  Stream<List<int>> readStream(String key) async* {
    yield* super.readStream(key);
  }
}
