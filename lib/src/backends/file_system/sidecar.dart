import 'dart:convert';

import 'package:cellar/src/core/crc32.dart';

/// The version of an object whose body was last modified at [bodyModified] and
/// whose metadata file was last modified at [sidecarModified], both in
/// microseconds since the epoch; [sidecarModified] is null for an object that
/// has no metadata file.
///
/// Every commit of a bucket stamps the body or the metadata file it writes
/// with a time that no other commit of the bucket has, so two commits never
/// give one pair of times. The text is the body's time and the metadata
/// file's, each in base 36, joined by `-`, with `0` for no metadata file.
String objectVersion(int bodyModified, int? sidecarModified) =>
    '${bodyModified.toRadixString(36)}-'
    '${(sidecarModified ?? 0).toRadixString(36)}';

/// The identity of one body: the size and modification time the filesystem
/// reported for it, and the CRC-32 of its bytes when they passed through
/// Dart. The modification time is in microseconds since the epoch, UTC.
final class BodyIdentity {
  /// An identity of [size] bytes last modified at [modified].
  const BodyIdentity({required this.size, required this.modified, this.crc32});

  /// Length in bytes.
  final int size;

  /// Modification time, in microseconds since the epoch, UTC.
  final int modified;

  /// CRC-32 of the bytes; null when nothing walked over them: the operating
  /// system copied them, or the write kept no checksum.
  final int? crc32;

  /// Whether a body of [size] bytes last modified at [modified] is this one.
  bool matches(int size, int modified) =>
      this.size == size && this.modified == modified;

  /// The identity as the JSON object a sidecar stores.
  Map<String, Object?> toJson() => {
    'size': size,
    'modified': modified,
    if (crc32 case final crc?) 'crc32': Crc32.text(crc),
  };

  static final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

  /// Whether [raw] is null or an identity as [toJson] writes it: `size` and
  /// `modified` integers, and `crc32` absent or eight lower-case hex digits.
  static bool _isWritten(Object? raw) {
    if (raw == null) return true;
    if (raw is! Map) return false;
    for (final key in raw.keys) {
      if (key != 'size' && key != 'modified' && key != 'crc32') return false;
    }
    final crc = raw['crc32'];
    return raw['size'] is int &&
        raw['modified'] is int &&
        (!raw.containsKey('crc32') || crc is String && _crcText.hasMatch(crc));
  }

  static BodyIdentity? _parse(Object? raw) {
    if (raw is! Map) return null;
    final size = raw['size'];
    final modified = raw['modified'];
    if (size is! int || modified is! int) return null;
    final crc = raw['crc32'];
    return BodyIdentity(
      size: size,
      modified: modified,
      crc32: crc is String ? int.tryParse(crc, radix: 16) : null,
    );
  }
}

/// A content type and metadata, with the identity of the body they were
/// written with when the sidecar knows it.
final class SidecarEntry {
  /// An entry.
  const SidecarEntry({
    required this.contentType,
    required this.metadata,
    this.body,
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

  /// The body these were written with; null in a sidecar from version 1.0.0
  /// and for the previous object of a key that held none.
  final BodyIdentity? body;

  /// Whether this entry says nothing: no content type and no metadata.
  bool get isEmpty => contentType == null && metadata.isEmpty;

  /// Whether this entry has exactly [otherContentType] and [otherMetadata].
  bool hasContentOf(
    String? otherContentType,
    Map<String, String> otherMetadata,
  ) =>
      contentType == otherContentType &&
      metadata.length == otherMetadata.length &&
      metadata.entries.every((e) => otherMetadata[e.key] == e.value);

  Map<String, Object?> _toJson() => {
    'contentType': contentType,
    'metadata': metadata,
    'body': body?.toJson(),
  };

  /// Whether [raw] is an entry as cellar writes one: `contentType` and
  /// `metadata` present and typed, `body` null or absent or a [BodyIdentity]
  /// as it writes one, and no key but those and [extra].
  static bool _isWritten(Object? raw, {String? extra}) {
    if (raw is! Map) return false;
    for (final key in raw.keys) {
      if (key != 'contentType' &&
          key != 'metadata' &&
          key != 'body' &&
          key != extra) {
        return false;
      }
    }
    final contentType = raw['contentType'];
    final metadata = raw['metadata'];
    return raw.containsKey('contentType') &&
        (contentType == null || contentType is String) &&
        metadata is Map &&
        metadata.entries.every((e) => e.key is String && e.value is String) &&
        BodyIdentity._isWritten(raw['body']);
  }

  static SidecarEntry _parse(Map<Object?, Object?> raw) {
    final contentType = raw['contentType'];
    final metadata = raw['metadata'];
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
      body: BodyIdentity._parse(raw['body']),
    );
  }
}

/// The content of a `<key>.meta.json` file: the current object's entry,
/// and, when a replace was prepared, the entry of the object it replaced.
///
/// The top-level `contentType` and `metadata` are the fields version 1.0.0
/// wrote, and an older build still reads the current entry from them.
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
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final previous = decoded['previous'];
    return Sidecar(
      current: SidecarEntry._parse(decoded),
      previous: previous is Map ? SidecarEntry._parse(previous) : null,
    );
  }

  /// Whether [bytes] are, as a whole, a sidecar as cellar writes one, in
  /// version 1.0.0 or since: a JSON object with `contentType` (a string or
  /// null) and `metadata` (an object of strings), and nothing else but a
  /// `body` and a `previous` entry of the same shape, at either level. It is
  /// stricter than [parse], which accepts what an older or damaged file holds:
  /// a file that fails it is not known to be cellar's own, and cellar never
  /// removes it.
  static bool isWrittenByCellar(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return false;
    }
    if (!SidecarEntry._isWritten(decoded, extra: 'previous')) return false;
    final whole = decoded as Map;
    return !whole.containsKey('previous') ||
        SidecarEntry._isWritten(whole['previous']);
  }

  /// The sidecar as the bytes of its file.
  List<int> encode() => utf8.encode(
    jsonEncode({
      ...current._toJson(),
      if (previous case final previous?) 'previous': previous._toJson(),
    }),
  );

  /// The entry that belongs to the body of [size] bytes last modified at
  /// [modified].
  ///
  /// [bodyCrc32] computes the CRC-32 of that body; it is called only when
  /// the two generations cannot be told apart by size and time and differ
  /// in what they say.
  Future<SidecarEntry> resolve({
    required int size,
    required int modified,
    required Future<int> Function() bodyCrc32,
  }) async {
    final previous = this.previous;
    final previousBody = previous?.body;
    final isPrevious = previousBody?.matches(size, modified) ?? false;
    final isCurrent = current.body?.matches(size, modified) ?? false;
    if (isPrevious && !isCurrent) return previous!;
    if (isPrevious &&
        isCurrent &&
        !current.hasContentOf(previous!.contentType, previous.metadata)) {
      final previousCrc = previousBody!.crc32;
      final currentCrc = current.body!.crc32;
      if (previousCrc != null && currentCrc != null) {
        final actual = await bodyCrc32();
        if (actual != currentCrc && actual == previousCrc) return previous;
      }
    }
    return current;
  }
}
