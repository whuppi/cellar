import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

/// A stack under test, and the way to store an object in it as an older
/// version did, past the key rule.
typedef ConflictingPairStack = ({
  StorageBackend stack,
  Future<void> Function(String key, Uint8List bytes) plant,
  bool readable,
});

/// A store that already holds `a` and `a/x`, written by a version that
/// allowed both, keeps working for both keys. The rule stops a conflict from
/// being created: it never refuses a write to a key that holds an object, and
/// it still refuses a new key that would join the conflict (`a/y`).
///
/// `readable` says the objects planted in a stack read back as planted, which
/// a stack that encrypts cannot do.
void runConflictingPairBattery(
  String name,
  ConflictingPairStack Function() create,
) {
  group('A store that holds an object and one below it, over $name', () {
    late ConflictingPairStack under;
    final one = Uint8List.fromList(utf8.encode('one'));
    final two = Uint8List.fromList(utf8.encode('two'));
    final fresh = Uint8List.fromList(utf8.encode('fresh'));

    Matcher conflict(String key, String conflictsWith) =>
        isA<KeyConflictError>()
            .having((e) => e.key, 'key', key)
            .having((e) => e.conflictsWith, 'conflictsWith', conflictsWith);

    setUp(() async {
      under = create();
      await under.plant('a', one);
      await under.plant('a/x', two);
      await under.stack.write('source', fresh);
    });

    final writers = <String, Future<void> Function(StorageBackend, String)>{
      'write': (b, key) => b.write(key, fresh),
      'writeStream': (b, key) => b.writeStream(key, Stream.value(fresh)),
      'copy': (b, key) => b.copy('source', key),
    };

    for (final writer in writers.entries) {
      group(writer.key, () {
        test('replaces the object, and the other one is as it was', () async {
          await writer.value(under.stack, 'a');
          await writer.value(under.stack, 'a/x');

          expect(await under.stack.read('a'), fresh);
          expect(await under.stack.read('a/x'), fresh);
          expect(await under.stack.exists('a'), isTrue);
          expect(await under.stack.exists('a/x'), isTrue);
        });

        test('leaves the other object untouched', () async {
          await writer.value(under.stack, 'a');

          if (under.readable) expect(await under.stack.read('a/x'), two);
          expect(await under.stack.exists('a/x'), isTrue);
          await writer.value(under.stack, 'a/x');
          expect(await under.stack.exists('a'), isTrue);
        });

        test('refuses a new key that would join the conflict', () async {
          await expectLater(
            writer.value(under.stack, 'a/y'),
            throwsA(conflict('a/y', 'a')),
          );
          expect(await under.stack.exists('a/y'), isFalse);
        });

        test('accepts a key beside them', () async {
          await writer.value(under.stack, 'b/y');
          await writer.value(under.stack, 'a_');
          expect(await under.stack.exists('b/y'), isTrue);
        });
      });
    }

    test('both objects can still be read and deleted', () async {
      expect(await under.stack.exists('a'), isTrue);
      expect(await under.stack.exists('a/x'), isTrue);
      if (under.readable) {
        expect(await under.stack.read('a'), one);
        expect(await under.stack.read('a/x'), two);
      }
      await under.stack.delete('a');
      await under.stack.delete('a/x');
      expect(await under.stack.exists('a'), isFalse);
      expect(await under.stack.exists('a/x'), isFalse);
    });
  });
}
