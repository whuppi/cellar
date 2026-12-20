// vm-only: reads lib and the fixture folders with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:cellar/src/core/cellar_version.dart' show compareCellarVersions;
import 'package:cellar/src/core/key_validation.dart' show reservedFolderName;
import 'package:cellar/src/core/reserved_metadata.dart';
import 'package:test/test.dart';

import 'formats_table.dart';

/// The format rules F1 to F10, and the wall each one has:
///
/// - F1 every record is a map of named fields: a sidecar and a part-store
///   record and a format mark are JSON maps (`frozen: what lands on disk` in
///   test/platform/native/frozen_strings_battery.dart), and an IndexedDB row
///   is a JS object (`the objects record carries ...` in
///   test/platform/web/indexed_db_storage_battery.dart).
/// - F2 add only, a name is never reused: the frozen strings battery pins
///   every stored name and the fixture lock pins every old byte
///   (`test/fixtures/stores/lock.sha256`), and the F3 laws prove a record
///   with an added field still parses.
/// - F3 code that rewrites a record keeps the fields it does not know, on
///   every record form that holds truth: the file-system sidecar (a marked
///   sidecar, plus the unmarked 1.0.0 shape still recognised;
///   `Sidecar identity and unknown fields (F3)` and
///   `F3: a sidecar field this build does not know`), the IndexedDB objects
///   row and volumes row (`F3: a record field this build does not know`,
///   `F3: a volume record keeps a property ...`), and the part-store record
///   (`F3: rewriting a record keeps fields the engine does not know`). The
///   bucket state record is a hint, not a truth: a record of another version
///   is dropped and the bucket counted again (G8, in
///   test/batteries/state_record_battery.dart), never rewritten, so F3 does
///   not apply to it. A format mark is never rewritten over a newer version:
///   the newer store is refused (see below).
/// - F4 everything needed to read a record is in the record: the part-store
///   record names its own part size (`F4: a record carries the part size it
///   was written with` in test/batteries/part_store_battery.dart), the
///   sidecar names the body's size, time and checksum, the encryption header
///   carries its sizes and chunk size.
/// - F5 a new layout gets a new space and an old space is never written
///   again: after a fixture's drain, new writes leave the old layout's names
///   empty (the fixture batteries' `F5:` laws).
/// - F6 cellar's own names live in a reserved space: this file checks the
///   `cellar.` metadata prefix and the `.cellar` folder, and that no reserved
///   metadata name is written as a string outside reserved_metadata.dart
///   (outside the frozen old layouts under a `from_N/` folder).
/// - F7 a store carries a version number, one number in a map: the format
///   mark tests (`{'v': 2, 'writer': ...}` on the file system and the encryption state key,
///   `{'v': 1}` in the part store); a newer version is refused with
///   `IncompatibleStoreError` and changes nothing, and `clearBucket` still
///   works (the `a mark of a newer version` and `a store newer than this
///   build` tests).
/// - F8 derived data is dropped, never migrated: the G8 state-record law.
/// - F9 a new layout needs a written reason why F1 to F4 cannot carry the
///   change, in the same change as its reader and fixture: `tool/formats.yaml`
///   names every format row with its reason, and every from_N folder under
///   lib/ is a row's reader folder; a new one fails until it is added with
///   its reason (and the list of truths is four: the body, the record, the
///   encryption framing, the volume's place; a fifth is the user's
///   decision).
/// - F10 a fixture is taken at every stable major release for every owner
///   that writes a current format, with its `birth.dart` builder, and at
///   every change of a format version: the fixture folders in
///   `tool/formats.yaml`, wall 8 (`make verify-fixture-birth`) and the
///   fixture lock (`test/fixtures/stores/lock.sha256`). A stable major
///   package version without its fixture born at that version fails.
///
/// Wall 1: the format table is whole: every from_N folder and fixture folder
/// is a row, every row exists, and each owner's constant equals its newest
/// row the package version writes.
///
/// Wall 17: one refusal site per owner, read from the format table.
///
/// Read before write (F11): a new layout ships in two steps, the release that
/// first understands it still writes the old one. Wall 16 in
/// test/guards/format_walls_guard_test.dart checks it from the table, with
/// the 2.0.0 cutoff for baseline rows, and the downgrade law runs against
/// the previous release in `make test-downgrade` (tool/downgrade_law.sh).

/// Reserved metadata names that 1.0.0 wrote and that stay frozen.
const _legacyReservedNames = {'encrypted', 'originalSize'};

final _fromLayoutFolder = RegExp(r'/from_\d+/');

bool _isOldLayout(String path) => _fromLayoutFolder.hasMatch(path);

List<String> _dartFilesUnder(String folder) => [
  for (final entity in Directory(folder).listSync(recursive: true))
    if (entity is File && entity.path.endsWith('.dart'))
      entity.path.replaceAll(r'\', '/'),
];

final _fromFolderPattern = RegExp(r'^(.*/from_\d+)/');

/// The reader folder a file under lib/ belongs to, or null.
String? _rungFolderOf(String path) {
  final from = _fromFolderPattern.firstMatch(path);
  return from?.group(1);
}

/// The package's version: the pubspec's when stamped, otherwise the newest
/// top heading of the two changelog lanes (a stable heading on prod outranks
/// the prerelease heading it ships over on dev).
String _packageVersion() {
  final candidates = <String>[];
  final pubspec = File('pubspec.yaml').readAsLinesSync();
  final line = pubspec.firstWhere((l) => l.startsWith('version:'));
  final version = line.substring('version:'.length).trim();
  if (version != '0.0.0') candidates.add(version);
  for (final name in ['CHANGELOG.pre.md', 'CHANGELOG.md']) {
    final file = File(name);
    if (!file.existsSync()) continue;
    final heading = file.readAsLinesSync().firstWhere(
      (l) => l.startsWith('## '),
      orElse: () => '',
    );
    if (heading.isNotEmpty) candidates.add(heading.substring(3).trim());
  }
  if (candidates.isEmpty) fail('no package version in pubspec or changelog');
  String best = candidates.first;
  for (final candidate in candidates.skip(1)) {
    final order = compareCellarVersions(candidate, best);
    if (order == null) fail('unreadable package version "$candidate"');
    if (order > 0) best = candidate;
  }
  return best;
}

/// Whether [version] is a stable major release: X.0.0 with no prerelease.
bool _isStableMajor(String version) =>
    RegExp(r'^\d+\.0\.0(?:\+[0-9A-Za-z.-]+)?$').hasMatch(version);

/// F10 at a stable major: every owner that writes a current format has a
/// fixture family for that format born at [packageVersion], with its
/// `birth.dart` builder so wall 8 can rebuild it from the published package.
List<String> _f10StableMajorProblems({
  required String packageVersion,
  required FormatsTable table,
  required bool Function(String path) folderExists,
  required bool Function(String path) fileExists,
}) {
  if (!_isStableMajor(packageVersion)) return const [];
  final problems = <String>[];
  for (final owner in table.owners) {
    if (owner.constant == null) continue;
    final written = <FormatRow>[];
    for (final row in table.rowsOf(owner.name)) {
      final order = compareCellarVersions(row.writesSince, packageVersion);
      if (order == null) {
        problems.add(
          '${row.owner}/${row.number}: unreadable writes_since '
          '"${row.writesSince}"',
        );
      } else if (order <= 0) {
        written.add(row);
      }
    }
    if (written.isEmpty) continue;
    final newest = written.reduce((a, b) => a.number >= b.number ? a : b);
    final expected =
        'test/fixtures/stores/${owner.name}/format_${newest.number}/'
        'at_$packageVersion';
    if (!newest.fixtures.contains(expected)) {
      problems.add(
        '${owner.name}: tool/formats.yaml lacks the fixture $expected born at '
        '$packageVersion',
      );
    }
    if (!folderExists(expected)) {
      problems.add('${owner.name}: $expected is missing');
    } else if (!fileExists('$expected/birth.dart')) {
      problems.add('${owner.name}: $expected has no birth.dart');
    }
  }
  return problems;
}

/// The value of a `const int` in the file that holds an owner's constant.
int _constantValue(FormatConstant constant) {
  final source = File(constant.file).readAsStringSync();
  final pattern = RegExp(
    'const\\s+int\\s+${RegExp.escape(constant.name)}\\s*=\\s*(\\d+)\\s*;',
  );
  final match = pattern.firstMatch(source);
  if (match == null) {
    fail('${constant.file} has no const int ${constant.name}');
  }
  return int.parse(match.group(1)!);
}

/// Every fixture folder under test/fixtures/stores/: a folder holding a
/// fixture.dart at its root.
Set<String> _fixtureFolders() => {
  for (final entity in Directory(
    'test/fixtures/stores',
  ).listSync(recursive: true))
    if (entity is File && entity.path.endsWith('/fixture.dart'))
      entity.parent.path.replaceAll(r'\', '/'),
};

String _fixtureFamilyOf(String fixtureFolder) {
  const root = 'test/fixtures/stores/';
  if (!fixtureFolder.startsWith(root)) {
    fail('$fixtureFolder is not under $root');
  }
  return fixtureFolder.substring(root.length).split('/').first;
}

/// Every single- or double-quoted string literal on [line] (the line's
/// contents, not its comments), with escapes kept as written.
Iterable<String> _stringLiterals(String line) sync* {
  var i = 0;
  while (i < line.length) {
    final ch = line[i];
    if (ch != "'" && ch != '"') {
      i++;
      continue;
    }
    final start = i + 1;
    i++;
    while (i < line.length && line[i] != ch) {
      if (line[i] == r'\' && i + 1 < line.length) i++;
      i++;
    }
    if (i < line.length) {
      yield line.substring(start, i);
      i++;
    } else {
      // An apostrophe in a comment: not a literal.
      yield* <String>[];
    }
    // A comment after a closed literal is still scanned as code; an
    // apostrophe inside one ends here as an unterminated literal and is
    // dropped, so a prose comment never names a stored string.
  }
}

void main() {
  test('F6: cellar\'s own metadata names begin with "cellar." (or are the '
      'frozen 1.0.0 pair) and live in reserved_metadata.dart', () {
    expect(reservedMetadataPrefix, 'cellar.');
    expect(reservedFolderName, '.cellar');
    for (final name in reservedMetadataNames) {
      expect(
        name.startsWith(reservedMetadataPrefix) ||
            _legacyReservedNames.contains(name),
        isTrue,
        reason:
            'reserved metadata name "$name" is neither cellar.-prefixed '
            'nor a frozen 1.0.0 name',
      );
    }
    expect(metaCrc32.startsWith(reservedMetadataPrefix), isTrue);
    expect(metaEncryptionChunkSize.startsWith(reservedMetadataPrefix), isTrue);

    // A reserved name written as a string outside reserved_metadata.dart
    // would be a second spelling of a stored name; a frozen old layout under
    // a from_N/ folder keeps its own copy.
    final spellings = <String>[];
    for (final path in _dartFilesUnder('lib')) {
      if (path == 'lib/src/core/reserved_metadata.dart') continue;
      if (_isOldLayout(path)) continue;
      final lines = File(path).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        for (final name in reservedMetadataNames) {
          if (lines[i].contains("'$name'") || lines[i].contains('"$name"')) {
            spellings.add('$path:${i + 1}: $name');
          }
        }
      }
    }
    expect(
      spellings,
      isEmpty,
      reason:
          'import the constant from reserved_metadata.dart:\n'
          '${spellings.join('\n')}',
    );
  });

  test('F9: every rung folder under lib/ is in the table with its written '
      'reason, every row states a reason, and every listed reader folder '
      'exists', () {
    final table = loadFormatsTable();
    final found = <String>{};
    for (final path in _dartFilesUnder('lib')) {
      final rung = _rungFolderOf(path);
      if (rung != null) found.add(rung);
    }
    final listed = <String>{
      for (final row in table.formats)
        if (row.reader != null) row.reader!,
    };
    expect(
      found.difference(listed),
      isEmpty,
      reason:
          'a rung folder under lib/ needs its row in tool/formats.yaml with '
          'the reason F1 to F4 cannot carry the change; the truths are four',
    );
    for (final row in table.formats) {
      expect(
        row.reason.trim(),
        isNotEmpty,
        reason: '${row.owner} format ${row.number} needs its written reason',
      );
    }
    for (final folder in listed) {
      expect(
        Directory(folder).existsSync(),
        isTrue,
        reason: '$folder is listed as a reader folder in the table',
      );
    }
  });

  test('wall 1: the format table is whole: every from_N folder and fixture '
      'folder is a row, every row exists, and each owner\'s constant is its '
      'newest format written by this package', () {
    final table = loadFormatsTable();
    final seen = <String>{};
    for (final row in table.formats) {
      expect(
        seen.add('${row.owner}/${row.number}'),
        isTrue,
        reason: 'duplicate format row ${row.owner}/${row.number}',
      );
    }
    final fromFolders = <String>{};
    for (final path in _dartFilesUnder('lib')) {
      final folder = _rungFolderOf(path);
      if (folder != null && folder.contains('/from_')) fromFolders.add(folder);
    }
    final readers = <String>{
      for (final row in table.formats)
        if (row.reader != null) row.reader!,
    };
    expect(
      fromFolders.difference(readers),
      isEmpty,
      reason: 'every from_N folder under lib/ is a row\'s reader folder',
    );
    final fixtureFolders = _fixtureFolders();
    final listedFixtures = <String>{
      for (final row in table.formats) ...row.fixtures,
    };
    expect(
      fixtureFolders,
      listedFixtures,
      reason:
          'every fixture folder under test/fixtures/stores/ is a row\'s '
          'fixture, and every listed fixture exists',
    );
    for (final folder in listedFixtures) {
      expect(
        Directory(folder).existsSync(),
        isTrue,
        reason: '$folder is listed as a fixture folder in the table',
      );
    }
    for (final row in table.formats) {
      if (row.reader == null) continue;
      expect(
        Directory(row.reader!).existsSync(),
        isTrue,
        reason:
            '${row.owner} format ${row.number} lists reader '
            '${row.reader}, which does not exist',
      );
    }
    final package = _packageVersion();
    for (final owner in table.owners) {
      final rows = table.rowsOf(owner.name);
      expect(
        rows,
        isNotEmpty,
        reason: 'owner ${owner.name} has no format row in the table',
      );
      final written = <FormatRow>[];
      for (final row in rows) {
        final order = compareCellarVersions(row.writesSince, package);
        if (order == null) {
          fail(
            '${row.owner} format ${row.number} has an unreadable '
            'writes_since "${row.writesSince}"',
          );
        }
        if (order <= 0) written.add(row);
      }
      expect(
        written,
        isNotEmpty,
        reason: '${owner.name} has no format written by $package',
      );
      final newest = written.reduce((a, b) => a.number >= b.number ? a : b);
      final constant = owner.constant;
      if (constant == null) {
        expect(
          written.where((row) => row.writesSince == package),
          isEmpty,
          reason:
              '${owner.name} has no current format constant, so no row '
              'of it may be written by $package',
        );
        continue;
      }
      expect(
        _constantValue(constant),
        newest.number,
        reason:
            '${owner.name} constant ${constant.name} must equal its '
            'newest format written by $package (${newest.number})',
      );
    }
  });

  test('F10: every fixture family under test/fixtures/stores/ is in the '
      'format table and locked, and a stable major has a fixture born at it '
      'for every owner', () {
    final root = Directory('test/fixtures/stores');
    final families = {
      for (final entity in root.listSync())
        if (entity is Directory) entity.path.split('/').last,
    };
    final table = loadFormatsTable();
    final listedFamilies = {
      for (final row in table.formats)
        for (final fixture in row.fixtures) _fixtureFamilyOf(fixture),
    };
    expect(
      listedFamilies,
      families,
      reason: 'a new fixture family is a new format to own for ever',
    );
    final lock = File('test/fixtures/stores/lock.sha256').readAsLinesSync();
    final locked = <String>{
      for (final line in lock)
        if (line.trim().isNotEmpty && !line.trim().startsWith('#'))
          line.trim().split(RegExp(r'\s+')).last,
    };
    for (final family in families) {
      expect(
        locked.any((path) => path.startsWith('$family/')),
        isTrue,
        reason: '$family has a locked fixture',
      );
    }
    final problems = _f10StableMajorProblems(
      packageVersion: _packageVersion(),
      table: table,
      folderExists: (path) => Directory(path).existsSync(),
      fileExists: (path) => File(path).existsSync(),
    );
    expect(
      problems,
      isEmpty,
      reason:
          'a stable major needs a fixture born at it for every owner, with '
          'its birth.dart builder:\n${problems.join('\n')}',
    );

    // Red sample: a 2.0.0 release whose table has no fixture born at 2.0.0
    // fails, while a prerelease before it passes.
    const sampleOwner = FormatOwner(
      name: 'sample',
      born: 'born',
      constant: FormatConstant(file: 'lib/sample.dart', name: 'sampleVersion'),
      refusal: null,
      ladder: null,
    );
    const sampleRow = FormatRow(
      owner: 'sample',
      number: 2,
      mark: 'none',
      reason: 'sample',
      readsSince: '2.0.0',
      writesSince: '2.0.0',
      reader: null,
      fixtures: [],
      allowedImports: [],
      stillCurrent: [],
    );
    const sampleTable = FormatsTable(
      owners: [sampleOwner],
      formats: [sampleRow],
      refusals: [],
    );
    expect(
      _f10StableMajorProblems(
        packageVersion: '2.0.0',
        table: sampleTable,
        folderExists: (_) => false,
        fileExists: (_) => false,
      ),
      isNotEmpty,
      reason: 'sample: a stable major without its fixture is refused',
    );
    expect(
      _f10StableMajorProblems(
        packageVersion: '2.0.0-dev.0',
        table: sampleTable,
        folderExists: (_) => false,
        fileExists: (_) => false,
      ),
      isEmpty,
      reason: 'sample: a prerelease before the stable major does not ask',
    );
    expect(
      _f10StableMajorProblems(
        packageVersion: '2.0.1',
        table: sampleTable,
        folderExists: (_) => false,
        fileExists: (_) => false,
      ),
      isEmpty,
      reason: 'sample: a stable patch is not a new major',
    );
  });

  test('F1/F7: every record writer builds a JSON map and every format mark '
      'is a map with the field v, its born and its writer', () {
    // The format marks of the owners: one map with v, born and writer.
    final fileSystem = File(
      'lib/src/backends/file_system/format/file_system_format.dart',
    ).readAsStringSync();
    expect(fileSystem, contains("const String _versionField = 'v';"));
    expect(fileSystem, contains("const String _bornField = 'born';"));
    expect(fileSystem, contains('_versionField: version'));
    expect(fileSystem, contains('_bornField: born'));
    final indexedDb = File(
      'lib/src/backends/indexed_db/format/indexed_db_format.dart',
    ).readAsStringSync();
    expect(indexedDb, contains("const String _versionField = 'v';"));
    expect(indexedDb, contains("const String _bornField = 'born';"));
    expect(indexedDb, contains('_versionField: indexedDbFormatVersion'));
    final encrypted = File(
      'lib/src/decorators/encrypted/format/encrypted_format.dart',
    ).readAsStringSync();
    expect(encrypted, contains("const String _versionField = 'v';"));
    expect(encrypted, contains("const String _bornField = 'born';"));
    expect(encrypted, contains('_versionField: encryptedStoreVersion'));
    final partStoreFormat = File(
      'lib/src/backends/part_store/format/part_store_format.dart',
    ).readAsStringSync();
    expect(partStoreFormat, contains("const String _versionField = 'v';"));
    expect(partStoreFormat, contains('_versionField: partStoreFormatVersion'));
    final partStore = File(
      'lib/src/backends/part_store/part_store_backend.dart',
    ).readAsStringSync();
    expect(partStore, contains("const String _fVersion = 'v';"));
    expect(partStore, contains('_fVersion: partStoreFormatVersion'));

    // The sidecar starts with its mark, and its body identity is a map.
    final sidecar = File('lib/src/backends/file_system/sidecar.dart')
        .readAsStringSync();
    expect(sidecar, contains("const String sidecarMarkField = 'v';"));
    expect(sidecar, contains('sidecarMarkField: sidecarMarkVersion'));
    expect(sidecar, contains("'size': size"));
    expect(sidecar, contains("'modified': modified"));

    // A stored JSON record decodes to a map of named fields.
    final decoded = jsonDecode('{"v":2}');
    expect(decoded, isA<Map<String, Object?>>());
    expect((decoded! as Map).keys.toSet(), {'v'});
  });

  test('S3: the cellar-owned names outside a reserved space are a closed '
      'set', () {
    // S3 of the reserved-space standard: outside the reserved space the only
    // cellar-owned names
    // are the three 1.0.0 already skipped (the sidecar suffix and the two
    // markers), and that set is closed for ever. The hidden state records
    // and the two names of a store's own space are the 2.0.0 names the
    // branch already has; a new one fails here until this table says why.
    const allowed = <String, String>{
      '.cellar_write.':
          'frozen 1.0.0 marker a write temp carries inside the objects space',
      '.cellar_tombstone.':
          'frozen 1.0.0 marker a Windows delete tombstone carries',
      '.cellar': 'the reserved folder name (reservedFolderName)',
      '.cellar-state':
          'the bucket state record, a hidden object of the objects space '
          '(a hint, dropped on mismatch)',
      '.cellar-state-encrypted':
          'the encryption layer state mark, a hidden object of the objects '
          'space',
      '.cellar/format':
          'the part-store format mark key inside the PartStore record space '
          'it owns',
      '.cellar-plaintext/':
          'the decrypted handles folder under the cache root, outside any '
          'bucket store',
    };
    final namePattern = RegExp(r'\.cellar[A-Za-z0-9_./-]*');
    final found = <String, List<String>>{};
    for (final path in _dartFilesUnder('lib')) {
      if (_isOldLayout(path)) continue;
      final lines = File(path).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        for (final text in _stringLiterals(lines[i])) {
          for (final name in namePattern.allMatches(text)) {
            final word = name.group(0)!;
            if (!allowed.containsKey(word)) {
              found.putIfAbsent(word, () => []).add('$path:${i + 1}');
            }
          }
        }
      }
    }
    expect(
      found,
      isEmpty,
      reason:
          'a cellar-owned name outside the reserved space needs its place '
          'in the reserved space, or its reason in this table:\n'
          '${found.entries.map((e) => '${e.key}: ${e.value.join(', ')}').join('\n')}',
    );
  });

  test('S6 (wall 17): one refusal site per owner: IncompatibleStoreError is '
      'raised only for a format number, read from the table', () {
    // S6 of the reserved-space standard: refusal has one trigger, the format
    // number. Every place
    // that builds the error checks a format mark, a database version or a
    // record version against the one this build knows; the format table
    // names each owner's one refusal site; a new place fails here until it
    // is listed with the number it reads.
    final table = loadFormatsTable();
    final entries = <RefusalSite>[
      for (final owner in table.owners)
        if (owner.refusal != null) owner.refusal!,
      ...table.refusals,
    ];
    final files = [for (final entry in entries) entry.file];
    expect(
      files.toSet().length,
      files.length,
      reason: 'a refusal file is listed twice in tool/formats.yaml',
    );
    final sites = <String, String>{
      for (final entry in entries) entry.file: entry.reads,
    };
    final found = <String, int>{};
    for (final path in _dartFilesUnder('lib')) {
      final lines = File(path).readAsLinesSync();
      var count = 0;
      for (final line in lines) {
        if (line.contains('IncompatibleStoreError(')) count++;
      }
      if (count > 0) found[path] = count;
    }
    expect(
      found.keys.toSet().difference(sites.keys.toSet()),
      isEmpty,
      reason: 'a refusal outside a format number is a second trigger',
    );
    expect(
      sites.keys.toSet().difference(found.keys.toSet()),
      isEmpty,
      reason: 'a listed refusal site that no longer builds the error',
    );
  });
}
