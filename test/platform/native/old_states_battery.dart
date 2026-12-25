// vm-only: opens the states a 1.0.0 store can be left in that a seeded run of
// ops does not reach (tool/compat/runner/bin/states.dart.in). The files of each
// state are what the release's real code left; `make test-cross-version` makes
// them again and compares.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/native/old_states.dart';

Future<String> _text(Future<Uint8List> read) async => utf8.decode(await read);

/// A cellar over one file-system bucket at [folder].
Future<Cellar> _open(
  String folder, {
  String? keyPrefix,
  Lifecycle? lifecycle,
  void Function(String)? onNotice,
}) async {
  final backend = FileSystemBackend(folder, onNotice: onNotice);
  final cellar = Cellar.withBackends(
    {'default': backend},
    defaultBucket: 'default',
    keyPrefix: keyPrefix,
    lifecycles: {if (lifecycle != null) 'default': lifecycle},
  );
  addTearDown(() async {
    await cellar.dispose();
    await backend.dispose();
  });
  await cellar.open();
  return cellar;
}

void registerOldStatesTests() {
  final states = readOldStates();

  /// A folder with the files of the state [name].
  Future<String> planted(String name) async {
    final folder = Directory.systemTemp.createTempSync('old_state_$name');
    addTearDown(() => folder.deleteSync(recursive: true));
    plantOldState(states[name]!, folder.path);
    return folder.path;
  }

  group('a store 1.0.0 left with two prefixes in one bucket', () {
    test('an open with clearOnOpen and one prefix leaves the other', () async {
      final folder = await planted('twoPrefixes');

      final cleared = await _open(
        folder,
        keyPrefix: 'tmp',
        lifecycle: const Lifecycle(clearOnOpen: true),
      );

      expect(await cleared.listKeys(''), isEmpty);
      final whole = await _open(folder);
      expect(await whole.listKeys(''), ['user/a/doc']);
      expect(await _text(whole.read('user/a/doc')), 'of a');
    });
  });
}
