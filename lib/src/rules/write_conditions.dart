import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';

/// Throws [ArgumentError] when both conditions are given: a write is either to
/// a key that holds nothing or to an object of one etag.
void checkConditionPair({required bool ifAbsent, required String? ifMatch}) {
  if (ifAbsent && ifMatch != null) {
    throw ArgumentError(
      'ifAbsent and ifMatch cannot be given together: a write is conditional '
      'on an absent key or on one etag, not both',
    );
  }
}

/// [checkConditionPair] for the conditions of [options].
void checkConditionsExclusive(WriteOptions options) =>
    checkConditionPair(ifAbsent: options.ifAbsent, ifMatch: options.ifMatch);

/// What a backend with no conditions does with a write: nothing when
/// [options] carries none, else [CapabilityMissingError] for `conditions`
/// naming [backend], before anything is changed. [ArgumentError] when it
/// carries both.
void refuseWriteConditions(String key, WriteOptions options, String backend) {
  checkConditionsExclusive(options);
  if (options.ifAbsent || options.ifMatch != null) {
    throw conditionsMissing(key, backend);
  }
}

/// What a backend with no conditions does with a delete or a metadata change
/// that carries [ifMatch]: [CapabilityMissingError] for `conditions` naming
/// [backend], before anything is changed.
void refuseMatchCondition(String key, String? ifMatch, String backend) {
  if (ifMatch != null) throw conditionsMissing(key, backend);
}

/// The error for a conditional call on [backend], which has no conditions.
CapabilityMissingError conditionsMissing(String key, String backend) =>
    CapabilityMissingError(
      key: key,
      capability: 'conditions',
      backend: backend,
      needed: 'a call with ifAbsent or ifMatch needs conditions',
    );
