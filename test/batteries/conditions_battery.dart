import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:test/test.dart';

import '../harness/kit_time.dart';
import '../harness/timeouts.dart';

export 'package:cellar/testing.dart' show ConditionsStack;

/// Runs the conditional changes (`ifAbsent`, `ifMatch`) and the etags they
/// rest on (`ConditionsConformance`, in `lib/src/testing/`) as one test per
/// check, over a stack built by [create] for the bucket it is given.
///
/// [conditions] is what the stack must answer in `capabilities.conditions`:
/// the tests then are the cases of a stack that checks conditions, or the
/// refusal of every conditional call of a stack that cannot. Platform-blind,
/// so every runner calls it with the stacks it can build.
void runConditionsBattery(
  String label,
  ConditionsStack Function(String bucket) create, {
  required bool conditions,
}) {
  group('conditions — $label', () {
    test('the stack answers the capability it is expected to', () async {
      final built = create('one');
      try {
        expect(built.stack.capabilities.conditions, conditions);
      } finally {
        await (built.dispose ?? built.stack.dispose)();
      }
    });

    final expected = conditions ? supportedTag : refusedTag;
    for (final check in ConditionsConformance(
      // The checks that open a cellar give the stack this bucket.
      create: () => create(defaultBucketName),
      timeFactor: kitTimeFactor,
    ).checks) {
      if (tagOf(check) != expected) continue;
      final bound = check.timeout;
      test(check.name, () async {
        final (outcome, reason) = await check.runWithReason();
        if (outcome == CheckOutcome.notApplicable) {
          fail(
            'the stack answers its capability, so the check applies: $reason',
          );
        }
      }, timeout: t((bound.inSeconds / kitTimeFactor).ceil()));
    }

    Future<(Cellar, List<ConditionsStack>)> openTwo() async {
      final one = create('one');
      final two = create('two');
      final cellar = Cellar.withBackends({
        'one': one.stack,
        'two': two.stack,
      }, defaultBucket: 'one');
      await cellar.open();
      return (cellar, [one, two]);
    }

    Future<void> closeTwo(Cellar cellar, List<ConditionsStack> stacks) async {
      await cellar.dispose();
      for (final built in stacks) {
        await (built.dispose ?? built.stack.dispose)();
      }
    }

    test('copy and move with ifAbsent refuse an existing destination and leave '
        'both objects', () async {
      final (cellar, stacks) = await openTwo();
      try {
        await cellar.write('src', _cmBytes(1), bucket: 'one');
        await cellar.write('dst', _cmBytes(2), bucket: 'one');
        await cellar.write('dst', _cmBytes(4), bucket: 'two');
        if (!conditions) {
          await expectLater(
            cellar.copy('src', 'dst', ifAbsent: true),
            throwsA(isA<CapabilityMissingError>()),
          );
          await expectLater(
            cellar.copy(
              'src',
              'dst',
              bucket: 'one',
              toBucket: 'two',
              ifAbsent: true,
            ),
            throwsA(isA<CapabilityMissingError>()),
          );
          await expectLater(
            cellar.move('src', 'dst', ifAbsent: true),
            throwsA(isA<CapabilityMissingError>()),
          );
          await expectLater(
            cellar.move(
              'src',
              'dst',
              bucket: 'one',
              toBucket: 'two',
              ifAbsent: true,
            ),
            throwsA(isA<CapabilityMissingError>()),
          );
          expect(await cellar.read('dst', bucket: 'one'), [2]);
          expect(await cellar.read('dst', bucket: 'two'), [4]);
          expect(await cellar.read('src', bucket: 'one'), [1]);
          return;
        }
        for (final call in <Future<void> Function()>[
          () => cellar.copy('src', 'dst', ifAbsent: true),
          () => cellar.copy(
            'src',
            'dst',
            bucket: 'one',
            toBucket: 'two',
            ifAbsent: true,
          ),
          () => cellar.move('src', 'dst', ifAbsent: true),
          () => cellar.move(
            'src',
            'dst',
            bucket: 'one',
            toBucket: 'two',
            ifAbsent: true,
          ),
        ]) {
          await expectLater(
            call(),
            throwsA(
              isA<PreconditionFailedError>().having((e) => e.key, 'key', 'dst'),
            ),
          );
          expect(await cellar.read('dst', bucket: 'one'), [2]);
          expect(await cellar.read('dst', bucket: 'two'), [4]);
          expect(await cellar.read('src', bucket: 'one'), [1]);
        }
      } finally {
        await closeTwo(cellar, stacks);
      }
    }, timeout: t(40));

    test(
      'copy and move with ifAbsent land only when the destination is absent',
      () async {
        if (!conditions) return;
        final (cellar, stacks) = await openTwo();
        try {
          await cellar.write(
            'src',
            _cmBytes(1),
            bucket: 'one',
            contentType: 'c/t',
            metadata: {'m': '1'},
          );
          await cellar.copy('src', 'copy-same', ifAbsent: true);
          await cellar.copy(
            'src',
            'copy-across',
            bucket: 'one',
            toBucket: 'two',
            ifAbsent: true,
          );
          expect(await cellar.read('src', bucket: 'one'), [1]);
          for (final (key, bucket) in [
            ('copy-same', 'one'),
            ('copy-across', 'two'),
          ]) {
            expect(await cellar.read(key, bucket: bucket), [1]);
            final info = (await cellar.head(key, bucket: bucket))!;
            expect(info.contentType, 'c/t');
            expect(info.metadata, {'m': '1'});
          }

          await cellar.move('src', 'move-same', ifAbsent: true);
          expect(await cellar.exists('src', bucket: 'one'), isFalse);
          expect(await cellar.read('move-same', bucket: 'one'), [1]);
          final moved = (await cellar.head('move-same', bucket: 'one'))!;
          expect(moved.contentType, 'c/t');
          expect(moved.metadata, {'m': '1'});

          await cellar.write('src', _cmBytes(5), bucket: 'one');
          await cellar.move(
            'src',
            'move-across',
            bucket: 'one',
            toBucket: 'two',
            ifAbsent: true,
          );
          expect(await cellar.exists('src', bucket: 'one'), isFalse);
          expect(await cellar.read('move-across', bucket: 'two'), [5]);
        } finally {
          await closeTwo(cellar, stacks);
        }
      },
      timeout: t(40),
    );

    test('copy and move with ifAbsent refuse a destination that appears before '
        'the commit', () async {
      if (!conditions) return;
      for (final across in [false, true]) {
        final one = create('one');
        final two = create('two');
        final wrapped = _DestinationAppearsBackend(
          (across ? two : one).stack,
          _cmBytes(9),
        );
        final cellar = Cellar.withBackends({
          'one': across ? one.stack : wrapped,
          'two': across ? wrapped : two.stack,
        }, defaultBucket: 'one');
        await cellar.open();
        try {
          await cellar.write('src', _cmBytes(1), bucket: 'one');
          final dest = across ? 'two' : 'one';
          for (final move in [false, true]) {
            final key = move ? 'move-dst' : 'copy-dst';
            final toBucket = across ? 'two' : null;
            final call = move
                ? cellar.move(
                    'src',
                    key,
                    bucket: 'one',
                    toBucket: toBucket,
                    ifAbsent: true,
                  )
                : cellar.copy(
                    'src',
                    key,
                    bucket: 'one',
                    toBucket: toBucket,
                    ifAbsent: true,
                  );
            wrapped.armed = key;
            await expectLater(
              call,
              throwsA(
                isA<PreconditionFailedError>().having((e) => e.key, 'key', key),
              ),
            );
            expect(await cellar.read(key, bucket: dest), [
              9,
            ], reason: 'the object that appeared stands');
            expect(await cellar.read('src', bucket: 'one'), [1]);
          }
        } finally {
          await cellar.dispose();
          await (one.dispose ?? one.stack.dispose)();
          await (two.dispose ?? two.stack.dispose)();
        }
      }
    }, timeout: t(40));
  });
}

Uint8List _cmBytes(int v) => Uint8List.fromList([v]);

/// Writes its bytes into the destination key just before the conditional write
/// of that key reaches the inner stack: the destination appears between the
/// check and the commit.
class _DestinationAppearsBackend extends ForwardingBackend {
  _DestinationAppearsBackend(super.inner, this._bytes);

  final Uint8List _bytes;
  String? armed;

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (options.ifAbsent && armed == key) {
      armed = null;
      await inner.write(key, _bytes, const WriteOptions(metadata: {'w': 'm'}));
    }
    return super.writeStream(key, byteStream, options);
  }
}
