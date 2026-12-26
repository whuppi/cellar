/// Why a sealed object cannot be read, before a layer names the object.
library;

/// What a seal entry shows that this build does not accept.
enum SealProblemKind {
  /// The header does not begin with the mark.
  notASeal,

  /// The header's chunk exponent is out of its range.
  badChunkExponent,

  /// The header names another version.
  laterVersion,

  /// The header has a flag set.
  unknownFlags,

  /// The header or the grant names a cipher number that is not assigned.
  unknownSuite,

  /// The entry, the grant or the run table is malformed.
  badEntry,

  /// The entry has a later layout.
  laterEntry,

  /// The grant has another layout, or a flag this build does not know.
  laterGrant,

  /// The record has a name of the family that this build does not know.
  laterFamilyName,
}

/// A record whose seal cannot be used, found before a key is asked for.
final class SealProblem implements Exception {
  /// A problem of [kind]; [found] is the version or cipher number met.
  const SealProblem(this.kind, {this.found});

  /// What is wrong.
  final SealProblemKind kind;

  /// The version or the cipher number met, or null for another kind.
  final int? found;

  @override
  String toString() =>
      'SealProblem(${kind.name}${found != null ? ', found: $found' : ''})';
}

/// A chunk that does not open at its place.
final class SealChunkFailure implements Exception {
  /// The chunk at [index] did not open.
  const SealChunkFailure(this.index);

  /// The chunk's 0-based index.
  final int index;

  @override
  String toString() => 'SealChunkFailure($index)';
}

/// A body that does not end where its length says.
final class SealEndFailure implements Exception {
  /// The end mark did not open, or the body is shorter or longer than told.
  const SealEndFailure();

  @override
  String toString() => 'SealEndFailure()';
}

/// A grant that opened to a data key the header was not made for.
final class SealCommitmentFailure implements Exception {
  /// The commitment computed from the data key is not the header's.
  const SealCommitmentFailure();

  @override
  String toString() => 'SealCommitmentFailure()';
}
