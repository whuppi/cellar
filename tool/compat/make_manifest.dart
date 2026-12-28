// Writes the MANIFEST.json of one tag's folder of committed stores, or adds the
// rows it lacks: one for each pack, with its SHA-256.
//
// - A manifest that is there keeps every row and every field as they are, and only
//   gains rows for packs that have none. That is the one change
//   test/guards/compat_fixtures_guard_test.dart allows once the tag exists.
// - A new manifest of a tag that exists names the tag's commit and the Dart of the
//   SDK its .fvmrc pins, since the tag's own code writes its stores.
// - A new manifest before the tag exists is for the stores of a new format, which
//   the code in this tree wrote. It names the git tree of lib/, which stays the
//   same however the branch is joined; the commit is a note, since a squash can
//   drop it. It refuses a lib/ that differs from HEAD, whose tree would not be the
//   code that ran.
//
// usage: dart run tool/compat/make_manifest.dart <tag>   (`make compat-manifest TAG=<tag>`)
library;

import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import '../../test/guards/pack_manifest.dart';

String _git(List<String> args) {
  final result = Process.runSync('git', args);
  if (result.exitCode != 0) {
    throw StateError('git ${args.join(' ')}: ${result.stderr}');
  }
  return (result.stdout as String).trim();
}

/// The Dart version of the SDK that [tag] pins.
String _dartOf(String tag) {
  final pinned = jsonDecode(_git(['show', '$tag:.fvmrc'])) as Map;
  final file = File(
    '${Platform.environment['HOME']}/fvm/versions/${pinned['flutter']}'
    '/bin/cache/dart-sdk/version',
  );
  if (!file.existsSync()) {
    throw StateError(
      '${file.path} is missing: the stores of $tag need its SDK',
    );
  }
  return file.readAsStringSync().trim();
}

/// Writes or completes the manifest of [folder], the stores of [tag], and
/// answers a line that says what it did.
String makeManifest(String tag, String folder) {
  final file = File('$folder/$manifestName');
  final hashes = packHashes(folder);
  if (hashes.isEmpty) throw StateError('$folder holds no pack');
  if (file.existsSync()) {
    final before = file.readAsStringSync();
    final after = withNewRows(before, hashes);
    if (after == before) return '$manifestName: every pack has its row';
    file.writeAsStringSync(after);
    return '$manifestName: rows added, ${hashes.length} in all';
  }
  final host = Abi.current().toString().replaceAll('_', '-');
  if (libTreeAt('refs/tags/$tag') != null) {
    file.writeAsStringSync(
      manifestText(
        tag: tag,
        commit: _git(['rev-parse', 'refs/tags/$tag^{commit}']),
        dartSdk: _dartOf(tag),
        host: host,
        hashes: hashes,
      ),
    );
    return '$manifestName: written, for the code of $tag';
  }
  final changed = _git(['status', '--porcelain', '--', 'lib']);
  if (changed.isNotEmpty) {
    throw StateError('lib/ differs from HEAD:\n$changed');
  }
  final tree = libTreeAt('HEAD')!;
  file.writeAsStringSync(
    manifestText(
      tag: tag,
      commit: _git(['rev-parse', 'HEAD']),
      dartSdk: Platform.version.split(' ').first,
      host: host,
      hashes: hashes,
      libTree: tree,
    ),
  );
  return '$manifestName: written, for the lib/ of tree $tree';
}

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: dart run tool/compat/make_manifest.dart <tag>');
    exit(2);
  }
  stdout.writeln(
    makeManifest(args.single, 'test/fixtures/compat/${args.single}'),
  );
}
