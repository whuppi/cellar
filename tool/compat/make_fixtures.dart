// Generates the committed compat fixtures: the stores each release tag's real code
// writes, kept in the tree for good. Run it by hand with `make compat-fixtures`;
// `make check` never runs it. `CELLAR_COMPAT_SCRATCH` must name a scratch folder.
//
// For each run of `fixturePlan()` (core/fixture_plan.dart): each tag and stack, and
// each seed of that stack in `stackSeeds`, the tag's real code writes ops 0 to 149
// of the seed, drawn by the mix that seed names (`mixNameOfSeed`), into a fresh
// store. That run
// writes two files under `test/fixtures/compat/<tag>/<stack>/`:
// - `seed_<n>.cellarpack.gz`: the store folder packed (tool/compat/core/pack.dart,
//   gzipped), with each entry's modification time as the release left it, since
//   today's code reads those times;
// - `seed_<n>.json`: the release's own answers and its final dump, with keys in
//   sorted order and two-space indentation. Each answer is `{text, defect}`: the
//   text of the answer (a read's text names its size and two hashes, never its
//   bytes), and `defect`, the id of the known defect the release's table marks for
//   that op, or null.
//
// Before a file is written, the release's answers are checked against the model
// that follows the release's known-defect table (api_1/known_defects.dart), and
// its dump against the table's dump. A release that disagrees with its own table
// is a finding: the generator stops and writes nothing for that stack.
//
// A file that already exists is never overwritten. If the generator would write
// the same bytes, the file is skipped; if it would write different bytes, the
// generator fails. So a run against the committed fixtures proves the generator
// still reproduces them, and a missed case adds a seed, never a regenerated file.
//
// A 1.0.0 streamed write that the store refuses leaves a temp entry,
// `<key>.cellar_write.<hex>`, whose hex is the clock: it differs from run to run.
// The temp entries stay exactly as 1.0.0 left them in the committed packs. The
// comparison alone renames each temp entry to its rank among the temps of its key,
// on both sides, and ignores modification times, which differ from run to run, so a
// re-run of the same seed still counts as the same fixture. The committed bytes are
// the first run's.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'api_1/known_defects.dart';
import 'core/dump.dart';
import 'core/fixture_plan.dart';
import 'core/fixture_stacks.dart';
import 'core/model.dart';
import 'core/ops.dart';
import 'core/pack.dart';
import 'core/text.dart';
import 'native/cross_version.dart';
import 'native/pack_io.dart';

/// The JSON of [run], with keys in sorted order and two-space indentation. A read's
/// text names its size and two hashes, so the record keeps no bytes: the pack holds
/// the store, and the in-process battery compares every read byte for byte.
String _fixtureJson(int seed, TagRun run) {
  final answers = [
    for (final answer in run.answers)
      {'text': answer.text, 'defect': answer.defect},
  ];
  final record = _sorted({
    'seed': seed,
    'first': run.first,
    'answers': answers,
    'dump': run.dump,
  });
  return '${const JsonEncoder.withIndent('  ').convert(record)}\n';
}

/// [value] with every map's keys in sorted order, recursively.
Object? _sorted(Object? value) => switch (value) {
  Map<String, Object?>() => {
    for (final key in value.keys.toList()..sort()) key: _sorted(value[key]),
  },
  List<Object?>() => [for (final item in value) _sorted(item)],
  _ => value,
};

/// The problems of [run] against the model the release's table gives: an op
/// whose answer differs, or a final dump that differs. Null when the release
/// agrees with its table throughout.
String? _againstTable(int seed, String stack, OpMix mix, TagRun run) {
  final ops = generateOps(seed, fixtureReleaseOps, mix: mix);
  final model = ModelStore(defects: api1KnownDefectsFor(stack));
  for (var i = 0; i < fixtureReleaseOps; i++) {
    final expected = model.apply(ops[i]);
    final actual = run.answers[i];
    if (!expected.matches(Answer(actual.text, actual.bytes))) {
      return 'seed $seed, stack $stack, op $i (${ops[i].describe()}): '
          'expected ${expected.text}, the release answered ${actual.text}';
    }
  }
  if (run.dump != StoreDump.ofModel(model)) {
    return 'seed $seed, stack $stack: the release dump differs from the table';
  }
  return null;
}

/// Marks the temp entries a 1.0.0 streamed write leaves: `<key>.cellar_write.<hex>`,
/// where the hex is the clock in microseconds and changes from run to run.
const String _tempMarker = '.cellar_write.';

/// [entries] with each temp entry renamed to `<key>.cellar_write.#<rank>`, the rank
/// being its place among the temp entries of its key in sorted order. Only the
/// random part of the name changes; the entries' bytes and times do not.
List<PackEntry> _normalised(List<PackEntry> entries) {
  final temps = [
    for (final entry in entries)
      if (entry.path.contains(_tempMarker)) entry.path,
  ]..sort();
  final rank = <String, int>{};
  final renamed = <String, String>{};
  for (final path in temps) {
    final key = path.substring(0, path.indexOf(_tempMarker));
    final place = (rank[key] ?? 0) + 1;
    rank[key] = place;
    renamed[path] = '$key$_tempMarker#$place';
  }
  return [
    for (final entry in entries)
      if (renamed[entry.path] case final name?)
        entry.isFolder
            ? PackEntry.folder(name, entry.modifiedMicros)
            : PackEntry.file(name, entry.modifiedMicros, entry.bytes!)
      else
        entry,
  ];
}

/// Whether two packs hold the same entries once their temp names are normalised.
bool _samePack(Uint8List held, Uint8List fresh) {
  List<PackEntry> decode(Uint8List gz) =>
      _normalised(decodePack(Uint8List.fromList(gzip.decode(gz))))
        ..sort((a, b) => a.path.compareTo(b.path));
  final left = decode(held);
  final right = decode(fresh);
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    final a = left[i];
    final b = right[i];
    if (a.path != b.path || a.isFolder != b.isFolder) return false;
    if (!a.isFolder && !_sameBytes(a.bytes!, b.bytes!)) return false;
  }
  return true;
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Writes [bytes] to [path] unless the file exists. Returns `written`, `same`
/// (the file exists with these bytes, or, for a pack, with these entries once
/// the random part of its temp names is normalised) or `differs`. The committed
/// bytes are never replaced. On `differs` the new bytes are kept as `candidate`
/// in [scratch], so the two can be compared.
String _writeOnce(String path, Uint8List bytes, String scratch) {
  final file = File(path);
  if (file.existsSync()) {
    final held = file.readAsBytesSync();
    if (_sameBytes(held, bytes)) return 'same';
    if (path.endsWith('.cellarpack.gz') && _samePack(held, bytes)) {
      return 'same';
    }
    File('$scratch/candidate-${path.replaceAll('/', '_')}')
        .writeAsBytesSync(bytes);
    return 'differs';
  }
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes);
  return 'written';
}

/// The runs named by `CELLAR_COMPAT_ONLY` (`<stack>/<seed>`, comma separated), or
/// null for every run. A name that is in no run of the plan stops the generator.
Set<String>? _onlyRuns(String? list) {
  if (list == null || list.isEmpty) return null;
  final named = {for (final name in list.split(',')) name.trim()};
  final planned = {for (final job in fixturePlan()) '${job.stack}/${job.seed}'};
  for (final name in named) {
    if (!planned.contains(name)) {
      stderr.writeln('CELLAR_COMPAT_ONLY names $name, which is in no run');
      exit(2);
    }
  }
  return named;
}

Future<void> main() async {
  final scratch = Platform.environment['CELLAR_COMPAT_SCRATCH'];
  if (scratch == null) {
    stderr.writeln('set CELLAR_COMPAT_SCRATCH to a scratch folder');
    exit(2);
  }
  final started = DateTime.now();
  final problems = <String>[];
  final counts = {'written': 0, 'same': 0, 'differs': 0};
  var packBytes = 0;
  // CELLAR_COMPAT_OUT moves the output (a scratch folder for a regeneration to compare
  // with the committed files); the default is the committed folder.
  final outRoot =
      Platform.environment['CELLAR_COMPAT_OUT'] ?? 'test/fixtures/compat';
  final only = _onlyRuns(Platform.environment['CELLAR_COMPAT_ONLY']);
  for (final job in fixturePlan()) {
    if (only != null && !only.contains('${job.stack}/${job.seed}')) continue;
    final tag = job.tag;
    final stack = job.stack;
    final seed = job.seed;
    final folder = '$tag/$stack';
    final tmp = Directory(scratch).createTempSync('fixture_${stack}_$seed');
    try {
      final run = await runTagStore(
        tag: tag,
        api: 1,
        folder: '${tmp.path}/store',
        seed: seed,
        count: fixtureReleaseOps,
        first: 0,
        stack: stack,
        environment: {'CELLAR_COMPAT_MIX': job.mixName},
      );
      final problem = _againstTable(seed, stack, job.mix, run);
      if (problem != null) {
        problems.add(problem);
        continue;
      }
      final gz = await packFolder('${tmp.path}/store');
      final gzPath = '$outRoot/$folder/seed_$seed.cellarpack.gz';
      final jsonPath = '$outRoot/$folder/seed_$seed.json';
      final gzState = _writeOnce(gzPath, gz, scratch);
      final jsonState = _writeOnce(
        jsonPath,
        Uint8List.fromList(utf8.encode(_fixtureJson(seed, run))),
        scratch,
      );
      for (final state in [gzState, jsonState]) {
        counts[state] = counts[state]! + 1;
      }
      if (gzState == 'differs' || jsonState == 'differs') {
        problems.add('$gzPath or $jsonPath differs from the generator');
      }
      if (gzState != 'differs') packBytes += gz.length;
      stdout.writeln(
        '$folder seed $seed: pack ${gz.length} bytes, '
        '${DateTime.now().difference(started).inSeconds}s so far',
      );
    } finally {
      tmp.deleteSync(recursive: true);
    }
  }
  final wall = DateTime.now().difference(started).inSeconds;
  stdout.writeln(
    'fixtures: ${counts['written']} written, ${counts['same']} already there '
    'and equal, ${counts['differs']} differ; pack bytes written $packBytes; '
    'wall ${wall}s',
  );
  if (problems.isNotEmpty) {
    stderr.writeln(problems.join('\n'));
    exit(1);
  }
}
