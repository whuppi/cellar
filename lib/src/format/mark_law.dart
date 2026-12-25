/// Where each format owner keeps its mark, and the two field names every mark
/// carries.
///
/// The place and the two field names never change, for any format, for life:
/// a reader finds the mark before it knows which format the store is in, so
/// the place and `v` and `minor` are the one thing a later build must still
/// read.
library;

import 'package:cellar/src/contract/errors.dart' show IncompatibleStoreError;
import 'package:cellar/src/format/specs.dart';

/// The mark of one owner: its place in the store, the field that holds the
/// major and the field that holds the minor.
final class MarkLaw {
  /// The mark of [owner], kept at [place].
  const MarkLaw({
    required this.owner,
    required this.place,
    this.majorField = 'v',
    this.minorField = 'minor',
  });

  /// The owner's name, as in `formatSpecs`.
  final String owner;

  /// The mark's name in the store, as its spec names it.
  final String place;

  /// The field holding the major.
  final String majorField;

  /// The field holding the minor.
  final String minorField;
}

/// The encryption layer's owner name, as the format table and the specs key it.
const encryptionOwner = 'encryption';

/// The minor this build writes into [owner]'s mark: the minor of the owner's
/// newest spec.
int buildMinorOf(String owner) => formatSpecs[owner]!.last.minor;

/// The mark of every owner that keeps one.
const markLaws = [
  MarkLaw(owner: 'file_system', place: '.cellar/format'),
  MarkLaw(owner: 'indexed_db', place: 'reserved/format'),
  MarkLaw(owner: 'encryption', place: '.cellar-state-encrypted'),
  MarkLaw(owner: 'part_store', place: '.cellar/format'),
];

/// The mark field naming the lowest minor of its owner that may change the
/// store. Absent means 0.
const writerField = 'writer';

/// Whether a build may change the store of [owner] when the mark says [writer]
/// is the lowest minor that may: a build whose minor is below it reads only.
bool mayWrite(String owner, int? writer) =>
    (writer ?? 0) <= buildMinorOf(owner);

/// The mark field naming the lowest minor of its owner that may use the store.
/// Absent means 0.
const readerField = 'reader';

/// Whether a build may use the store of [owner] when the mark says [reader] is
/// the lowest minor that may: a build below it refuses every call.
bool mayRead(String owner, int? reader) => (reader ?? 0) <= buildMinorOf(owner);

/// The one shape of a refusal by a `writer` or `reader` gate: the error of an
/// owner whose mark asks for [requiredMinor] of [owner]'s format. [readable]
/// is true for a `writer` gate (the store may be read but not changed) and
/// false for a `reader` gate (no call may use the store). [major] is the
/// store's major, which this build opens; [oldestMajor] the oldest it opens.
IncompatibleStoreError gateRefusal({
  required String owner,
  required String key,
  required int major,
  required int oldestMajor,
  required int requiredMinor,
  required bool readable,
}) => IncompatibleStoreError(
  key: key,
  found: major,
  opensOldest: oldestMajor,
  opensNewest: major,
  readable: readable,
  requiredMinor: requiredMinor,
  buildMinor: buildMinorOf(owner),
);
