// Writes MANIFEST.json beside the stores of sealed objects of one tag's folder:
// the SHA-256 of each pack, and the git tree of lib/ whose code wrote them. The
// tree stays the same however the branch is joined, so
// test/guards/compat_manifest_guard_test.dart holds it against the tag's own.
// The commit is a note: a squash can drop it.
//
// `make compat-sealed-fixtures TAG=<tag>` runs it last. It refuses a lib/ that
// differs from HEAD, whose tree would not be the code that ran. A manifest that is
// there is never written again.
//
// usage: dart run tool/compat/sealed/make_manifest.dart <tag>
library;

import 'dart:ffi' show Abi;
import 'dart:io';

import '../../../test/guards/pack_manifest.dart';
import 'sealed_plan.dart';

String _git(List<String> args) {
  final result = Process.runSync('git', args);
  if (result.exitCode != 0) {
    throw StateError('git ${args.join(' ')}: ${result.stderr}');
  }
  return (result.stdout as String).trim();
}

/// Writes the manifest of [folder], the stores of [tag], and answers a line.
String makeSealedManifest(String tag, String folder) {
  final file = File('$folder/$manifestName');
  if (file.existsSync()) return '$manifestName: already there, skipped';
  for (final stack in [...sealedNativeStacks, sealedWebStack]) {
    if (!File('$folder/$stack/seed_$sealedSeed.json').existsSync()) {
      throw StateError('$folder has no $stack store yet');
    }
  }
  final changed = _git(['status', '--porcelain', '--', 'lib']);
  if (changed.isNotEmpty) {
    throw StateError('lib/ differs from HEAD:\n$changed');
  }
  final tree = _git(['rev-parse', 'HEAD:lib']);
  file.writeAsStringSync(
    manifestText(
      tag: tag,
      commit: _git(['rev-parse', 'HEAD']),
      dartSdk: Platform.version.split(' ').first,
      host: Abi.current().toString().replaceAll('_', '-'),
      hashes: packHashes(folder),
      libTree: tree,
    ),
  );
  return '$manifestName: written, for the lib/ of tree $tree';
}

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: dart run $_self <tag>');
    exit(2);
  }
  stdout.writeln(
    makeSealedManifest(args.single, 'test/fixtures/compat/${args.single}'),
  );
}

const String _self = 'tool/compat/sealed/make_manifest.dart';
