/// The code of docs/MIGRATION.md that a user pastes, cut out of the guide so
/// that it can be compiled. A sample is a dart fence that the non-blank line
/// above it opens with `Before` or `After`. The fence carries its pair's id:
/// ` ```dart before:<id> ` and ` ```dart after:<id> `.
///
/// Two commands, used by `make migration-before` and `make migration-after`:
/// `dart run tool/compat/migration_samples.dart before DIR` and the same with
/// `after`. Each writes one file per sample of that side into DIR, with the
/// 1.0.0 prelude for a Before and the 2.0.0 prelude for an After.
library;

import 'dart:io';

import 'package:yaml/yaml.dart';

/// The guide, relative to the repository root.
const migrationGuide = 'docs/MIGRATION.md';

/// The 1.0.0 package's root in the pub cache: the release the Before samples
/// and the changelog guard read its names from. `test/downgrade_100` fetches it.
String releaseRoot() {
  final cache =
      Platform.environment['PUB_CACHE'] ??
      '${Platform.environment['HOME']}/.pub-cache';
  final root = '$cache/hosted/pub.dev/cellar-1.0.0';
  if (!Directory(root).existsSync()) {
    throw StateError(
      '$root is missing: run `dart pub get` in test/downgrade_100',
    );
  }
  return root;
}

/// One sample: a dart fence the guide labels Before or After.
class MigrationSample {
  MigrationSample({
    required this.side,
    required this.fenceSide,
    required this.id,
    required this.line,
    required this.body,
  });

  /// `before` or `after`, from the label above the fence.
  final String side;

  /// `before` or `after` from the fence's own id, or null for a fence with none.
  final String? fenceSide;

  /// The id the fence names after its side, or empty when it names none.
  final String id;

  /// The 1-based line of the opening fence.
  final int line;

  /// The lines between the two fences.
  final List<String> body;

  /// `before:<id>` or `after:<id>`, as the fence names it.
  String get key => '$side:$id';
}

final _label = RegExp(r'^(Before|After)\b');
final _fenceInfo = RegExp(r'^```dart(?:\s+(before|after):(\S+))?\s*$');
final _classStart = RegExp(
  r'^(?:abstract |final |sealed |base |interface )?class\s',
);

/// The samples of the guide's lines, in order.
List<MigrationSample> migrationSamples(List<String> lines) {
  final samples = <MigrationSample>[];
  var i = 0;
  while (i < lines.length) {
    if (!lines[i].startsWith('```')) {
      i++;
      continue;
    }
    final open = i;
    var j = open + 1;
    while (j < lines.length && lines[j] != '```') {
      j++;
    }
    var label = '';
    for (var k = open - 1; k >= 0; k--) {
      if (lines[k].trim().isEmpty) continue;
      label = lines[k];
      break;
    }
    final side = _label.firstMatch(label);
    final info = _fenceInfo.firstMatch(lines[open]);
    if (side != null && info != null) {
      samples.add(
        MigrationSample(
          side: side.group(1)!.toLowerCase(),
          fenceSide: info.group(1),
          id: info.group(2) ?? '',
          line: open + 1,
          body: lines.sublist(open + 1, j),
        ),
      );
    }
    i = j + 1;
  }
  return samples;
}

/// The samples of the guide file under [root], read from its text.
List<MigrationSample> guideSamples(String root) =>
    migrationSamples(File('$root/$migrationGuide').readAsLinesSync());

/// The source of one sample, ready to analyse: the prelude, then the top-level
/// declarations the sample holds, then its statements inside `sample()`.
String sampleSource(String prelude, MigrationSample sample) {
  final declarations = <String>[];
  final statements = <String>[];
  final body = sample.body;
  var i = 0;
  while (i < body.length) {
    if (_classStart.hasMatch(body[i])) {
      var depth = 0;
      var j = i;
      do {
        depth += _braces(body[j]);
        j++;
      } while (depth > 0 && j < body.length);
      declarations.addAll(body.sublist(i, j));
      i = j;
    } else {
      statements.add(body[i]);
      i++;
    }
  }
  return [
    '// From docs/MIGRATION.md line ${sample.line}: ${sample.key}.',
    prelude,
    ...declarations,
    '',
    'Future<void> sample() async {',
    ...statements,
    '}',
    '',
  ].join('\n');
}

int _braces(String line) {
  var n = 0;
  for (final ch in line.split('')) {
    if (ch == '{') n++;
    if (ch == '}') n--;
  }
  return n;
}

/// The file name of a sample's source: its side, its id and its line.
String sampleFileName(MigrationSample sample) =>
    '${sample.side}_${sample.id.isEmpty ? 'no_id' : sample.id}_${sample.line}.dart';

/// Writes one file per sample of [side] into [dir], each with [prelude].
/// Returns the paths written, in guide order.
List<String> writeSamples({
  required List<MigrationSample> samples,
  required String side,
  required String prelude,
  required String dir,
}) {
  Directory(dir).createSync(recursive: true);
  final paths = <String>[];
  for (final sample in samples.where((s) => s.side == side)) {
    final path = '$dir/${sampleFileName(sample)}';
    File(path).writeAsStringSync(sampleSource(prelude, sample));
    paths.add(path);
  }
  return paths;
}

/// The store cases of tool/compat/migration_cases.yaml.
const casesFile = 'tool/compat/migration_cases.yaml';

/// The case programs of [side] written into [dir]: `<id>.dart` for a Before,
/// `<id>_after.dart` for an After. Returns the ids written, then one
/// `skip <id>: <reason>` line for each case that the spec does not run.
List<String> writeCases({
  required List<MigrationSample> samples,
  required String side,
  required String prelude,
  required String dir,
}) {
  final cases =
      (loadYaml(File(casesFile).readAsStringSync()) as YamlMap)['cases']
          as YamlMap;
  Directory(dir).createSync(recursive: true);
  final ran = <String>[];
  final skipped = <String>[];
  for (final entry in cases.entries) {
    final id = entry.key as String;
    final spec = entry.value as YamlMap;
    if (spec['status'] == 'not-run') {
      skipped.add('skip $id: ${spec['reason']}');
      continue;
    }
    final sample = samples.firstWhere(
      (s) => s.side == side && s.id == id,
      orElse: () => throw StateError('the guide has no $side sample $id'),
    );
    final name = side == 'before' ? '$id.dart' : '${id}_after.dart';
    File('$dir/$name').writeAsStringSync(
      caseProgram(
        side: side,
        id: id,
        spec: spec,
        sample: sample,
        prelude: prelude,
      ),
    );
    ran.add(id);
  }
  return [...ran, ...skipped];
}

/// The program of one case on one side: the sample's statements, rewritten to
/// the case folder, then the seed (a Before) and the dump of every key.
String caseProgram({
  required String side,
  required String id,
  required YamlMap spec,
  required MigrationSample sample,
  required String prelude,
}) {
  final mode = spec['mode'] as String;
  final sideSpec = spec[side] as YamlMap;
  final pairs = [
    for (final p in (sideSpec['replace'] as YamlList? ?? const []))
      (from: (p as YamlList)[0] as String, to: p[1] as String),
  ];
  final hits = {for (final p in pairs) p.from: 0};
  final lines = <String>[];
  for (final line in sample.body) {
    if (_classStart.hasMatch(line)) {
      throw StateError('case $id: its $side sample declares a class');
    }
    var text = line;
    for (final p in pairs) {
      if (text.contains(p.from)) hits[p.from] = hits[p.from]! + 1;
      text = text.replaceAll(p.from, p.to);
    }
    if (sideSpec['roots_from_statement'] == true &&
        text.trimLeft().startsWith('StorageRoots(')) {
      text =
          'final roots = ${text.trimRight().replaceFirst(RegExp(r';$'), '')};';
    }
    lines.add(text);
  }
  // A sample that builds a cellar and never opens it is opened right after the
  // construction, before the sample's first call on it.
  final opensInSample = lines.any((l) => l.contains('.open()'));
  if (spec['mode'] == 'cellar' && !opensInSample) {
    final built = lines.indexWhere((l) => l.startsWith('final cellar = '));
    if (built >= 0) {
      var end = built;
      while (end < lines.length && !lines[end].trimRight().endsWith(';')) {
        end++;
      }
      lines.insert(end + 1, 'await cellar.open();');
    }
  }
  for (final p in pairs) {
    if (hits[p.from] == 0) {
      throw StateError('case $id: $side has no ${p.from} to replace');
    }
  }
  final statements = [
    if (sideSpec['bind'] != null) sideSpec['bind'] as String,
    ...lines,
    if (spec['open_as'] != null) 'final cellar = ${spec['open_as']};',
  ];
  final opens = statements.any((l) => l.contains('.open()'));
  final tail = [
    if (mode == 'cellar' && !opens) 'await cellar.open();',
    if (side == 'before')
      if (mode == 'cellar') ...[
        "await cellar.write('photos/a', Uint8List.fromList('photos/a'.codeUnits));",
        "await cellar.write('docs/report', Uint8List.fromList('docs/report'.codeUnits), metadata: {'owner': 'seed'});",
        "await cellar.write('thumb/abc', Uint8List.fromList('thumb/abc'.codeUnits));",
      ] else ...[
        "await backend.write('photos/a', Uint8List.fromList('photos/a'.codeUnits));",
        "await backend.write('docs/report', Uint8List.fromList('docs/report'.codeUnits), const WriteOptions(metadata: {'owner': 'seed'}));",
        "await backend.write('thumb/abc', Uint8List.fromList('thumb/abc'.codeUnits));",
      ],
    ..._dump(mode, side),
    'printRows();',
  ];
  final header = [
    "// Generated by tool/compat/migration_samples.dart from docs/MIGRATION.md ($side:$id). Not for editing.",
    "import 'dart:convert';",
    if (!prelude.contains("import 'dart:io';")) "import 'dart:io';",
    prelude,
    _caseHelpers,
  ];
  return [
    ...header,
    'Future<void> main() async {',
    "  final folder = Platform.environment['CASE_FOLDER']!;",
    ...statements,
    ...tail,
    '}',
    '',
  ].join('\n');
}

/// The dump of every bucket (or partition) on one side, as `row` calls.
List<String> _dump(String mode, String side) => switch ((mode, side)) {
  ('cellar', 'before') => [
    'for (final bucket in cellar.partitionNames) {',
    "  for (final key in await cellar.listKeys('', partition: bucket)) {",
    '    final bytes = await cellar.read(key, partition: bucket);',
    '    final info = await cellar.head(key, partition: bucket);',
    '    row(key, bytes, info?.metadata ?? const {});',
    '  }',
    '}',
    'await cellar.close();',
  ],
  ('cellar', _) => [
    'for (final bucket in cellar.bucketNames) {',
    "  for (final key in await cellar.listKeys('', bucket: bucket)) {",
    '    final bytes = await cellar.read(key, bucket: bucket);',
    '    final info = await cellar.head(key, bucket: bucket);',
    '    row(key, bytes, info?.metadata ?? const {});',
    '  }',
    '}',
    'await cellar.dispose();',
  ],
  ('backend', 'before') => [
    'for (final entry in await backend.list(\'\')) {',
    '  final info = await backend.head(entry.key);',
    '  row(entry.key, await backend.read(entry.key), info?.metadata ?? const {});',
    '}',
  ],
  _ => [
    'for (final entry in await backend.walk(\'\').toList()) {',
    '  final info = await backend.head(entry.key);',
    '  row(entry.key, await backend.read(entry.key), info?.metadata ?? const {});',
    '}',
  ],
};

/// The helpers every case program ends with: one row per key, printed sorted.
const _caseHelpers = r'''
final _rows = <String>[];

void row(String key, Uint8List bytes, Map<String, String> metadata) {
  var h1 = 0x811c9dc5;
  var h2 = 0x01234567;
  for (final x in bytes) {
    h1 = ((h1 ^ x) * 0x01000193) & 0xffffffff;
    h2 = ((h2 ^ x) * 0x01000193) & 0xffffffff;
  }
  final sorted = Map.fromEntries(
    metadata.entries.toList()..sort((x, y) => x.key.compareTo(y.key)),
  );
  _rows.add(
    jsonEncode({
      'key': key,
      'length': bytes.length,
      'hash': '${h1.toRadixString(16)}-${h2.toRadixString(16)}',
      'metadata': sorted,
    }),
  );
}

void printRows() {
  for (final r in _rows..sort()) {
    print(r);
  }
}
''';

Future<void> main(List<String> args) async {
  if (args.isNotEmpty && args.first == 'cases') {
    if (args.length != 3 || !const {'before', 'after'}.contains(args[1])) {
      stderr.writeln(
        'usage: dart run tool/compat/migration_samples.dart cases <before|after> <dir>',
      );
      exitCode = 2;
      return;
    }
    final side = args[1];
    final prelude = File(
      'tool/compat/migration_prelude_api_${side == 'before' ? 1 : 2}.dart.in',
    ).readAsStringSync();
    for (final line in writeCases(
      samples: guideSamples('.'),
      side: side,
      prelude: prelude,
      dir: args[2],
    )) {
      stdout.writeln(line);
    }
    return;
  }
  await _sampleMain(args);
}

Future<void> _sampleMain(List<String> args) async {
  if (args.length != 2 || !const {'before', 'after'}.contains(args[0])) {
    stderr.writeln(
      'usage: dart run tool/compat/migration_samples.dart <before|after> <dir>',
    );
    exitCode = 2;
    return;
  }
  final side = args[0];
  final prelude = File(
    'tool/compat/migration_prelude_api_${side == 'before' ? 1 : 2}.dart.in',
  ).readAsStringSync();
  final paths = writeSamples(
    samples: guideSamples('.'),
    side: side,
    prelude: prelude,
    dir: args[1],
  );
  stdout.writeln('${paths.length} $side samples written to ${args[1]}');
}
