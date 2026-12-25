import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';

/// An old object as a change of its key meets it: one that was read, or a
/// damaged one, which a change that needs nothing of it removes or replaces.
final class StandingOldObject {
  /// The standing of [_object], whose information [_infoOf] gives.
  const StandingOldObject(this._object, this._infoOf);

  final OldObject _object;
  final ObjectInfo Function(OldObject object) _infoOf;

  /// The bytes of the body, 0 when a damaged record does not tell.
  int get size => _object.size;

  /// What a caller sees of the object, or the error that says why it cannot be
  /// read.
  ObjectInfo get whole => switch (_object.damage) {
    null => _infoOf(_object),
    final damage => throw damage,
  };

  /// Throws when the object does not meet the condition. An etag cannot be
  /// compared with a damaged record: its error is thrown.
  void checkCondition({required bool ifAbsent, required String? ifMatch}) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = ifAbsent && _object.damage != null ? null : whole.etag;
    if (!ifAbsent && actual == ifMatch) return;
    throw PreconditionFailedError(
      _object.key,
      expected: ifMatch,
      actual: actual,
    );
  }
}
