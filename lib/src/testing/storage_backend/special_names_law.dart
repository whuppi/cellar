import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/spelling_objects.dart';

/// Names a file system treats specially are ordinary keys.
void specialNamesLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  final objects = SpellingObjects(backend);

  /// The checks of keys a file system treats specially: each keeps its own
  /// bytes and listing, and a delete of one leaves the others whole. [why]
  /// names what the store must keep apart.
  void specialGroup({
    required String name,
    required List<String> keys,
    required String listPrefix,
    required List<String> listed,
    required String deleted,
    required String why,
  }) {
    s.group('names a file system treats specially: $name', () {
      s.check('each key keeps its own bytes, content type, metadata and size, '
          '$name', () async {
        await objects.writeEach(keys);
        for (var i = 0; i < keys.length; i++) {
          await objects.expectOwn(
            keys,
            i,
            why:
                'this store does not keep `${keys[i]}` '
                'as an ordinary key: $why',
          );
        }
      });

      s.check('a prefix lists its keys once, and no other, $name', () async {
        await objects.writeEach(keys);
        expect(
          await objects.keysUnder(listPrefix),
          listed.toSet(),
          reason: 'this store lists the wrong keys under `$listPrefix`: $why',
        );
      });

      s.check('a delete of one key leaves the rest whole, $name', () async {
        await objects.writeEach(keys);
        await backend().delete(deleted);
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == deleted) continue;
          await objects.expectOwn(
            keys,
            i,
            why:
                'this store lost `${keys[i]}` when `$deleted` was deleted: '
                '$why',
          );
        }
      });
    });
  }

  specialGroup(
    name: 'a name that is the marker of another object\'s metadata',
    keys: const ['x', 'x.META.JSON'],
    listPrefix: 'x',
    listed: const ['x', 'x.META.JSON'],
    deleted: 'x',
    why:
        'a name the store writes beside another object (the metadata of `x`) '
        'is not free for a key of its own',
  );

  specialGroup(
    name: 'device and reserved names',
    keys: const ['con', 'aux.txt', 'NUL', 'end.', 'end'],
    listPrefix: 'end',
    listed: const ['end.', 'end'],
    deleted: 'end.',
    why:
        'a file system reserves a device name, or treats a trailing dot as '
        'part of the name, so the store must give such a key a name of its own',
  );

  final long = 'l' * 300;
  final longTwin = '${'l' * 299}m';
  specialGroup(
    name: 'a segment of 300 characters',
    keys: [long, longTwin],
    listPrefix: 'l' * 299,
    listed: [long, longTwin],
    deleted: long,
    why:
        'a file name is limited to 255 bytes, so the store must give a '
        'segment of 300 characters a name of its own',
  );
}
