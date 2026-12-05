import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/write_options.dart';

/// Throws [ArgumentError] when both conditions are given: a write is either to
/// a key that holds nothing or to an object of one version.
void checkConditionPair({required bool ifAbsent, required String? ifMatch}) {
  if (ifAbsent && ifMatch != null) {
    throw ArgumentError(
      'ifAbsent and ifMatch cannot be given together: a write is conditional '
      'on an absent key or on one version, not both',
    );
  }
}

/// [checkConditionPair] for the conditions of [options].
void checkConditionsExclusive(WriteOptions options) =>
    checkConditionPair(ifAbsent: options.ifAbsent, ifMatch: options.ifMatch);

/// What a backend with no conditions does with a write: nothing when
/// [options] carries none, else [ConditionsUnsupportedError], before anything
/// is changed. [ArgumentError] when it carries both.
void refuseWriteConditions(String key, WriteOptions options) {
  checkConditionsExclusive(options);
  if (options.ifAbsent || options.ifMatch != null) {
    throw ConditionsUnsupportedError(key);
  }
}

/// What a backend with no conditions does with a delete or a metadata change
/// that carries [ifMatch]: [ConditionsUnsupportedError], before anything is
/// changed.
void refuseMatchCondition(String key, String? ifMatch) {
  if (ifMatch != null) throw ConditionsUnsupportedError(key);
}
