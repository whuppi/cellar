import 'dart:convert';

import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/spec_types.dart' show RecordSpec;
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemBody2_0, fileSystemPreviousEntry2_0, fileSystemSidecar2_0;
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/instants.dart';
import 'package:cellar/src/foundation/stored_json.dart';

/// The etag of an object: an opaque token that a commit changes, and that
/// `ifMatch` compares for equality only.
///
/// When the sidecar's entry describes the body, the etag is that entry's
/// [rev]: a random token every commit of the body or of its metadata writes.
/// Otherwise (a body with no sidecar or a sidecar with no rev, or a body
/// replaced from outside) the etag is the weak form: the body's time, the
/// sidecar's time (`0` for none) and the size, each in base 36, joined by `-`.
/// The weak form is the quick check's hole: a body replaced from outside with
/// the same size and inside the disk's time step keeps it. The two forms cannot
/// collide: the weak form holds two `-`, and a rev holds none.
String objectEtag({
  required int bodyModified,
  required int? sidecarModified,
  required int size,
  required String? rev,
}) {
  if (rev != null) return rev;
  return '${bodyModified.toRadixString(36)}-'
      '${(sidecarModified ?? 0).toRadixString(36)}-'
      '${size.toRadixString(36)}';
}

/// The etag of the body [size] bytes modified at [bodyModified] with [entry]
/// as its sidecar entry: the entry's rev when its body identity describes that
/// body, otherwise the weak time form.
String fileSystemEtag({
  required int bodyModified,
  required int? sidecarModified,
  required int size,
  required SidecarEntry entry,
}) {
  final describes = entry.body?.matches(size, bodyModified) ?? false;
  return objectEtag(
    bodyModified: bodyModified,
    sidecarModified: sidecarModified,
    size: size,
    rev: describes ? entry.rev : null,
  );
}

/// The field every sidecar this code writes carries, and the value it writes
/// in it: the fixed mark that tells cellar's own sidecar from a caller's JSON
/// file whatever other fields a later build adds to the record.
const String sidecarMarkField = 'v';

/// The version [sidecarMarkField] holds in a sidecar this code writes.
const int sidecarMarkVersion = 1;

/// The identity of one body: the size and modification time the filesystem
/// reported for it, and the CRC-32 of its bytes when they passed through
/// Dart. The modification time is in microseconds since the epoch, UTC.
final class BodyIdentity {
  /// An identity of [size] bytes last modified at [modified].
  const BodyIdentity({
    required this.size,
    required this.modified,
    this.crc32,
    this.carried = Carried.none,
  });

  /// Length in bytes.
  final int size;

  /// Modification time: the body's time as the system's `stat` answers it, cut
  /// (never rounded) to whole microseconds since the epoch, UTC. A reader
  /// compares it with its own `stat` of the body, exactly.
  final int modified;

  /// CRC-32 of the bytes; null when nothing walked over them: the operating
  /// system copied them, or the write kept no checksum.
  final int? crc32;

  /// Fields of this identity that this build does not know, kept so a rewrite
  /// writes them back while the body has this size and time. A body with
  /// another size or time has another identity, and these fields go with the
  /// old one.
  final Carried carried;

  /// Whether a body of [size] bytes last modified at [modified] is this one.
  bool matches(int size, int modified) =>
      this.size == size && this.modified == modified;

  /// The identity as a record checked against the body spec, for the sidecar
  /// that holds it.
  BuiltRecord built() => buildRecord(fileSystemBody2_0, {
    'size': size,
    'modified': modified,
    if (crc32 case final crc?) 'crc32': Crc32.text(crc),
  }, carried: carried);

  static final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

  /// Whether [raw] is null or an identity as [built] writes it: `size` and
  /// `modified` integers, and `crc32` absent or eight lower-case hex digits.
  /// An identity inside a marked sidecar may carry fields this build does not
  /// know.
  static bool _isWritten(Object? raw, {bool marked = false}) {
    if (raw == null) return true;
    if (raw is! Map) return false;
    if (!marked) {
      for (final key in raw.keys) {
        if (key != 'size' && key != 'modified' && key != 'crc32') return false;
      }
    }
    final crc = raw['crc32'];
    return raw['size'] is int &&
        raw['modified'] is int &&
        (!raw.containsKey('crc32') || crc is String && _crcText.hasMatch(crc));
  }

  static BodyIdentity? _parse(DecodedRecord? decoded) {
    if (decoded == null) return null;
    final size = decoded.known['size'];
    final modified = decoded.known['modified'];
    if (size is! int || modified is! int) return null;
    final crc = decoded.known['crc32'];
    return BodyIdentity(
      size: size,
      modified: modified,
      crc32: crc is String ? int.tryParse(crc, radix: 16) : null,
      carried: decoded.carried,
    );
  }
}

/// A content type and metadata, with the identity of the body they were
/// written with and the rev of the commit that wrote them.
final class SidecarEntry {
  /// An entry.
  const SidecarEntry({
    required this.contentType,
    required this.metadata,
    this.body,
    this.rev,
    this.agedFrom,
    this.carried = Carried.none,
  });

  /// What a key without a sidecar has.
  static const SidecarEntry none = SidecarEntry(
    contentType: null,
    metadata: {},
  );

  /// The content type, or null.
  final String? contentType;

  /// The custom metadata.
  final Map<String, String> metadata;

  /// The body these were written with; null in a sidecar that carries none
  /// and for the previous object of a key that held none.
  final BodyIdentity? body;

  /// The rev of the commit that wrote this entry: an opaque token, compared for
  /// equality only. Null in a sidecar written before revs.
  final String? rev;

  /// The time cellar counts the object's age from, or null when it has no
  /// stamp. Written by a write or by an `AgeStamper.stamp`, which keeps every
  /// other field of the entry as it was.
  final DateTime? agedFrom;

  /// Fields of this entry (or of the sidecar at its top level) that this build
  /// does not know, kept so a rewrite writes them back.
  final Carried carried;

  /// Whether this entry says nothing: no content type and no metadata.
  bool get isEmpty => contentType == null && metadata.isEmpty;

  /// The fields this build knows, as the entry writes them, with its body
  /// already built.
  Map<String, Object?> _fields(BuiltRecord? body) => {
    sidecarMarkField: sidecarMarkVersion,
    'contentType': contentType,
    'metadata': metadata,
    'body': body,
    if (rev case final rev?) 'rev': rev,
    if (agedFrom case final agedFrom?)
      'agedFrom': agedFrom.toUtc().microsecondsSinceEpoch,
  };

  /// The entry as a checked record of [spec], its body built first.
  BuiltRecord built(RecordSpec spec) =>
      buildRecord(spec, _fields(body?.built()), carried: carried);

  /// Whether [raw] is an entry as cellar writes one: `contentType` and
  /// `metadata` present and typed, `body` null or absent or a [BodyIdentity]
  /// as it writes one, `rev` absent or a string, `agedFrom` absent or an
  /// integer. A marked record may carry any other field; one without the mark
  /// may carry no key but `contentType` and `metadata`.
  static bool _isWritten(Object? raw) {
    if (raw is! Map) return false;
    final isMarked = raw.containsKey(sidecarMarkField);
    if (isMarked) {
      final mark = raw[sidecarMarkField];
      if (mark is! int || mark < 1) return false;
    } else {
      for (final key in raw.keys) {
        if (key != 'contentType' && key != 'metadata') return false;
      }
    }
    final contentType = raw['contentType'];
    final metadata = raw['metadata'];
    return raw.containsKey('contentType') &&
        (contentType == null || contentType is String) &&
        metadata is Map &&
        metadata.entries.every((e) => e.key is String && e.value is String) &&
        BodyIdentity._isWritten(raw['body'], marked: isMarked) &&
        (!raw.containsKey('rev') || raw['rev'] is String) &&
        (!raw.containsKey('agedFrom') || raw['agedFrom'] is int);
  }

  static SidecarEntry _parse(DecodedRecord decoded) {
    final known = decoded.known;
    final contentType = known['contentType'];
    final metadata = known['metadata'];
    final rev = known['rev'];
    final agedFrom = known['agedFrom'];
    return SidecarEntry(
      contentType: contentType is String ? contentType : null,
      // Entries that are not strings are dropped one by one, so a corrupt
      // value costs that entry and never a TypeError at a distant read.
      metadata: metadata is Map
          ? {
              for (final e in metadata.entries)
                if (e.key is String && e.value is String)
                  e.key as String: e.value as String,
            }
          : const {},
      body: BodyIdentity._parse(decoded.nested('body')),
      rev: rev is String ? rev : null,
      agedFrom: agedFrom is int ? instantOfMicros(agedFrom) : null,
      carried: decoded.carried,
    );
  }
}

/// The content of a `<key>.meta.json` file: the current object's entry,
/// and, when a replace was prepared, the entry of the object it replaced.
///
/// The top-level `contentType` and `metadata` repeat the current entry's
/// fields, so a reader that reads only those fields finds the current entry.
final class Sidecar {
  /// A sidecar for [current], remembering [previous] when given.
  const Sidecar({required this.current, this.previous});

  /// The entry of the object the key holds once the replace is complete.
  final SidecarEntry current;

  /// The entry of the object the key held when the replace began; null when
  /// the body was not being replaced.
  final SidecarEntry? previous;

  /// The sidecar in [bytes], or null when they are not a JSON object.
  static Sidecar? parse(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = decodeStoredJson(bytes);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final marked =
        decoded[sidecarMarkField] is int &&
        (decoded[sidecarMarkField]! as int) >= 1;
    if (!marked) {
      for (final key in decoded.keys) {
        if (key == 'body' ||
            key == 'rev' ||
            key == 'agedFrom' ||
            key == 'previous') {
          return null;
        }
      }
    }
    final top = decodeRecord(fileSystemSidecar2_0, decoded);
    final previous = top.nested('previous');
    return Sidecar(
      current: SidecarEntry._parse(top),
      previous: previous == null ? null : SidecarEntry._parse(previous),
    );
  }

  /// Whether [bytes] are, as a whole, a sidecar as cellar writes one: a JSON
  /// object carrying cellar's mark and `contentType` (a string or null) and
  /// `metadata` (an object of strings), with an optional `body`, `rev` and
  /// `agedFrom`, and an optional marked `previous` entry of the same shape; or
  /// a sidecar without the mark carrying only `contentType` and `metadata`
  /// (the shape version 1.0.0 wrote). A marked record may carry further fields
  /// a later build wrote.
  /// It is stricter than [parse], which accepts what a damaged file holds: a
  /// file that fails it is not known to be cellar's own, and cellar never
  /// removes it.
  static bool isWrittenByCellar(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = decodeStoredJson(bytes);
    } on FormatException {
      return false;
    }
    if (!SidecarEntry._isWritten(decoded)) return false;
    final whole = decoded as Map;
    if (!whole.containsKey('previous')) return true;
    final previous = whole['previous'];
    return previous is Map &&
        previous.containsKey(sidecarMarkField) &&
        SidecarEntry._isWritten(previous);
  }

  /// Whether [bytes], which [isWrittenByCellar] accepts, carry no mark, as the
  /// sidecars of version 1.0.0.
  static bool isUnmarked(List<int> bytes) =>
      !(decodeStoredJson(bytes) as Map).containsKey(sidecarMarkField);

  /// The sidecar as the bytes of its file.
  List<int> encode() {
    final built = buildRecord(fileSystemSidecar2_0, {
      ...current._fields(current.body?.built()),
      if (previous case final previous?)
        'previous': previous.built(fileSystemPreviousEntry2_0),
    }, carried: current.carried);
    return utf8.encode(jsonEncode(built.map));
  }

  /// The entry that belongs to the body of [size] bytes last modified at
  /// [modified]. A body that matches both generations reads as current: a
  /// commit never leaves its two generations with the same size and time.
  SidecarEntry resolve({required int size, required int modified}) {
    final previous = this.previous;
    final isPrevious = previous?.body?.matches(size, modified) ?? false;
    final isCurrent = current.body?.matches(size, modified) ?? false;
    if (isPrevious && !isCurrent) return previous!;
    return current;
  }
}
