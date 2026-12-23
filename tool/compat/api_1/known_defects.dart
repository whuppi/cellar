/// The known defects of Cellar 1.0.0's real code. An entry enters only when it is
/// confirmed on 1.0.0's code, and today's code on the same disk either follows
/// the contract or shows what 1.0.0 showed, for a reason the disk states. A run
/// that uses this table makes the model follow each defect for the ops that meet
/// it, and reports each one; today's code has no table.
library;

import 'dart:typed_data';

import '../core/model.dart';
import '../core/ops.dart';
import '../core/text.dart';

/// D1: a write, a stream write, a copy or a move onto a key that is a bare folder
/// left by deletes is refused, and the store is unchanged. A copy or a move of a
/// missing source is not this case: it answers ObjectNotFoundError.
///
/// Confirmed on the 1.0.0 disk of seed 1 (op 46 wrote `b/k1`, op 89 deleted it,
/// op 99 wrote `b`: `FileSystemException`). The stream write, the copy and the
/// move hit the same refusal on the seed 5 disk (op 32 `move z9 a/b`, with `a/b`
/// left by the delete at op 24) and on the seed 8 disk (op 137 `writeStream c`).
/// Today's code writes the same key on that disk and succeeds, so today follows
/// the contract.
final class BareFolderWrite implements ModelDefect {
  const BareFolderWrite();

  @override
  String get id => 'D1';

  @override
  String get summary =>
      'a write, a stream write, a copy or a move onto a key that is a bare folder '
      'left by deletes is refused and changes nothing';

  @override
  String get cause =>
      '1.0.0 file_system_backend_native.dart: delete (lines 245 to 249) removes '
      'the body and the sidecar and leaves the folders; writeStream renames its '
      'temp over the key (line 149), which is a folder';

  @override
  String get breaks =>
      'lib/src/testing/storage_backend_conformance.dart lines 1136 to 1151 (the '
      'key of a folder is accepted once its objects are deleted)';

  @override
  String get today => 'follows the contract';

  @override
  bool matches(ModelStore state, Op op) => switch (op) {
    WriteOp(:final key) || WriteStreamOp(:final key) => state.isBareFolder(key),
    CopyOp(:final from, :final to) || MoveOp(:final from, :final to) =>
      state.object(from) != null && state.isBareFolder(to),
    _ => false,
  };

  @override
  Answer apply(ModelStore state, Op op) =>
      const Answer.defect('error FileSystemException', 'D1');
}

/// D2: a copy or a move from a source with no sidecar onto an existing key keeps
/// the destination's old content type and metadata, and the body changes.
///
/// Confirmed on the 1.0.0 disk of seed 3: op 81 `move e2 c` gave `c` the content
/// type `application/octet-stream` and `note=red`; op 82 `move a.b c`, where `a.b`
/// has no sidecar, left them on `c` (`head c` answered them). Today's code on the
/// same disk shows the same type and metadata, and it reads the body (0 bytes):
/// the 1.0.0 sidecar records no body identity (format 1, `fileSystemSidecar1_0`,
/// `lib/src/format/specs/file_system/format_1_0.dart` lines 10 to 12), so the disk
/// cannot tell the stale sidecar from a true one. Today's code shows what 1.0.0
/// showed. Today's own copy and move clear the destination's metadata
/// (`cellar 2.0.0`, checked on a fresh store), which the changelog says.
final class StaleMetadataCopy implements ModelDefect {
  const StaleMetadataCopy();

  @override
  String get id => 'D2';

  @override
  String get summary =>
      'a copy or a move from a source with no sidecar onto an existing key keeps '
      'the destination\'s old content type and metadata';

  @override
  String get cause =>
      '1.0.0 file_system_backend_native.dart copy (lines 333 to 342): the source '
      'sidecar is copied only when it exists, and a destination sidecar is never '
      'removed';

  @override
  String get breaks =>
      'lib/src/core/storage_backend.dart lines 232 to 236 (the metadata travels '
      'with the body, so the destination takes the source\'s metadata)';

  @override
  String get today =>
      'shows what 1.0.0 showed: the format 1 sidecar records no body identity, '
      'so the disk cannot tell a stale sidecar from a true one';

  @override
  bool matches(ModelStore state, Op op) {
    final (String from, String to, bool move) = switch (op) {
      CopyOp(:final from, :final to) => (from, to, false),
      MoveOp(:final from, :final to) => (from, to, true),
      _ => ('', '', false),
    };
    return from.isNotEmpty &&
        state.hasObject(from) &&
        !state.hasSidecar(from) &&
        state.hasObject(to) &&
        state.hasSidecar(to);
  }

  @override
  Answer apply(ModelStore state, Op op) {
    final (String from, String to, bool move) = switch (op) {
      CopyOp(:final from, :final to) => (from, to, false),
      MoveOp(:final from, :final to) => (from, to, true),
      _ => throw StateError('D2 applies to copy and move only'),
    };
    state.placeKeepingDestinationFacts(from, to, move: move);
    return const Answer.defect('ok', 'D2');
  }
}

/// D3: on the chunked stack, a write, copy or move whose key is below an object or
/// above one is accepted, where the contract refuses it with `KeyConflictError`.
///
/// Confirmed on 1.0.0's real code: seed 2 op 11 `copy a/b/c a` and seed 3 op 11
/// `write a` (with `a/b_d` in the store) were answered by the release with no
/// error, and its dump of the same disk lists both objects. Its chunked write path
/// (`lib/src/decorators/chunked/chunked_backend.dart`, lines 127 to 156) keeps each
/// key's records under that key's own name and runs no key-shape check.
///
/// Today's code on the same disk shows what 1.0.0 showed: both objects, with the
/// same heads and reads. The chunk layer keeps the records under their names, so
/// the disk holds nothing that tells the accepted write from a valid state. Today
/// refuses a new conflicting write, as the contract says (the `Breaking` line of
/// CHANGELOG.pre.md under 2.0.0-dev.0 covers that refusal).
final class ConflictingChunkedWrite implements ModelDefect {
  const ConflictingChunkedWrite();

  @override
  String get id => 'D3';

  @override
  String get summary =>
      'on the chunked stack, a write, copy or move below or above an object is '
      'accepted, and both objects stay';

  @override
  String get cause =>
      '1.0.0 chunked_backend.dart write path (lines 127 to 156): no key-shape check';

  @override
  String get breaks =>
      'lib/src/core/storage_backend.dart lines 114 to 117 (the key-shape rule)';

  @override
  String get today =>
      'shows what 1.0.0 showed: both objects, with the same heads and reads; '
      'the chunk layer keeps each key\'s records under its own name, so the disk '
      'cannot tell the accepted write from a valid state';

  @override
  bool matches(ModelStore state, Op op) {
    final (String target, String? source) = switch (op) {
      WriteOp(:final key) || WriteStreamOp(:final key) => (key, null),
      CopyOp(:final from, :final to) => (to, from),
      MoveOp(:final from, :final to) => (to, from),
      _ => ('', null),
    };
    if (target.isEmpty) return false;
    if (source != null && state.object(source) == null) return false;
    for (final existing in state.keys) {
      if (existing == target) continue;
      if (target.startsWith('$existing/') || existing.startsWith('$target/')) {
        return true;
      }
    }
    return false;
  }

  @override
  Answer apply(ModelStore state, Op op) {
    switch (op) {
      case WriteOp(
        :final key,
        :final size,
        :final salt,
        :final contentType,
        :final metadata,
      ):
        state.putAccepted(
          key,
          ModelObject(bodyOf(size, salt), contentType, Map.of(metadata)),
        );
      case WriteStreamOp(
        :final key,
        :final size,
        :final salt,
        :final contentType,
        :final metadata,
      ):
        state.putAccepted(
          key,
          ModelObject(bodyOf(size, salt), contentType, Map.of(metadata)),
        );
      case CopyOp(:final from, :final to):
        final source = state.object(from)!;
        state.putAccepted(
          to,
          ModelObject(
            source.bytes,
            source.contentType,
            Map.of(source.metadata),
          ),
        );
      case MoveOp(:final from, :final to):
        final source = state.object(from)!;
        state.removeAccepted(from);
        state.putAccepted(to, source);
      default:
        throw StateError('D3 applies to writes, copies and moves only');
    }
    return const Answer.defect('error AcceptedConflictingWrite', 'D3');
  }
}

/// D4: on the encrypted stack, a write of zero bytes is accepted, and a read, a
/// copy or a move from the object it leaves fails with `CorruptedFileError`. The
/// failed copy or move changes nothing.
///
/// Confirmed on 1.0.0's real code: seed 1 op 39 `writeStream k1/x.y size=0` was
/// answered ok, and a fresh read of `k1/x.y` answered `CorruptedFileError`
/// (`ciphertext shorter than its own framing`, from `_resolveGeometry` in
/// `lib/src/decorators/encrypted/encrypted_backend.dart`, lines 528 to 540).
/// Seed 2 op 35 `write dir.sub/sub2 size=0` (buffered) is the same: ok, then the
/// read at op 43 fails. A write of zero bytes leaves the framing alone, 36 bytes,
/// with an original size of 0 in the sidecar; `_resolveGeometry` then reads a
/// payload of 4 bytes, which is no more than the chunk MAC, and refuses it.
///
/// Today's code reads the same object on the same disk as zero bytes, so today
/// follows the contract. The model's copy of the object keeps the mark until a
/// write, a delete or a continuing build replaces it.
final class EmptyEncryptedStream implements ModelDefect {
  /// [conflictsAccepted] is set on a stack whose chunk layer accepts a conflicting write
  /// (`chunkedEncrypted`): there the zero-byte write is accepted with the conflict and
  /// the object is unreadable all the same. On the flat encrypted stack a conflicting
  /// write is refused, so no object is made.
  const EmptyEncryptedStream({this.conflictsAccepted = false});

  final bool conflictsAccepted;

  @override
  String get id => 'D4';

  @override
  String get summary =>
      'on the encrypted stack, a write of zero bytes is accepted, and a read, a '
      'copy or a move from its object fails with CorruptedFileError';

  @override
  String get cause =>
      '1.0.0 encrypted_backend.dart _resolveGeometry (lines 528 to 540): an '
      'original size of 0 leaves a payload of 4 bytes after the 32-byte header, '
      'not more than the 4-byte chunk MAC, which it refuses';

  @override
  String get breaks =>
      'lib/src/core/storage_backend.dart line 137 (a written object reads back as '
      'written)';

  @override
  String get today =>
      'follows the contract: today reads the same object as zero bytes, and a '
      'copy and a move from it succeed';

  @override
  bool matches(ModelStore state, Op op) => switch (op) {
    WriteOp(:final key, :final size) ||
    WriteStreamOp(
      :final key,
      :final size,
    ) => size == 0 && (conflictsAccepted || !state.conflicts(key)),
    ReadOp(:final key) => state.unreadableError(key) != null,
    // The copy reads the source before the destination is touched (encrypted_backend.dart
    // :411 and :538), so a conflicting destination does not change the answer, on any
    // encrypted stack (tlogs/d4-flat-red.log; chunkedEncrypted 304 op 57).
    CopyOp(:final from) ||
    MoveOp(:final from) => state.unreadableError(from) != null,
    _ => false,
  };

  @override
  Answer apply(ModelStore state, Op op) {
    switch (op) {
      case WriteOp(:final key, :final contentType, :final metadata)
          when conflictsAccepted && state.conflicts(key):
        state.putAccepted(
          key,
          ModelObject(Uint8List(0), contentType, Map.of(metadata)),
        );
        state.markUnreadable(key, 'CorruptedFileError');
        return const Answer.defect('error AcceptedConflictingWrite', 'D4');
      case WriteStreamOp(:final key, :final contentType, :final metadata)
          when conflictsAccepted && state.conflicts(key):
        state.putAccepted(
          key,
          ModelObject(Uint8List(0), contentType, Map.of(metadata)),
        );
        state.markUnreadable(key, 'CorruptedFileError');
        return const Answer.defect('error AcceptedConflictingWrite', 'D4');
      case WriteOp(:final key) || WriteStreamOp(:final key):
        state.applyContract(op);
        state.markUnreadable(key, 'CorruptedFileError');
        return const Answer.defect('ok', 'D4');
      case ReadOp(:final key):
        return Answer.defect('error ${state.unreadableError(key)}', 'D4');
      case CopyOp(:final from) || MoveOp(:final from):
        return Answer.defect('error ${state.unreadableError(from)}', 'D4');
      default:
        throw StateError('D4 applies to a write, a read, a copy and a move');
    }
  }
}

/// D5: on the plain stack, a copy or a move from a missing source answers
/// ObjectNotFoundError, as the contract says, but first leaves the destination's
/// folders on the disk. A later write to one of those names is refused by D1.
///
/// The folder is made before the source is read: the plain copy creates the
/// destination's parent (`file_system_backend_native.dart` line 336) and then
/// copies the body, which throws for a missing source (line 337). A move is a
/// copy then a delete (`storage_scope.dart`, `move`), so it fails in the copy.
/// Confirmed on the 1.0.0 disks of seed 8 (op 8 `copy a/b c/d.e` with `a/b`
/// missing, then op 17 `write c` refused with FileSystemException) and seed 7
/// (op 4 `move k1 b/k2`, then op 10 `write b` refused). The encrypted stack leaves
/// no folder on the same ops (seed 8 op 17 answers ok there), so it has no D5.
/// Today's code on the seed 8 plain disk after op 16 answers `write c` ok and
/// lists `c` as the written object, with no folder object under `c`.
final class LeftoverFolder implements ModelDefect {
  const LeftoverFolder();

  @override
  String get id => 'D5';

  @override
  String get summary =>
      'on the plain stack, a copy or a move from a missing source leaves its '
      'destination folders, so a later write to one of those names is refused';

  @override
  String get cause =>
      '1.0.0 file_system_backend_native.dart copy (lines 336 and 337): the '
      'destination parent is created before the body copy, which throws for a '
      'missing source; storage_scope.dart move is copy then delete';

  @override
  String get breaks =>
      'lib/src/core/storage_backend.dart lines 114 to 117 and the copy contract (a '
      'failed copy changes nothing)';

  @override
  String get today => 'follows the contract';

  @override
  bool matches(ModelStore state, Op op) => switch (op) {
    CopyOp(:final from) || MoveOp(:final from) => state.object(from) == null,
    _ => false,
  };

  @override
  Answer apply(ModelStore state, Op op) {
    switch (op) {
      case CopyOp(:final to) || MoveOp(:final to):
        state.leaveFoldersOf(to);
        return const Answer.defect('error ObjectNotFoundError', 'D5');
      default:
        throw StateError('D5 applies to a copy and a move only');
    }
  }
}

/// The defects a 1.0.0 build follows on the plain stack, in table order.
const List<ModelDefect> api1KnownDefects = [
  BareFolderWrite(),
  LeftoverFolder(),
  StaleMetadataCopy(),
];

/// The defects a 1.0.0 build follows on the encrypted stack, in order. D1 comes
/// first: a zero-byte write to a bare folder is refused, not stored. D4 comes
/// before D2, so an unreadable source is not taken by D2.
const List<ModelDefect> api1EncryptedKnownDefects = [
  BareFolderWrite(),
  EmptyEncryptedStream(),
];

/// The defects a 1.0.0 build follows on the chunked stack.
const List<ModelDefect> api1ChunkedKnownDefects = [ConflictingChunkedWrite()];

/// The table the release's [stack] follows, under the name every api gives it.
List<ModelDefect> knownDefectsOfStack(String stack) =>
    api1KnownDefectsFor(stack);

/// The table the release's [stack] follows: the chunked table for `chunked`, the
/// encrypted table for `encrypted`, the plain table for the rest.
List<ModelDefect> api1KnownDefectsFor(String stack) => switch (stack) {
  'chunked' ||
  'chunked64' ||
  'webPlain' ||
  'webChunk64' => api1ChunkedKnownDefects,
  'encrypted' => api1EncryptedKnownDefects,
  // The table of the chunk layer under encryption, from the evidence of its runs: a
  // zero-byte write is unreadable even when the chunk layer accepted it with a conflict
  // (D4 comes first, so it answers the conflicting zero-byte write); the chunk layer
  // accepts a conflicting write (D3). D1, D2 and D5 are not shown on this stack
  // (tlogs/conditions-*.log): D2 is absent (the encrypted copy takes the source's
  // metadata), and the rest are tested before they are listed.
  'chunkedEncrypted' || 'webEncrypted' => [
    EmptyEncryptedStream(conflictsAccepted: true),
    ...api1ChunkedKnownDefects,
  ],
  _ => api1KnownDefects,
};
