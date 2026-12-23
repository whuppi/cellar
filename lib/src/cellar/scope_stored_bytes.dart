import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/rules/key_validation.dart';

/// The reports of [_inner] that concern the keys under [_scoped] (the scope's
/// key prefix and its slash, or nothing), with that prefix stripped, and none
/// that concerns a record.
final class ScopedStoredBytes implements StoredBytesReporter {
  /// The reports of the backend, for the keys of one scope.
  ScopedStoredBytes(this._inner, this._scoped);

  final StoredBytesReporter _inner;
  final String _scoped;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    return _inner.listen((report) {
      switch (report) {
        case StoredBytesChanged():
          if (report.key.startsWith(_scoped) && !isStateKey(report.key)) {
            onReport(
              StoredBytesChanged(
                report.key.substring(_scoped.length),
                before: report.before,
                after: report.after,
              ),
            );
          }
        case StoredBytesChanging():
          if (report.key.startsWith(_scoped) && !isStateKey(report.key)) {
            onReport(
              StoredBytesChanging(
                report.key.substring(_scoped.length),
                before: report.before,
              ),
            );
          }
        case StoredBytesUnknown():
          if (report.prefix.startsWith(_scoped)) {
            onReport(
              StoredBytesUnknown(report.prefix.substring(_scoped.length)),
            );
          } else if (_scoped.startsWith(report.prefix)) {
            onReport(const StoredBytesUnknown(''));
          }
      }
    });
  }
}
