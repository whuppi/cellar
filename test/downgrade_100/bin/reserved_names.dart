// vm-only: the 1.0.0 application writes real folders through dart:io.
/// Writes, with cellar 1.0.0 from pub.dev, the stores whose keys meet the names
/// 2.0.0 keeps for itself: `<root>/<store>/default/`. The files are listed in
/// `test/harness/reserved_stores_1_0.dart`, which the driver compares.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart'
    show FileSystemBackend, WriteOptions;

const _wrapper = '.v0123456789abcdef';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Future<void> _through(String root, String? prefix, List<String> keys) async {
  final cellar = Cellar.atPath(root, name: 'app', keyPrefix: prefix);
  await cellar.open();
  for (final key in keys) {
    final path = prefix == null ? key : '$prefix/$key';
    await cellar.write(key, _bytes(path), contentType: 't/x');
  }
  await cellar.close();
}

Future<void> main(List<String> args) async {
  final root = args.single;
  await _through('$root/resembling', null, [
    'volumes/a',
    'k/made',
    'k/data/f',
    'trash/x',
    'staging/x',
  ]);
  await _through('$root/dotSegment', 'k/$_wrapper', ['f']);
  await _through('$root/insideVolumes', '.cellar/volumes/k/$_wrapper', ['f']);
  await _through('$root/likeAnEngine', '.cellar/volumes/k/$_wrapper/data', [
    'f',
  ]);
  final direct = FileSystemBackend('$root/elsewhere/default');
  for (final key in [
    '.cellar/mine',
    '.cellar/volumes/f',
    '.cellar/staging/f/g',
  ]) {
    await direct.write(
      key,
      _bytes(key),
      const WriteOptions(contentType: 't/x'),
    );
  }
  await direct.dispose();
}
