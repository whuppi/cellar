import 'package:cellar/src/backends/file_system/store/commit_gate.dart';

/// A body that `ObjectCommit.replace` writes into a temp beside the key.
final class FilledBody {
  /// A body that [fill] writes.
  FilledBody(this.fill);

  /// Set by [fill] once it takes bytes that it cannot take again, a caller's
  /// stream: from then on a fill that failed is not run a second time.
  bool begun = false;

  /// Writes the temp, and answers the CRC-32 of the bytes it wrote, or null
  /// when the operating system copied them or `wantCrc` is false: no sidecar
  /// will hold a checksum, so the bytes are not walked for one. [fill] is the
  /// one fill permission of this write: the closure writes through its `os`,
  /// and asks no permission of its own.
  final Future<int?> Function(
    MayChange fill,
    String tempPath, {
    required bool wantCrc,
  })
  fill;
}
