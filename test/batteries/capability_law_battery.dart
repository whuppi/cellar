import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

/// The seven abilities a scope asks of a backend, by the name of their
/// `BackendCapabilities` field.
const List<String> _abilities = [
  'volumes',
  'mover',
  'storedBytes',
  'conditions',
  'verifier',
  'materializer',
  'persistence',
];

bool _declares(BackendCapabilities capabilities, String name) => switch (name) {
  'volumes' => capabilities.volumes != null,
  'mover' => capabilities.mover != null,
  'storedBytes' => capabilities.storedBytes != null,
  'conditions' => capabilities.conditions,
  'verifier' => capabilities.verifier != null,
  'materializer' => capabilities.materializer != null,
  'persistence' => capabilities.persistence != null,
  _ => throw ArgumentError.value(name, 'name', 'not an ability'),
};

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

    test('volumes', () async {
      if (offers.contains('volumes')) {
        final volume = await scope.volumes.create('v');
        expect(volume.key, 'v');
        expect(await scope.volumes.list(), ['v']);
        await scope.volumes.delete('v');
        expect(await scope.volumes.list(), isEmpty);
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
      final persistence = scope.persistence;
      if (!offers.contains('persistence')) {
        expect(persistence, isNull);
        return;
      }
      expect(StoragePersistence.values, contains(await persistence!.state()));
    }, timeout: t(10));

    test('a handle is a file or a URI, with an absolute uri', () async {
      if (!offers.contains('materializer')) return;
      final handle = await scope.materialize('held');
      addTearDown(handle.dispose);
      switch (handle) {
        case MaterializedFile(:final path):
          expect(handle.uri.scheme, 'file');
          expect(handle.uri, Uri.file(path));
        case MaterializedUri():
          expect(handle.uri.scheme, isNot('file'));
      }
      expect(handle.uri.isAbsolute, isTrue);
      expect(Uri.parse(handle.uri.toString()), handle.uri);
    }, timeout: t(10));
  });
}
