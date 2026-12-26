/// One call puts an object under a folder, or takes the last one out of it, at
/// the same moment as another writes an object with the folder's name, hundreds
/// of times on a real folder. The steps are placed exactly in
/// `file_system_folder_conflict_battery.dart`; here they fall as they fall, and
/// every answer has to be one a caller can act on.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show KeyConflictError, WriteBusyError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../harness/temp_dir.dart';
import '../harness/timeouts.dart';

const _rounds = 500;

final Uint8List _under = Uint8List.fromList([1, 2, 3]);
final Uint8List _name = Uint8List.fromList([9, 9]);

/// What an answer is called in the counts; a wrong one is its own text.
String _called(String key, String other, Object? error) => switch (error) {
  null => 'done',
  KeyConflictError(key: final k, :final conflictsWith)
      when k == key && conflictsWith == other =>
    'conflict',
  WriteBusyError(key: final k) when key == 'a' && k == key => 'busy',
  _ => 'wrong: $error',
};

void registerFileSystemCollisionTests() {
  for (final how in [
    'write',
    'writeStream',
    'copy',
    'move',
    'delete',
    'away',
  ]) {
    for (final shared in [true, false]) {
      test(
        'a $how of a/c against a write of a, ${shared ? 'one instance' : 'two instances'}: '
        'every answer is done, a conflict with the other key, or another '
        'write in progress',
        () async {
          final dir = await makeTempDir('fs_collision_');
          addTearDown(() => dir.delete(recursive: true));
          final one = FileSystemBackend(dir.path);
          final two = shared ? one : FileSystemBackend(dir.path);
          final got = <String, int>{};
          await one.write('src', _under);
          for (var i = 0; i < _rounds; i++) {
            if (how == 'move') await one.write('m', _under);
            if (how == 'delete' || how == 'away') {
              await one.write('a/c', _under);
            }
            final [under, name] = await Future.wait([
              for (final call in [
                switch (how) {
                  'write' => one.write('a/c', _under),
                  'writeStream' => one.writeStream('a/c', Stream.value(_under)),
                  'copy' => one.copy('src', 'a/c'),
                  'move' => one.capabilities.mover!.move('m', 'a/c'),
                  'delete' => one.delete('a/c'),
                  _ => one.capabilities.mover!.move('a/c', 'z'),
                },
                two.write('a', _name),
              ])
                call.then<Object?>(
                  (_) => null,
                  onError: (Object error) => error,
                ),
            ]);
            for (final answer in [
              '$how ${_called('a/c', 'a', under)}',
              'a ${_called('a', 'a/c', name)}',
            ]) {
              got[answer] = (got[answer] ?? 0) + 1;
            }
            // What was told is what is there.
            if (under == null && how != 'delete' && how != 'away') {
              expect(await two.read('a/c'), _under);
              expect(name, isNotNull);
            }
            if (name == null) expect(await one.read('a'), _name);
            if (how == 'move' && under != null) {
              expect(await one.read('m'), _under);
            }
            for (final key in ['a', 'a/c', 'm', 'z']) {
              await one.delete(key);
            }
            final folder = Directory('${dir.path}/a');
            if (folder.existsSync()) folder.deleteSync();
          }
          printOnFailure('$got');
          expect(got.keys.where((answer) => answer.contains('wrong')), isEmpty);
          await one.dispose();
          if (!shared) await two.dispose();
        },
        tags: 'stress',
        timeout: t(60),
      );
    }
  }
}
