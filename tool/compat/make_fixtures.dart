// Generates the committed compat fixtures: the stores each release tag's real code
// writes, kept in the tree for good. Run it by hand with `make compat-fixtures`
// (`TAG=<tag>` names one tag of the table); `make check` never runs it.
// `CELLAR_COMPAT_SCRATCH` must name a scratch folder.
//
// For each run of `fixturePlan()` (core/fixture_plan.dart): each tag and stack, and
// each seed of that stack under that tag (`seedsOf`), the tag's real code writes ops
// 0 to 149 of the seed, drawn by the mix that seed names (`mixNameOfSeed`), into a
// fresh store. That run writes two files under `test/fixtures/compat/<tag>/<stack>/`:
// - `seed_<n>.cellarpack.gz`: the store folder packed (native/pack_io.dart,
//   gzipped), with each entry's modification time as the release left it, since
//   today's code reads those times;
// - `seed_<n>.json`: the release's own answers and its final dump, with keys in
//   sorted order and two-space indentation. Each answer is `{text, defect}`: the
//   text of the answer (a read's text names its size and two hashes, never its
//   bytes), and `defect`, the id of the known defect the tag's table marks for that
//   op, or null.
//
// Before a file is written, the release's answers are checked against the model
// that follows the tag's known-defect table (known_defects_of.dart), and its dump
// against the table's dump. A release that disagrees with its own table is a
// finding: the generator stops and writes nothing for that run.
//
// A run whose pair of files exists is skipped before it starts, with one line. A
// pair with one file missing fails and names the missing one. With `VERIFY=1` a
// pair that exists is run again and its answers and dump are compared with the
// JSON; nothing is written. The committed bytes are what the release wrote: a
// store's times and owner ids differ from run to run, so bytes are never compared.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'core/dump.dart';
import 'core/fixture_plan.dart';
import 'core/fixture_stacks.dart';
import 'core/model.dart';
import 'core/ops.dart';
import 'core/text.dart';
import 'known_defects_of.dart';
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

/// The problems of [run] against the model the tag's table gives: an op whose
/// answer differs, or a final dump that differs. Null when the release agrees with
/// its table throughout.
String? _againstTable(
  String tag,
  int seed,
  String stack,
  OpMix mix,
  TagRun run,
) {
  final ops = generateOps(seed, fixtureReleaseOps, mix: mix);
  final model = ModelStore(defects: knownDefectsOf(tag, stack));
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

/// Whether the answers and the dump of [held] (a committed JSON) are those of [fresh]
/// (the same record as [_fixtureJson] writes).
bool _sameRecord(String held, String fresh) {
  final left = jsonDecode(held) as Map<String, Object?>;
  final right = jsonDecode(fresh) as Map<String, Object?>;
  return jsonEncode(left['answers']) == jsonEncode(right['answers']) &&
      jsonEncode(left['dump']) == jsonEncode(right['dump']);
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

/// [value], or null when it is absent or empty (`make` passes an empty TAG).
String? _nonEmpty(String? value) =>
    (value == null || value.isEmpty) ? null : value;

Future<void> main() async {
  final scratch = Platform.environment['CELLAR_COMPAT_SCRATCH'];
  if (scratch == null) {
    stderr.writeln('set CELLAR_COMPAT_SCRATCH to a scratch folder');
    exit(2);
  }
  final verify = Platform.environment['VERIFY'] == '1';
  final started = DateTime.now();
  final problems = <String>[];
  var written = 0;
  var skipped = 0;
  var verified = 0;
  // CELLAR_COMPAT_OUT moves the output (a scratch folder for a regeneration to
  // compare with the committed files); the default is the committed folder.
  final outRoot =
      Platform.environment['CELLAR_COMPAT_OUT'] ?? 'test/fixtures/compat';
  final only = _onlyRuns(Platform.environment['CELLAR_COMPAT_ONLY']);
  // CELLAR_COMPAT_TAG (`make compat-fixtures TAG=`) names one tag of the table.
  final onlyTag = _nonEmpty(Platform.environment['CELLAR_COMPAT_TAG']);
  if (onlyTag != null && !compatTags.containsKey(onlyTag)) {
    stderr.writeln(
      'TAG=$onlyTag is not a tag of tool/compat/core/fixture_stacks.dart',
    );
    exit(2);
  }
  for (final job in fixturePlan()) {
    if (onlyTag != null && job.tag != onlyTag) continue;
    if (only != null && !only.contains('${job.stack}/${job.seed}')) continue;
    final tag = job.tag;
    final stack = job.stack;
    final seed = job.seed;
    final folder = '$tag/$stack';
    final gzFile = File('$outRoot/$folder/seed_$seed.cellarpack.gz');
    final jsonFile = File('$outRoot/$folder/seed_$seed.json');
    final haveGz = gzFile.existsSync();
    final haveJson = jsonFile.existsSync();
    if (haveGz != haveJson) {
      final missing = haveGz ? jsonFile.path : gzFile.path;
      problems.add(
        '$folder seed $seed: $missing is missing; the pair is both files or neither',
      );
      continue;
    }
    if (haveGz && !verify) {
      stdout.writeln('$folder seed $seed: already there, skipped');
      skipped++;
      continue;
    }
    if (verify && !haveGz) {
      problems.add('$folder seed $seed: VERIFY=1 and no pair to verify');
      continue;
    }
    final tmp = Directory(scratch).createTempSync('fixture_${stack}_$seed');
    try {
      final run = await runTagStore(
        tag: tag,
        api: compatTags[tag]!.api,
        folder: '${tmp.path}/store',
        seed: seed,
        count: fixtureReleaseOps,
        first: 0,
        stack: stack,
        environment: {'CELLAR_COMPAT_MIX': job.mixName},
      );
      final problem = _againstTable(tag, seed, stack, job.mix, run);
      if (problem != null) {
        problems.add(problem);
        continue;
      }
      final json = _fixtureJson(seed, run);
      if (verify) {
        if (_sameRecord(jsonFile.readAsStringSync(), json)) {
          verified++;
          stdout.writeln('$folder seed $seed: answers and dump verified');
        } else {
          problems.add('$folder seed $seed: the answers or the dump differ');
        }
        continue;
      }
      final gz = await packFolder('${tmp.path}/store');
      gzFile.parent.createSync(recursive: true);
      gzFile.writeAsBytesSync(gz);
      jsonFile.writeAsBytesSync(Uint8List.fromList(utf8.encode(json)));
      written++;
      final elapsed = DateTime.now().difference(started).inSeconds;
      stdout.writeln(
        '$folder seed $seed: pack ${gz.length} bytes, ${elapsed}s so far',
      );
    } finally {
      tmp.deleteSync(recursive: true);
    }
  }
  final wall = DateTime.now().difference(started).inSeconds;
  stdout.writeln(
    'fixtures: $written written, $skipped already there, $verified verified; '
    'wall ${wall}s',
  );
  if (problems.isNotEmpty) {
    stderr.writeln(problems.join('\n'));
    exit(1);
  }
}
