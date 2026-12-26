import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// The identity of stored objects: an etag names one state of an object, and
/// it changes with every change of that state.
///
/// Three checks, for any backend: an etag never repeats for two states of a
/// key over a generated run of writes, metadata changes, moves and deletes; a
/// move gives its destination an etag no state of the key had; and an etag is
/// compared for equality only, so an etag's own copy meets its condition and
/// the same text with one character changed does not.
final class IdentityConformance {
  /// A suite over the backends [create] makes.
  const IdentityConformance({
    required this.create,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
  });

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// A fresh, empty backend for each check.
  ///
  /// Its argument is the name of the bucket the backend is built for: give it to
  /// an encryption layer, which binds every object to it. A stack with no
  /// encryption may ignore it.
  final FutureOr<StorageBackend> Function(String bucket) create;

  /// Every check, in order.
  List<ContractCheck> get checks => collectChecks(
    (suite) => identityChecks(suite, create),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('identity', checks);
}

/// Declares every check of the identity contract on [s].
void identityChecks(
  Suite s,
  FutureOr<StorageBackend> Function(String bucket) create,
) {
  late StorageBackend stack;

  s.setUp(() async {
    stack = await create(conformanceBucket);
  });

  s.tearDown(() => stack.dispose());

  s.check('no etag repeats for two states of a key over a generated run of '
      'writes, metadata changes, moves and deletes', () async {
    if (!stack.capabilities.conditions) {
      s.notApplicable('this backend checks no conditions');
    }
    final random = Random(73);
    final keys = ['k0', 'k1', 'k2', 'k3'];
    final stateOfEtag = <String, String>{};
    for (var step = 0; step < 300; step++) {
      final key = keys[random.nextInt(keys.length)];
      final other = keys[random.nextInt(keys.length)];
      final held = await stack.head(key);
      switch (random.nextInt(5)) {
        case 0:
          await stack.write(
            key,
            _bytes('s$step-${random.nextInt(4)}'),
            WriteOptions(metadata: {'m': '${random.nextInt(3)}'}),
          );
        case 1:
          if (held != null) {
            await stack.replaceMetadata(
              key,
              metadata: {'m': '${random.nextInt(3)}'},
            );
          }
        case 2:
          final mover = stack.capabilities.mover;
          if (held != null && mover != null && key != other) {
            await mover.move(key, other);
          }
        case 3:
          if (held != null) await stack.delete(key);
        default:
          await stack.write(key, _bytes('same'));
      }
      for (final k in keys) {
        final info = await stack.head(k);
        if (info == null) continue;
        final bytes = String.fromCharCodes(await stack.read(k));
        final state = '$bytes|${info.contentType}|${jsonEncode(info.metadata)}';
        final etag = info.etag!;
        expect(
          stateOfEtag.putIfAbsent(etag, () => state),
          state,
          reason: 'step $step: $k shows etag $etag for two states',
        );
      }
    }
  });

  s.check(
    'a move gives the destination an etag no state of its key had',
    () async {
      final mover = stack.capabilities.mover;
      if (mover == null) s.notApplicable('this backend moves no object');
      if (!stack.capabilities.conditions) {
        s.notApplicable('this backend checks no conditions');
      }
      await stack.write('a', _bytes('moved'), const WriteOptions());
      final before = (await stack.head('a'))!.etag!;
      await stack.write('b', _bytes('older'));
      final earlier = (await stack.head('b'))!.etag!;
      await mover.move('a', 'b');
      final landed = (await stack.head('b'))!.etag!;
      expect(landed, isNot(before));
      expect(landed, isNot(earlier));
    },
  );

  s.check('an etag is compared for equality: its own copy meets its condition, '
      'and the text with one character changed does not', () async {
    if (!stack.capabilities.conditions) {
      s.notApplicable('this backend checks no conditions');
    }
    await stack.write('k', _bytes('one'));
    final etag = (await stack.head('k'))!.etag!;
    final changed =
        '${etag.substring(0, etag.length - 1)}'
        '${etag.endsWith('0') ? '1' : '0'}';
    final error = await _failureOf(
      stack.write('k', _bytes('two'), WriteOptions(ifMatch: changed)),
    );
    expect(error is PreconditionFailedError, isTrue);
    expect(String.fromCharCodes(await stack.read('k')), 'one');
    await stack.write('k', _bytes('two'), WriteOptions(ifMatch: etag));
    expect(String.fromCharCodes(await stack.read('k')), 'two');
  });
}

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

Future<Object?> _failureOf(Future<void> call) async {
  try {
    await call;
    return null;
  } catch (error) {
    return error;
  }
}
