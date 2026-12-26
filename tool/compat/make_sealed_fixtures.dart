// Writes the committed stores of sealed objects of the stacks that run on the VM:
// a filesystem bucket (`sealed`) and the folder of a part store (`sealedParts`),
// each packed as the other native stores are (native/pack_io.dart), beside a
// record of what it holds. The browser's store is written by
// sealed/web_generate_test.dart. The plan is in sealed/sealed_plan.dart.
//
// Run it by hand (`make compat-sealed-fixtures TAG=<tag>` runs both), once for
// each format: the bytes come from the code in the tree, and a committed store
// never changes. A store whose two files are there is skipped, and one with a
// single file fails. Each new store is unpacked again and read before its files
// are written.
//
// usage: dart run tool/compat/make_sealed_fixtures.dart <output folder>
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'api_2/part_folder.dart';
import 'native/pack_io.dart';
import 'sealed/sealed_plan.dart';

/// A store of [stack] over the bucket folder [folder], and what writes it there.
({StorageBackend store, Future<void> Function() close}) openSealedStack(
  String stack,
  String folder,
) {
  switch (stack) {
    case 'sealed':
      final files = FileSystemBackend(folder);
      return (store: files, close: files.dispose);
    case 'sealedParts':
      final parts = loadPartFolder(folder);
      final engine = PartStoreBackend(store: parts, partSize: 4096);
      return (
        store: engine,
        close: () async {
          await engine.dispose();
          savePartFolder(parts, folder);
        },
      );
    default:
      throw ArgumentError.value(stack, 'stack', 'is no stack of the plan');
  }
}

/// Throws unless the store of [stack] in [folder] holds the plan.
Future<void> checkSealedFolder(String stack, String folder) async {
  final (:store, :close) = openSealedStack(stack, folder);
  try {
    final layer = sealedPlanLayer(store);
    for (final object in sealedPlan) {
      final bytes = await layer.read(object.key);
      final expected = object.plaintext;
      var same = bytes.length == expected.length;
      for (var i = 0; same && i < bytes.length; i++) {
        same = bytes[i] == expected[i];
      }
      if (!same) throw StateError('$stack: ${object.key} reads otherwise');
    }
  } finally {
    await close();
  }
}

/// The pack of a new store of [stack], made and read in folders under [temp].
Future<Uint8List> sealedPack(String stack, Directory temp) async {
  final written = '${temp.path}/$stack-written';
  Directory(written).createSync(recursive: true);
  final (:store, :close) = openSealedStack(stack, written);
  try {
    await writeSealedPlan(store);
  } finally {
    await close();
  }
  final pack = await packFolder(written);
  final again = '${temp.path}/$stack-again';
  await unpackInto(pack, again);
  await checkSealedFolder(stack, again);
  return pack;
}

/// Writes the missing stores under [out] and answers a line for each stack.
Future<List<String>> makeSealedFixtures(String out) async {
  final lines = <String>[];
  final temp = await Directory.systemTemp.createTemp('cellar_sealed_');
  try {
    for (final stack in sealedNativeStacks) {
      final base = '$out/$stack/seed_$sealedSeed';
      final pack = File('$base.cellarpack.gz');
      final record = File('$base.json');
      if (pack.existsSync() != record.existsSync()) {
        throw StateError('$base: one of its two files is there');
      }
      if (pack.existsSync()) {
        lines.add('$stack: already there, skipped');
        continue;
      }
      final bytes = await sealedPack(stack, temp);
      pack
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes);
      record.writeAsStringSync(sealedPlanRecord());
      lines.add('$stack: written, ${bytes.length} bytes');
    }
  } finally {
    await temp.delete(recursive: true);
  }
  return lines;
}

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln(
      'usage: dart run tool/compat/make_sealed_fixtures.dart <output folder>',
    );
    exit(2);
  }
  (await makeSealedFixtures(args.single)).forEach(stdout.writeln);
}
