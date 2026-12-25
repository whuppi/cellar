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

Future<void> main(List<String> args) async {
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
