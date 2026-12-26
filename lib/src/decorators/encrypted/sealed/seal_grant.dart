/// The seal entry of an object: its header, the grant of its data key and the
/// table of its runs.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/encryption/wrapping_keys.dart' show ObjectPlace;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show
        encryptedObjectMetadata2_0,
        encryptionFamilyPrefix,
        encryptionHintPrefix,
        sealName;

import 'seal_constants.dart';
import 'seal_header.dart';
import 'seal_problem.dart';

const int _runStartLength = 5;
const int _runLength = _runStartLength + sealSaltLength;
const int _sealedKeyLength = sealKeyLength + sealTagLength;

/// The flags of a grant: the place is bound, alone or with a run table.
const int _placeBound = 1;
const int _placeBoundWithRuns = 3;

/// 2^40 - 1, the greatest start five bytes hold.
const int _maxRunStart = 1099511627775;
const int _maxBucketBytes = 65535;
const int _maxKeyBytes = 4294967295;

const SealProblem _badEntry = SealProblem(SealProblemKind.badEntry);

final RegExp _idCharacters = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

/// A run after the first: the chunks from [start] on, under their own key.
final class SealRun {
  /// A run that begins at chunk [start].
  ///
  /// Throws [ArgumentError] for a [start] below 1 or above 2^40 - 1, and for a
  /// [salt] that is not 16 bytes.
  SealRun({required this.start, required Uint8List salt})
    : _salt = Uint8List.fromList(salt) {
    if (start < 1 || start > _maxRunStart) {
      throw ArgumentError.value(start, 'start', 'is not 1 to 2^40 - 1');
    }
    if (_salt.length != sealSaltLength) {
      throw ArgumentError.value(_salt.length, 'salt', 'a salt is 16 bytes');
    }
  }

  /// The first chunk of the run.
  final int start;

  final Uint8List _salt;

  /// The 16 bytes of the run's salt, a copy.
  Uint8List get salt => Uint8List.fromList(_salt);
}

/// The bytes of a run table. Throws [ArgumentError] for an empty list, for
/// more than 32 runs, for starts that do not rise and for two equal salts.
Uint8List encodeSealRuns(List<SealRun> runs) {
  if (runs.isEmpty || runs.length > sealMaxRuns) {
    throw ArgumentError.value(runs.length, 'runs', 'a table has 1 to 32 runs');
  }
  if (!_runsAgree(runs)) {
    throw ArgumentError('the starts of a table rise, and no two salts equal');
  }
  return Uint8List.fromList([
    ..._bigEndian(runs.length, 2),
    for (final run in runs) ...[
      ..._bigEndian(run.start, _runStartLength),
      ...run._salt,
    ],
  ]);
}

/// The runs of a table. Throws a [SealProblem] when the table is malformed.
List<SealRun> parseSealRuns(Uint8List bytes) {
  if (bytes.length < 2) throw _badEntry;
  final count = bytes[0] * 256 + bytes[1];
  if (count < 1 ||
      count > sealMaxRuns ||
      bytes.length != 2 + _runLength * count) {
    throw _badEntry;
  }
  final runs = <SealRun>[];
  for (var i = 0; i < count; i++) {
    final at = 2 + _runLength * i;
    var start = 0;
    for (var j = 0; j < _runStartLength; j++) {
      start = start * 256 + bytes[at + j];
    }
    if (start == 0) throw _badEntry;
    final salt = Uint8List.sublistView(
      bytes,
      at + _runStartLength,
      at + _runLength,
    );
    runs.add(SealRun(start: start, salt: salt));
  }
  if (!_runsAgree(runs)) throw _badEntry;
  return runs;
}

/// Whether the starts rise and no two salts are equal.
bool _runsAgree(List<SealRun> runs) {
  final salts = <String>{};
  var before = 0;
  for (final run in runs) {
    if (run.start <= before || !salts.add(_textOf(run._salt))) return false;
    before = run.start;
  }
  return true;
}

/// A data key sealed for one place under one wrapping key.
final class SealGrant {
  /// A grant of these values.
  ///
  /// Throws [ArgumentError] for a [cipherId] that is not assigned, a
  /// [wrappingKeyId] outside its rule, a [salt] that is not 32 bytes and a
  /// [sealedDataKey] that is not 48.
  SealGrant({
    required this.cipherId,
    required this.wrappingKeyId,
    required Uint8List salt,
    required Uint8List sealedDataKey,
    required this.hasRuns,
  }) : _salt = Uint8List.fromList(salt),
       _sealedDataKey = Uint8List.fromList(sealedDataKey) {
    if (!sealCipherIsAssigned(cipherId)) {
      throw ArgumentError.value(
        cipherId,
        'cipherId',
        'is not an assigned cipher',
      );
    }
    if (!_isWrappingKeyId(wrappingKeyId)) {
      throw ArgumentError.value(wrappingKeyId, 'wrappingKeyId', 'is not an id');
    }
    if (_salt.length != sealGrantSaltLength) {
      throw ArgumentError.value(_salt.length, 'salt', 'a salt is 32 bytes');
    }
    if (_sealedDataKey.length != _sealedKeyLength) {
      throw ArgumentError.value(
        _sealedDataKey.length,
        'sealedDataKey',
        'a sealed data key is 48 bytes',
      );
    }
  }

  /// Reads a grant: its layout and flags, its cipher, then its length and its
  /// id are judged in this order, and the first that is wrong is the
  /// [SealProblem].
  factory SealGrant.parse(Uint8List bytes) {
    if (bytes.length < 4) throw _badEntry;
    final flags = bytes[1];
    if (bytes[0] != sealGrantLayout ||
        (flags != _placeBound && flags != _placeBoundWithRuns)) {
      throw const SealProblem(SealProblemKind.laterGrant);
    }
    final cipher = bytes[2];
    if (!sealCipherIsAssigned(cipher)) {
      throw SealProblem(SealProblemKind.unknownSuite, found: cipher);
    }
    final saltStart = 4 + bytes[3];
    final keyStart = saltStart + sealGrantSaltLength;
    if (bytes.length != keyStart + _sealedKeyLength) throw _badEntry;
    final id = String.fromCharCodes(bytes, 4, saltStart);
    if (!_isWrappingKeyId(id)) throw _badEntry;
    return SealGrant(
      cipherId: cipher,
      wrappingKeyId: id,
      salt: Uint8List.sublistView(bytes, saltStart, keyStart),
      sealedDataKey: Uint8List.sublistView(bytes, keyStart),
      hasRuns: flags == _placeBoundWithRuns,
    );
  }

  /// The cipher that sealed this grant.
  final int cipherId;

  /// The id of the wrapping key.
  final String wrappingKeyId;

  /// Whether a run table follows the grant.
  final bool hasRuns;

  final Uint8List _salt;
  final Uint8List _sealedDataKey;

  /// The 32 bytes of the grant's salt, a copy.
  Uint8List get salt => Uint8List.fromList(_salt);

  /// The 48 bytes of the sealed data key, a copy.
  Uint8List get sealedDataKey => Uint8List.fromList(_sealedDataKey);

  /// The grant's bytes up to the end of its id.
  Uint8List get clear => Uint8List.fromList([
    sealGrantLayout,
    hasRuns ? _placeBoundWithRuns : _placeBound,
    cipherId,
    wrappingKeyId.length,
    ...ascii.encode(wrappingKeyId),
  ]);

  /// The bytes of the grant.
  Uint8List encode() =>
      Uint8List.fromList([...clear, ..._salt, ..._sealedDataKey]);
}

/// What a grant's tag vouches for beside the data key: the clear part of
/// [grant], [header], [place] and [runs].
///
/// Throws [ArgumentError] for a bucket above 65,535 bytes, a key above
/// 4,294,967,295, a name that is not well-formed UTF-16, and [runs] that the
/// grant's flags do not announce.
Uint8List sealGrantAssociatedData({
  required SealGrant grant,
  required SealHeader header,
  required ObjectPlace place,
  required List<SealRun> runs,
}) {
  _checkAnnounced(grant, runs);
  final bucket = _nameBytes(place.bucket, 'bucket', _maxBucketBytes);
  final key = _nameBytes(place.key, 'key', _maxKeyBytes);
  return Uint8List.fromList([
    ...ascii.encode(sealGrantLabel),
    ...grant.clear,
    ...header.bytes,
    ..._bigEndian(bucket.length, 2),
    ...bucket,
    ..._bigEndian(key.length, 4),
    ...key,
    if (runs.isNotEmpty) ...encodeSealRuns(runs),
  ]);
}

/// The one metadata entry of a sealed object.
final class SealEntry {
  /// An entry of these values. Throws [ArgumentError] when [runs] is not a
  /// table the grant's flags announce.
  SealEntry({
    required this.header,
    required this.grant,
    List<SealRun> runs = const [],
  }) : runs = List.unmodifiable(runs) {
    _checkAnnounced(grant, runs);
  }

  static final RegExp _layoutNumber = RegExp(r'^[1-9][0-9]*$');

  /// The pattern of the entry, from the spec of the stored format.
  static final RegExp _pattern = RegExp(
    encryptedObjectMetadata2_0.fields
        .singleWhere((field) => field.name == sealName)
        .pattern!,
  );

  /// The seal entry in [metadata], or null when the object is not sealed,
  /// whatever hints it has.
  ///
  /// Throws a [SealProblem] for a name of the family this build does not know,
  /// whether or not the object is sealed, and then for the first thing in the
  /// entry that this build does not accept.
  static SealEntry? of(Map<String, String> metadata) {
    for (final name in metadata.keys) {
      if (name.startsWith(encryptionFamilyPrefix) &&
          name != sealName &&
          !name.startsWith(encryptionHintPrefix)) {
        throw const SealProblem(SealProblemKind.laterFamilyName);
      }
    }
    final value = metadata[sealName];
    if (value == null) return null;
    final fields = value.split('.');
    if (_layoutNumber.hasMatch(fields.first) &&
        fields.first != '$sealEntryLayout') {
      throw const SealProblem(SealProblemKind.laterEntry);
    }
    if (!_pattern.hasMatch(value)) throw _badEntry;
    final parts = [for (final text in fields.skip(1)) _bytesOf(text)];
    final header = SealHeader.parse(parts[0]);
    final grant = SealGrant.parse(parts[1]);
    if (grant.hasRuns != (parts.length == 3)) throw _badEntry;
    return SealEntry(
      header: header,
      grant: grant,
      runs: grant.hasRuns ? parseSealRuns(parts[2]) : const [],
    );
  }

  /// The header of the body.
  final SealHeader header;

  /// The grant of the data key.
  final SealGrant grant;

  /// The runs after the first, in order.
  final List<SealRun> runs;

  /// The bytes of the run table, empty with no table.
  Uint8List get runsBytes => runs.isEmpty ? Uint8List(0) : encodeSealRuns(runs);

  /// The entry's value.
  String encode() => [
    '$sealEntryLayout',
    _textOf(header.bytes),
    _textOf(grant.encode()),
    if (runs.isNotEmpty) _textOf(runsBytes),
  ].join('.');

  /// The run that sealed chunk [chunkIndex]: 0 for the first run.
  int runOf(int chunkIndex) =>
      runs.takeWhile((run) => run.start <= chunkIndex).length;
}

/// The hint names of [metadata] that a carry keeps: in order of name by code
/// unit, at most 8, and while the UTF-8 bytes of the names and values kept
/// stay at or below 1,024.
///
/// They are a prefix of the hints in that order: the first that does not fit
/// ends it, also when a later one would fit, so a second reader keeps the same.
Map<String, String> carriedSealHints(Map<String, String> metadata) {
  final names = [
    for (final name in metadata.keys)
      if (name.startsWith(encryptionHintPrefix)) name,
  ]..sort();
  final kept = <String, String>{};
  var bytes = 0;
  for (final name in names.take(sealMaxHintNames)) {
    final value = metadata[name]!;
    bytes += utf8.encode(name).length + utf8.encode(value).length;
    if (bytes > sealMaxHintBytes) break;
    kept[name] = value;
  }
  return kept;
}

bool _isWrappingKeyId(String id) =>
    id.length <= sealMaxWrappingKeyId && _idCharacters.hasMatch(id);

void _checkAnnounced(SealGrant grant, List<SealRun> runs) {
  if (grant.hasRuns != runs.isNotEmpty) {
    throw ArgumentError('the runs are not what the grant announces');
  }
}

String _textOf(Uint8List bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// The bytes of a base64url text without padding. One value has one text: a
/// text that does not encode back to itself is refused.
Uint8List _bytesOf(String text) {
  final Uint8List bytes;
  try {
    bytes = base64Url.decode(base64Url.normalize(text));
  } on FormatException {
    throw _badEntry;
  }
  if (_textOf(bytes) != text) throw _badEntry;
  return bytes;
}

/// The UTF-8 bytes of [text]. A lone surrogate is refused: an encoder replaces
/// it, and two names would then have the same bytes.
Uint8List _nameBytes(String text, String name, int most) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0xD800 || unit > 0xDFFF) continue;
    final next = i + 1 < text.length ? text.codeUnitAt(i + 1) : 0;
    if (unit > 0xDBFF || next < 0xDC00 || next > 0xDFFF) {
      throw ArgumentError.value(text, name, 'is not well-formed UTF-16');
    }
    i++;
  }
  final bytes = utf8.encode(text);
  if (bytes.length > most) {
    throw ArgumentError.value(bytes.length, name, 'is above $most bytes');
  }
  return bytes;
}

/// [value] in [width] bytes, most significant first. By division: a shift
/// works on 32 bits once compiled to JavaScript.
Uint8List _bigEndian(int value, int width) {
  final bytes = Uint8List(width);
  var rest = value;
  for (var i = width - 1; i >= 0; i--) {
    bytes[i] = rest % 256;
    rest = rest ~/ 256;
  }
  return bytes;
}
