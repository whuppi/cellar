import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

/// The abilities a scope asks of a backend, by the name of their
/// `BackendCapabilities` field. `keyLocks` is not one of them: a scope never
/// asks for a key lock, a backend's null for it is always a correct answer, and
/// its law is the key-locks suite in `lib/src/testing/`.
const List<String> _abilities = [
  'volumes',
  'mover',
  'storedBytes',
  'conditions',
  'encryption',
  'verifier',
  'materializer',
  'persistence',
  'ageStamps',
  'clearer',
];

bool _declares(BackendCapabilities capabilities, String name) => switch (name) {
  'volumes' => capabilities.volumes != null,
  'mover' => capabilities.mover != null,
  'storedBytes' => capabilities.storedBytes != null,
  'conditions' => capabilities.conditions,
  'encryption' => capabilities.encryption,
  'verifier' => capabilities.verifier != null,
  'materializer' => capabilities.materializer != null,
  'persistence' => capabilities.persistence != null,
  'ageStamps' => capabilities.ageStamps != null,
  'clearer' => capabilities.clearer != null,
  _ => throw ArgumentError.value(name, 'name', 'not an ability'),
};

/// The capabilities [backend] claims by its own type, each with whether its
/// value declares it.
Map<String, bool> _claimedByType(StorageBackend backend) {
  final has = backend.capabilities;
  return {
    if (backend is VolumeHost) 'volumes': has.volumes != null,
    if (backend is ObjectMover) 'mover': has.mover != null,
    if (backend is StoredBytesReporter) 'storedBytes': has.storedBytes != null,
    if (backend is OtherWriters) 'otherWriters': has.otherWriters != null,
    if (backend is ObjectVerifier) 'verifier': has.verifier != null,
    if (backend is ObjectMaterializer) 'materializer': has.materializer != null,
    if (backend is PersistencePermission)
      'persistence': has.persistence != null,
    if (backend is LeftoverSweeper) 'leftovers': has.leftovers != null,
    if (backend is AgeStamper) 'ageStamps': has.ageStamps != null,
    if (backend is StoreClearer) 'clearer': has.clearer != null,
    if (backend is KeyLocks) 'keyLocks': has.keyLocks != null,
    if (backend is StoreAccessReporter) 'storeAccess': has.storeAccess != null,
  };
}

Matcher _missing(String capability) => isA<CapabilityMissingError>().having(
  (e) => e.capability,
  'capability',
  capability,
);

final Uint8List _held = Uint8List.fromList([1, 2, 3, 4]);

/// What a backend must do about each ability a scope asks of it: declare it
/// in `capabilities` exactly when [offers] names it, serve one small real use
/// of it when it does, and refuse the call with a [CapabilityMissingError]
/// naming the ability, changing nothing, when it does not.
///
/// [offers] is written by hand for each stack, from what the stack does, so
/// that an ability which silently disappears or appears fails here. [create]
/// returns a fresh, empty backend for each test; [closeInner], when a stack
/// has a backend under its decorator that the decorator does not dispose,
/// disposes the one the last [create] built.
void runCapabilityLaw(
  String label,
  StorageBackend Function() create, {
  required Set<String> offers,
  Future<void> Function()? closeInner,
  bool windowsPaths = false,
}) {
  group('capability law over $label', () {
    for (final name in offers) {
      if (!_abilities.contains(name)) {
        throw ArgumentError.value(offers, 'offers', '$name is not an ability');
      }
    }

    late StorageBackend backend;
    late StorageScope scope;

    setUp(() async {
      backend = create();
      scope = StorageScope(backend);
      addTearDown(() async {
        await backend.dispose();
        await closeInner?.call();
      });
      await scope.write('held', _held);
    });

    // The listing and the held bytes, as one comparable value.
    Future<String> seen() async =>
        '${((await scope.listKeys('')).toList()..sort())} '
        '${await scope.read('held')}';

    test('declares exactly the abilities it offers', () {
      for (final name in _abilities) {
        expect(
          _declares(backend.capabilities, name),
          offers.contains(name),
          reason: name,
        );
      }
    }, timeout: t(10));

    test('its type never claims an ability that its value says is missing', () {
      expect([
        for (final MapEntry(:key, :value) in _claimedByType(backend).entries)
          if (!value) key,
      ], isEmpty);
    }, timeout: t(10));

    test('volumes', () async {
      if (offers.contains('volumes')) {
        final volume = await scope.volumes.create('v');
        expect(volume.key, 'v');
        expect(await scope.volumes.listKeys(''), ['v']);
        await scope.volumes.delete('v');
        expect(await scope.volumes.listKeys(''), isEmpty);
        return;
      }
      final before = await seen();
      await expectLater(
        () => scope.volumes.create('v'),
        throwsA(_missing('volumes')),
      );
      expect(await seen(), before);
    }, timeout: t(10));

    test('move succeeds with a mover or without', () async {
      await scope.move('held', 'moved');

      expect(await scope.read('moved'), _held);
      expect(await scope.exists('held'), isFalse);
    }, timeout: t(10));

    test('storedBytes', () async {
      final reporter = scope.storedBytes;
      if (!offers.contains('storedBytes')) {
        expect(reporter, isNull);
        return;
      }
      final reports = <StoredBytesReport>[];
      final stop = reporter!.listen(reports.add);
      await scope.write('more', _held);
      stop();
      expect(reports, isNotEmpty);
    }, timeout: t(10));

    test('encryption', () async {
      const asked = WriteOptions(encrypt: true);
      if (offers.contains('encryption')) {
        await scope.write('asked', _held, asked);
        expect((await scope.head('asked'))!.encrypted, isTrue);
        expect(await scope.read('asked'), _held);
        return;
      }
      final before = await seen();
      await expectLater(
        () => scope.write('asked', _held, asked),
        throwsA(_missing('encryption')),
      );
      expect(await seen(), before);
      expect(await scope.head('asked'), isNull);
    }, timeout: t(10));

    test('conditions', () async {
      const once = WriteOptions(ifAbsent: true);
      if (offers.contains('conditions')) {
        await scope.write('once', _held, once);
        await expectLater(
          scope.write('once', _held, once),
          throwsA(isA<PreconditionFailedError>()),
        );
        return;
      }
      final before = await seen();
      await expectLater(
        scope.write('once', _held, once),
        throwsA(_missing('conditions')),
      );
      expect(await seen(), before);
      expect(await scope.head('once'), isNull);
    }, timeout: t(10));

    test('verifier', () async {
      if (offers.contains('verifier')) {
        expect(await scope.verify('held'), isA<VerifyOutcome>());
        return;
      }
      final before = await seen();
      await expectLater(
        () => scope.verify('held'),
        throwsA(_missing('verifier')),
      );
      expect(await seen(), before);
    }, timeout: t(10));

    test('materializer', () async {
      if (offers.contains('materializer')) {
        final handle = await scope.materialize('held');
        await handle.dispose();
        return;
      }
      final before = await seen();
      await expectLater(
        () => scope.materialize('held'),
        throwsA(_missing('materializer')),
      );
      expect(await seen(), before);
    }, timeout: t(10));

    test('persistence', () async {
      final persistence = scope.backend.capabilities.persistence;
      if (!offers.contains('persistence')) {
        expect(persistence, isNull);
        return;
      }
      expect(StoragePersistence.values, contains(await persistence!.state()));
    }, timeout: t(10));

    test(
      'ageStamps: the stamp changes none of the object it is written on',
      () async {
        final stamper = scope.backend.capabilities.ageStamps;
        if (!offers.contains('ageStamps')) {
          expect(stamper, isNull);
          return;
        }
        expect(stamper, isNotNull);
        final before = (await scope.head('held'))!;
        final etag = before.etag;
        expect(etag, isNotNull);
        final reports = <StoredBytesReport>[];
        final reporter = scope.storedBytes;
        final stop = reporter?.listen(reports.add);
        final agedFrom = DateTime.utc(2026, 12, 16, 12);
        await stamper!.stamp('held', agedFrom: agedFrom, ifMatch: etag!);
        stop?.call();
        final after = (await scope.head('held'))!;
        expect(after.etag, etag, reason: 'the etag and the rev are unchanged');
        expect(
          after.lastModified,
          before.lastModified,
          reason: 'lastModified is unchanged',
        );
        expect(
          await scope.read('held'),
          _held,
          reason: 'the bytes are unchanged',
        );
        expect(after.contentType, before.contentType);
        expect(after.metadata, before.metadata);
        expect(
          after.agedFrom,
          agedFrom,
          reason: 'the stamp is stored and read',
        );
        expect(after.size, before.size);
        expect(reports, isEmpty, reason: 'no stored-bytes report is made');
        // A walk with information sees the same stamp.
        final entries = await scope.walk('', withInfo: true).toList();
        expect(entries.single.info?.agedFrom, agedFrom);
        // Another etag, or a missing key, is refused and changes nothing.
        await expectLater(
          stamper.stamp(
            'held',
            agedFrom: agedFrom.add(const Duration(hours: 1)),
            ifMatch: 'not-the-etag',
          ),
          throwsA(isA<PreconditionFailedError>()),
        );
        await expectLater(
          stamper.stamp('missing', agedFrom: agedFrom, ifMatch: etag),
          throwsA(isA<PreconditionFailedError>()),
        );
        final still = (await scope.head('held'))!;
        expect(still.etag, etag);
        expect(still.agedFrom, agedFrom);
        expect(await scope.exists('missing'), isFalse);
        // Law 8: a move keeps the age stamp, on a stack with a mover and on
        // one that copies and deletes.
        await scope.move('held', 'moved');
        expect(await scope.exists('held'), isFalse);
        expect(
          (await scope.head('moved'))!.agedFrom,
          agedFrom,
          reason: 'a move keeps the age stamp',
        );
        // A copy is a new object: no stamp from its source travels with it
        // here, where the scope has no write stamp behind it.
        await scope.copy('moved', 'copied');
        expect((await scope.head('copied'))!.agedFrom, isNull);
        expect(
          (await scope.head('moved'))!.agedFrom,
          agedFrom,
          reason: 'the source keeps its own stamp',
        );
      },
      timeout: t(10),
    );

    test(
      'clearer: clears every object and the reserved space of the store',
      () async {
        final clearer = backend.capabilities.clearer;
        if (!offers.contains('clearer')) {
          expect(clearer, isNull);
          return;
        }
        expect(clearer, isNotNull);
        await scope.write('more', _held);
        await clearer!.clear();
        expect(await StorageScope(backend).listKeys(''), isEmpty);
        await scope.write('after', _held);
        expect(await scope.read('after'), _held);
      },
      timeout: t(10),
    );

    test('a handle is a file or a URI, with an absolute uri', () async {
      if (!offers.contains('materializer')) return;
      final handle = await scope.materialize('held');
      addTearDown(handle.dispose);
      switch (handle) {
        case MaterializedFile(:final path):
          expect(handle.uri.scheme, 'file');
          expect(handle.uri, Uri.file(path, windows: windowsPaths));
        case MaterializedUri():
          expect(handle.uri.scheme, isNot('file'));
      }
      expect(handle.uri.isAbsolute, isTrue);
      expect(Uri.parse(handle.uri.toString()), handle.uri);
    }, timeout: t(10));
  });
}
