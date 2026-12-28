import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemSidecar2_0;
import 'package:test/test.dart';

import '../../batteries/hostile_record_battery.dart';
import '../../harness/damageable_store.dart' show hostileJson;
import '../../harness/volatile_file_system.dart';

const _previousBody = BodyIdentity(size: 4, modified: 100, crc32: 0xaaaa);
const _currentBody = BodyIdentity(size: 4, modified: 100, crc32: 0xbbbb);

const _previous = SidecarEntry(
  contentType: 'a/a',
  metadata: {'who': 'previous'},
  body: _previousBody,
);
const _current = SidecarEntry(
  contentType: 'b/b',
  metadata: {'who': 'current'},
  body: _currentBody,
);

/// The content type [sidecar] gives the body of [size] bytes modified at
/// [modified].
String? resolved(Sidecar sidecar, {required int size, required int modified}) =>
    sidecar.resolve(size: size, modified: modified).contentType;

/// A bucket of the test disk whose sidecars a test can rewrite.
HostileStore _hostile() {
  final disk = VolatileFileSystem();
  return (
    backend: fileSystemBackendWithSeams('/store', os: disk),
    change: (key, change) async {
      final path = '/store/$key.meta.json';
      final record = jsonDecode(utf8.decode(await disk.readFile(path))) as Map;
      await disk.writeFile(
        path,
        Uint8List.fromList(
          utf8.encode(hostileJson(change(record.cast<String, Object?>()))),
        ),
      );
    },
  );
}

void registerSidecarTests() {
  runHostileRecordBattery('FileSystemBackend', fileSystemSidecar2_0, _hostile);
  group('Sidecar.resolve', () {
    const both = Sidecar(current: _current, previous: _previous);

    test('a body of the previous identity alone reads the previous entry', () {
      final other = BodyIdentity(size: 9, modified: 1);
      final sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'b/b',
          metadata: const {},
          body: other,
        ),
        previous: _previous,
      );
      expect(resolved(sidecar, size: 4, modified: 100), 'a/a');
    });

    test('a body that matches neither identity reads the current entry', () {
      expect(resolved(both, size: 7, modified: 5), 'b/b');
    });

    test('a sidecar from 1.0.0 has no identity and reads as current', () {
      final sidecar = Sidecar.parse(
        utf8.encode('{"contentType":"c/c","metadata":{"x":"y"}}'),
      )!;
      expect(resolved(sidecar, size: 4, modified: 100), 'c/c');
    });

    test('two identities that tie by size and time read the current entry', () {
      expect(resolved(both, size: 4, modified: 100), 'b/b');
    });

    test('identical identities under different metadata read the current '
        'entry', () {
      const same = BodyIdentity(size: 4, modified: 100, crc32: 0xaaaa);
      const sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'b/b',
          metadata: {'who': 'current'},
          body: same,
        ),
        previous: SidecarEntry(
          contentType: 'a/a',
          metadata: {'who': 'previous'},
          body: same,
        ),
      );
      expect(resolved(sidecar, size: 4, modified: 100), 'b/b');
    });

    test('two identities with the same metadata read as current', () {
      const sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'a/a',
          metadata: {'who': 'previous'},
          body: _currentBody,
        ),
        previous: _previous,
      );
      expect(resolved(sidecar, size: 4, modified: 100), 'a/a');
    });
  });

  group('objectEtag', () {
    test('is the two times and the size in base 36, joined by dashes', () {
      expect(
        objectEtag(bodyModified: 36, sidecarModified: 71, size: 35, rev: null),
        '10-1z-z',
      );
    });

    test('gives 0 for an object with no metadata file', () {
      expect(
        objectEtag(bodyModified: 36, sidecarModified: null, size: 1, rev: null),
        '10-0-1',
      );
    });

    test('is the rev, as written, when the entry gives one', () {
      expect(
        objectEtag(bodyModified: 1, sidecarModified: 2, size: 3, rev: 'r0ab'),
        'r0ab',
      );
    });

    test('differs when a time, the size or the stamp differs', () {
      final etags = {
        objectEtag(bodyModified: 5, sidecarModified: 7, size: 1, rev: null),
        objectEtag(bodyModified: 6, sidecarModified: 7, size: 1, rev: null),
        objectEtag(bodyModified: 5, sidecarModified: 8, size: 1, rev: null),
        objectEtag(bodyModified: 7, sidecarModified: 5, size: 1, rev: null),
        objectEtag(bodyModified: 5, sidecarModified: null, size: 1, rev: null),
        objectEtag(bodyModified: 5, sidecarModified: 7, size: 2, rev: null),
        objectEtag(bodyModified: 5, sidecarModified: 7, size: 1, rev: 'r5'),
      };
      expect(etags, hasLength(7));
    });

    test('is equal for equal inputs', () {
      expect(
        objectEtag(bodyModified: 123, sidecarModified: 987, size: 4, rev: null),
        objectEtag(bodyModified: 123, sidecarModified: 987, size: 4, rev: null),
      );
    });

    test(
      'never holds a dash in the rev form, so the two forms cannot collide',
      () {
        final revved = objectEtag(
          bodyModified: 1,
          sidecarModified: null,
          size: 1,
          rev: 'r00ab',
        );
        expect(revved.contains('-'), isFalse);
        expect(revved.startsWith('r'), isTrue);
      },
    );
  });

  group('Sidecar identity and unknown fields (F3)', () {
    Map<String, Object?> jsonOf(Sidecar sidecar) =>
        (jsonDecode(utf8.decode(sidecar.encode())) as Map)
            .cast<String, Object?>();

    test('a field a later build adds to a marked sidecar does not make the '
        'file foreign', () {
      final bytes = sidecarBytes({
        ...jsonOf(
          const Sidecar(
            current: SidecarEntry(contentType: 'c/t', metadata: {'m': '1'}),
          ),
        ),
        'laterField': 'kept',
      });
      expect(Sidecar.isWrittenByCellar(bytes), isTrue);
    });

    test('a sidecar of the 1.0.0 shape is cellar\'s; an unmarked shape an '
        'unreleased build wrote is not', () {
      expect(
        Sidecar.isWrittenByCellar(
          utf8.encode('{"contentType":"a/b","metadata":{"k":"v"}}'),
        ),
        isTrue,
      );
      final preMark = utf8.encode(
        '{"contentType":"a/b","metadata":{},"body":{"size":3,'
        '"modified":100,"crc32":"000000ff"},"rev":"r01",'
        '"agedFrom":1000,"previous":{"contentType":null,'
        '"metadata":{"m":"1"},"body":{"size":2,"modified":90}}}',
      );
      expect(Sidecar.isWrittenByCellar(preMark), isFalse);
      expect(Sidecar.parse(preMark), isNull);
    });

    test('a caller\'s JSON file with an unknown key and no mark is not '
        'cellar\'s', () {
      expect(
        Sidecar.isWrittenByCellar(
          utf8.encode(
            '{"contentType":"c/t","metadata":{},"body":null,"extra":1}',
          ),
        ),
        isFalse,
      );
    });

    test('parsing and encoding a sidecar keeps the fields this build does '
        'not know', () {
      final bytes = sidecarBytes({
        ...jsonOf(
          const Sidecar(
            current: SidecarEntry(
              contentType: 'c/t',
              metadata: {'m': '1'},
              rev: 'r00000000000000000000000000000001',
            ),
            previous: SidecarEntry(contentType: null, metadata: {'p': '2'}),
          ),
        ),
        'laterField': {'nested': true},
      });
      final sidecar = Sidecar.parse(bytes)!;
      final again = jsonOf(
        Sidecar(current: sidecar.current, previous: sidecar.previous),
      );
      expect(again['laterField'], {'nested': true});
      expect(again['rev'], 'r00000000000000000000000000000001');
    });
  });
}

List<int> sidecarBytes(Map<String, Object?> json) =>
    utf8.encode(jsonEncode(json));
