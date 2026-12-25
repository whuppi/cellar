/// The browser store's Web Lock names (P8): the spec's `locks` section names
/// each of the five name shapes and the modes it is taken in. Every name the
/// five functions return, for a database name that holds `!` and a space, is
/// one of the spec's shapes, and the encoding is `Uri.encodeComponent`.
library;

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart'
    show copyLockName, generationLockName, handleLockName, heldLockName,
        keyLockName;
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart'
    show newIncarnation;
import 'package:cellar/src/contract/key_locks.dart' show KeyLockSpace;
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbLocks2_0;
import 'package:test/test.dart';

const _database = 'a!b c';

/// The spec entry that [name] matches, by its shape's name: exactly one.
String _shapeOf(String name) {
  final shapes = [
    for (final shape in indexedDbLocks2_0)
      if (RegExp(shape.pattern).hasMatch(name)) shape.name,
  ];
  expect(shapes, hasLength(1), reason: '$name matches ${shapes.length} shapes');
  return shapes.single;
}

/// Registers the lock-name tests of the IndexedDB store.
void registerIndexedDbRowLocksTests() {
  group('IndexedDB locks: the spec names every lock name', () {
    test('each function names a lock of one shape that the spec lists', () {
      final names = {
        'handle': handleLockName(_database, newIncarnation()),
        'generation': generationLockName(_database, newIncarnation()),
        'copy': copyLockName(_database, 'copy/1 x'),
        'held': heldLockName(_database),
        'key': keyLockName(_database, KeyLockSpace.values.first, 'k/x y'),
      };
      for (final entry in names.entries) {
        expect(_shapeOf(entry.value), entry.key, reason: entry.value);
      }
    });

    test('a database name with ! and a space is encoded as '
        'Uri.encodeComponent encodes it', () {
      expect(heldLockName(_database), 'cellar held a!b%20c');
      expect(
        handleLockName(_database, 'i1'),
        'cellar h a!b%20c i1',
      );
      expect(
        generationLockName(_database, 'g1'),
        'cellar-gen:a!b%20c:g1',
      );
    });

    test('every shape the spec lists is taken in the modes the call sites '
        'use', () {
      final modes = {
        for (final shape in indexedDbLocks2_0) shape.name: shape.modes,
      };
      expect(modes, {
        'handle': ['exclusive'],
        'generation': ['exclusive', 'shared'],
        'copy': ['exclusive'],
        'held': ['exclusive', 'shared'],
        'key': ['exclusive', 'shared'],
      });
    });
  });
}
