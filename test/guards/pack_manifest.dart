/// The manifest of each tag folder under test/fixtures/compat/: the SHA-256 of
/// every pack the folder holds, read from the files. The guard that checks it
/// and the one reader of the folder's packs live here, so no list of packs is
/// kept in two places.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../tool/compat/core/pack.dart' show packPathOf;

/// The file every tag folder carries beside its stores.
const manifestName = 'MANIFEST.json';

/// The file endings that are packs: a store written by a release's real code.
const packEndings = ['.cellarpack.gz', '.idb.json.gz'];

const _k = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const _mask = 0xffffffff;

int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & _mask;

/// The SHA-256 digest of [input] as 64 lower-case hex digits (FIPS 180-4).
String sha256Hex(List<int> input) {
  final bits = input.length * 8;
  final message = <int>[...input, 0x80];
  while (message.length % 64 != 56) {
    message.add(0);
  }
  final high = bits ~/ 0x100000000;
  final low = bits & _mask;
  for (final word in [high, low]) {
    message.addAll([
      (word >>> 24) & 0xff,
      (word >>> 16) & 0xff,
      (word >>> 8) & 0xff,
      word & 0xff,
    ]);
  }
  final h = <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  final w = List<int>.filled(64, 0);
  for (var block = 0; block < message.length; block += 64) {
    for (var i = 0; i < 16; i++) {
      final j = block + i * 4;
      w[i] =
          (message[j] << 24) |
          (message[j + 1] << 16) |
          (message[j + 2] << 8) |
          message[j + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & _mask;
    }
    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & _mask) & g);
      final t1 = (hh + s1 + ch + _k[i] + w[i]) & _mask;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & _mask;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & _mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & _mask;
    }
    h[0] = (h[0] + a) & _mask;
    h[1] = (h[1] + b) & _mask;
    h[2] = (h[2] + c) & _mask;
    h[3] = (h[3] + d) & _mask;
    h[4] = (h[4] + e) & _mask;
    h[5] = (h[5] + f) & _mask;
    h[6] = (h[6] + g) & _mask;
    h[7] = (h[7] + hh) & _mask;
  }
  return [for (final word in h) word.toRadixString(16).padLeft(8, '0')].join();
}

/// The packs of [tagDir] (a folder under test/fixtures/compat/), keyed by their
/// path under that folder, with the SHA-256 of each file's bytes.
Map<String, String> packHashes(String tagDir) => packRows(tagDir, {
  for (final entity in Directory(tagDir).listSync(recursive: true))
    if (entity is File && packEndings.any(entity.path.endsWith))
      entity.path: entity.readAsBytesSync(),
});

/// The rows of a manifest for [packs], the bytes of each by its path below
/// [tagDir] as the system's listing spells it: the same rows in the same order
/// on every system.
Map<String, String> packRows(String tagDir, Map<String, Uint8List> packs) {
  final hashes = {
    for (final MapEntry(key: path, value: bytes) in packs.entries)
      packPathOf(path, folder: tagDir): sha256Hex(bytes),
  };
  return Map.fromEntries(
    hashes.entries.toList()..sort((x, y) => x.key.compareTo(y.key)),
  );
}

/// The problems of one tag folder: [manifest] is its decoded MANIFEST.json (null
/// when the file is absent) and [hashes] the packs the folder holds, as
/// [packHashes] gives them.
List<String> manifestProblems({
  required String tag,
  required Object? manifest,
  required Map<String, String> hashes,
}) {
  if (manifest == null) {
    return ['$tag has no $manifestName: write one with its packs and hashes'];
  }
  if (manifest is! Map<String, Object?>) {
    return ['$tag/$manifestName is not a JSON object'];
  }
  final problems = <String>[];
  if (manifest['tag'] != tag) {
    problems.add('$tag/$manifestName names tag ${manifest['tag']}');
  }
  for (final field in ['commit', 'dartSdk', 'host']) {
    if (manifest[field] is! String) {
      problems.add('$tag/$manifestName has no string $field');
    }
  }
  final rows = manifest['packs'];
  if (rows is! Map<String, Object?>) {
    return [...problems, '$tag/$manifestName has no packs object'];
  }
  for (final pack in hashes.keys) {
    if (!rows.containsKey(pack)) {
      problems.add('$tag/$pack is a pack with no row in $manifestName');
    }
  }
  for (final entry in rows.entries) {
    final actual = hashes[entry.key];
    if (actual == null) {
      problems.add('$tag/${entry.key} has a row in $manifestName but no file');
    } else if (entry.value != actual) {
      problems.add(
        '$tag/${entry.key} is $actual, the manifest says ${entry.value}: '
        'a pack changed after its row was written',
      );
    }
  }
  return problems;
}

/// The field of a manifest whose stores were written before their tag existed:
/// the git tree of `lib/` whose code wrote them.
const libTreeField = 'libTree';

/// The git tree of `lib/` at [ref], or null when there is no such ref.
String? libTreeAt(String ref) {
  final result = Process.runSync('git', [
    'rev-parse',
    '--verify',
    '--quiet',
    '$ref:lib',
  ]);
  return result.exitCode == 0 ? (result.stdout as String).trim() : null;
}

/// What is wrong with the code that wrote the stores of [tag], or null.
///
/// A release tag's own code writes its folder, and nothing is to be checked. The
/// stores of a new format are written before the tag, so their [manifest] names
/// the git tree of `lib/` that wrote them ([libTreeField]; [mustName] says that
/// the folder holds such stores). It is the tree of the tag, [tagTree], or, while
/// the tag does not exist, the one the tag would be made from, [headTree]. A tree
/// is the same after a merge and after a squash, which a commit is not.
String? libTreeProblem({
  required String tag,
  required Map<String, Object?> manifest,
  required bool mustName,
  required String? tagTree,
  required String headTree,
}) {
  final wrote = manifest[libTreeField];
  if (wrote == null) {
    if (!mustName) return null;
    return '$tag/$manifestName has no $libTreeField: name the git tree of lib/ '
        'whose code wrote its stores of sealed objects';
  }
  if (wrote == (tagTree ?? headTree)) return null;
  if (tagTree != null) {
    return 'the lib/ of $tag is tree $tagTree, and its stores were written by '
        'tree $wrote: they are not the stores of that code';
  }
  return 'lib/ is tree $headTree, and the stores of $tag were written by tree '
      '$wrote: before the tag is made, remove its folder and write them again '
      '(make compat-sealed-fixtures TAG=$tag), or put lib/ back';
}

String _textOf(Map<String, Object?> manifest) =>
    '${const JsonEncoder.withIndent('  ').convert(manifest)}\n';

Map<String, Object?> _rowsOf(Map<String, Object?> manifest) =>
    manifest['packs']! as Map<String, Object?>;

/// The manifest text [before] with a row for each pack of [hashes] that has none,
/// and nothing else changed. The rows stand in order of their paths, as a new
/// manifest has them.
///
/// Throws a [StateError] for a row whose pack is gone or has another hash.
String withNewRows(String before, Map<String, String> hashes) {
  final manifest = jsonDecode(before) as Map<String, Object?>;
  final rows = _rowsOf(manifest);
  for (final MapEntry(key: pack, value: hash) in rows.entries) {
    if (hashes[pack] != hash) {
      throw StateError('$pack is ${hashes[pack]}, its row says $hash');
    }
  }
  final paths = {...rows.keys, ...hashes.keys}.toList()..sort();
  return _textOf({
    ...manifest,
    'packs': {for (final pack in paths) pack: rows[pack] ?? hashes[pack]},
  });
}

/// Why [after] is not the manifest [before] with rows added, or null when it is.
///
/// Every row and every field of [before] stands in [after] byte for byte and in
/// its order: with the new rows taken out, [after] is [before] again. That a new
/// row has its pack, with the hash it names, and a pack its row, is for
/// [manifestProblems].
String? manifestGrowthProblem(String before, String after) {
  final Object? decoded;
  try {
    decoded = jsonDecode(after);
  } on FormatException {
    return 'it is not JSON';
  }
  if (decoded is! Map<String, Object?> ||
      decoded['packs'] is! Map<String, Object?>) {
    return 'it has no packs object';
  }
  // A name written twice, or other spacing, decodes and would be lost here.
  if (_textOf(decoded) != after) return 'it is not written as a manifest is';
  final old = _rowsOf(jsonDecode(before) as Map<String, Object?>);
  final kept = _textOf({
    ...decoded,
    'packs': {
      for (final MapEntry(key: pack, value: hash) in _rowsOf(decoded).entries)
        if (old.containsKey(pack)) pack: hash,
    },
  });
  return kept == before
      ? null
      : 'a row or a field that was there is changed, moved or gone';
}

/// The manifest text of [tag], as written into its folder: the release's
/// commit, the Dart SDK that wrote the packs, the host that wrote them, and
/// one row per pack. [libTree] is for stores that were written before the tag:
/// see [libTreeProblem].
String manifestText({
  required String tag,
  required String commit,
  required String dartSdk,
  required String host,
  required Map<String, String> hashes,
  String? libTree,
}) => _textOf({
  'tag': tag,
  'commit': commit,
  libTreeField: ?libTree,
  'dartSdk': dartSdk,
  'host': host,
  'packs': hashes,
});
