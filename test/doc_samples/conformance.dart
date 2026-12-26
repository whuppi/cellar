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
  MyBackend() : super(PartStoreBackend(store: MemoryPartStore()));
}
