// vm-only: reads a file-system bucket through the VolatileFileSystem.
/// What a file-system bucket may hold after a kill, held to the current spec of
/// the file system and to the chunked layer's format 1 spec. Before a reopen,
/// every file name matches a rule of one of the two specs, and every owned
/// sidecar conforms to its rule's record. After an open sweep, no transient
/// name is left whose owner the sweep's own check calls gone.
library;

import 'dart:convert';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:cellar/src/format/specs/chunked/format_1_0.dart'
    show chunkedFormat1_0;

import '../format/store_validator.dart'
    show validateNames, validateRecord, validateStoredRecord;
import 'volatile_file_system.dart';

/// The file-system spec a bucket is held to, the current one.
StoreSpec get _fileSystemSpec => formatSpecs['file_system']!.last;

/// A key no test writes. Any read opens the store, and a read of a missing key
/// writes nothing.
const String _openProbeKey = 'open-probe';

/// The names of the files under [root] on [disk], relative to it.
Future<List<String>> _fileNames(VolatileFileSystem disk, String root) async {
  if (!await disk.folderExists(root)) return const [];
  final names = <String>[];
  await for (final entry in disk.listFolder(root, recursive: true)) {
    if (entry.isFile) names.add(entry.path.substring(root.length + 1));
  }
  return names;
}

/// Problems of the bucket at [root] on [disk] before anything reopens it: the
/// names matching no rule of either spec, a name matching two rules of one
/// spec, and a sidecar whose record breaks its rule. Empty when it holds only
/// what the specs allow.
Future<List<String>> bucketProblemsBeforeReopen(
  VolatileFileSystem disk,
  String root,
) async {
  final names = await _fileNames(disk, root);
  final fileSystem = validateNames(
    _fileSystemSpec,
    names,
    reservedPrefixes: const ['.cellar/'],
  );
  final chunked = validateNames(
    chunkedFormat1_0,
    names,
    reservedPrefixes: const [],
  );
  final problems = <String>[
    ...fileSystem.problems,
    ...chunked.problems,
    for (final name in names)
      if (!fileSystem.matched.containsKey(name) &&
          !chunked.matched.containsKey(name))
        '$name matches no rule of the file system or chunked spec',
  ];
  for (final MapEntry(:key, :value) in fileSystem.matched.entries) {
    if (value.record == null) continue;
    final decoded = jsonDecode(utf8.decode(await disk.readFile('$root/$key')));
    problems.addAll(
      validateStoredRecord(
        specs: formatSpecs['file_system']!,
        spec: _fileSystemSpec,
        rule: value,
        value: decoded,
      ).map((p) => '$key: $p'),
    );
  }
  for (final MapEntry(:key, :value) in chunked.matched.entries) {
    final record = value.record;
    if (record == null) continue;
    final sidecar = '$root/$key.meta.json';
    if (!await disk.fileExists(sidecar)) {
      problems.add('$key: a manifest has no sidecar, so no metadata');
      continue;
    }
    final decoded = jsonDecode(utf8.decode(await disk.readFile(sidecar)));
    final metadata = decoded is Map ? decoded['metadata'] : null;
    final layer = metadata is Map
        ? {
            for (final field in record.fields)
              if (metadata[field.name] != null)
                field.name: metadata[field.name],
          }
        : metadata;
    problems.addAll(
      validateRecord(record, layer).map((p) => '$key metadata: $p'),
    );
  }
  return problems;
}

/// Problems of the bucket at [root] on [disk] after an open sweep: opens [fresh],
/// a backend over [disk], which runs the sweep, then reports every transient
/// name whose owner the sweep's own check calls gone.
Future<List<String>> bucketProblemsAfterSweep(
  VolatileFileSystem disk,
  String root,
  FileSystemBackend fresh,
) async {
  await fresh.exists(_openProbeKey);
  final names = await _fileNames(disk, root);
  final verdict = validateNames(
    _fileSystemSpec,
    names,
    reservedPrefixes: const ['.cellar/'],
  );
  final problems = <String>[];
  for (final MapEntry(:key, :value) in verdict.matched.entries) {
    if (value.nameClass != NameClass.transient) continue;
    final owner = fileSystemOwnerOfName(key);
    if (owner == null) continue;
    // A leftover whose owner file is missing may stay for the grace the
    // sweep gives it; the bound after the sweep below judges it.
    if (!await disk.fileExists('$root/.cellar/owners/$owner')) continue;
    if (await fileSystemBackendOwnerIsGone(fresh, owner)) {
      problems.add('$key is transient and its owner $owner is gone');
    }
  }
  return problems;
}

/// The owner-named leftovers of [root] on [disk] that remain: a transient name
/// whose owner the name carries. Every such name is a leftover of a write, a
/// mark, a staging folder or a handle.
Future<List<String>> ownerNamedLeftovers(
  VolatileFileSystem disk,
  String root,
) async {
  final names = await _fileNames(disk, root);
  final verdict = validateNames(
    _fileSystemSpec,
    names,
    reservedPrefixes: const ['.cellar/'],
  );
  return [
    for (final MapEntry(:key, :value) in verdict.matched.entries)
      if (value.nameClass == NameClass.transient &&
          fileSystemOwnerOfName(key) != null)
        key,
  ];
}

/// The latest modification time of a file under [root] on [disk], or null when
/// there is none.
Future<DateTime?> latestModified(VolatileFileSystem disk, String root) async {
  DateTime? latest;
  await for (final entry in disk.listFolder(root, recursive: true)) {
    if (!entry.isFile) continue;
    final facts = await disk.statFile(entry.path);
    if (facts == null) continue;
    if (latest == null || facts.modified.isAfter(latest)) {
      latest = facts.modified;
    }
  }
  return latest;
}
