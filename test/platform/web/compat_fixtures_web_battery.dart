// Browser only: today's code opens every IndexedDB store the release's web code
// wrote. Each committed dump (test/fixtures/compat/v1.0.0/web*) is loaded with plain
// IndexedDB calls, and then opened by today's backend: the objects must equal the
// dump the release's answers agree with, and the operations after the release's
// must agree with the model. A raw store is read record by record. Invoked ONLY by
// the web suite.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/fixture_plan.dart';
import '../../../tool/compat/core/fixture_stacks.dart';
import '../../../tool/compat/core/idb_dump.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/core/web_encrypted_plan.dart';
import '../../../tool/compat/known_defects_of.dart';
import '../../../tool/compat/web/idb_io.dart';
import '../../harness/timeouts.dart';

const String _fixtureRoot = 'test/fixtures/compat';

/// One request to the VM side over the hybrid channel, and its reply.
Future<dynamic> _ask(
  dynamic channel,
  StreamIterator<Object?> replies,
  Map<String, Object?> request,
) async {
  channel.sink.add(request);
  await replies.moveNext();
  return replies.current! as Map<Object?, Object?>;
}

/// Today's cellar over [backend], the store of a web stack, as the release's
/// stack is layered: the encryption over the chunk layer when the stack is
/// encrypted. The caller disposes [backend].
Cellar _todayCellar(String stack, StorageBackend backend) =>
    Cellar.withBackends(
      {'default': backend},
      defaultBucket: 'default',
      encryption: stack == 'webEncrypted' ? compatEncryptionV2() : null,
    );

/// Checks one committed run of [stack] under [seed], written by [tag].
Future<void> _checkRun(String tag, String stack, int seed) async {
  final base = '$_fixtureRoot/$tag/$stack/seed_$seed';
  final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
  final replies = StreamIterator<Object?>(channel.stream);
  try {
    final text = await _ask(channel, replies, {
      'op': 'text',
      'path': '$base.json',
    });
    final record = jsonDecode(text['text'] as String) as Map<String, Object?>;
    final loaded = await _ask(channel, replies, {
      'op': 'load',
      'path': '$base.idb.json.gz',
    });
    final document = Uint8List.fromList(
      base64.decode(loaded['bytes']! as String),
    );
    final names = [
      for (final database in decodeIdbDump(utf8.decode(document)))
        database.name,
    ];
    await loadDatabases(document);
    try {
      if (stack == 'webRaw') {
        final backend = IndexedDbBackend(databaseName: names.single);
        try {
          for (final object in record['objects']! as List<Object?>) {
            final fact = object! as Map<String, Object?>;
            final key = fact['key']! as String;
            final size = fact['size']! as int;
            final salt = fact['salt']! as int;
            final expected = bodyOf(size, salt);
            expect(
              await backend.read(key),
              expected,
              reason: '$stack/$seed: the raw record $key reads differently',
            );
            final info = await backend.head(key);
            expect(info?.contentType, fact['contentType'], reason: key);
            expect(info?.metadata, fact['metadata'], reason: key);
          }
        } finally {
          await backend.dispose();
        }
        return;
      }
      final webStack = stack.startsWith('web');
      final model = ModelStore(
        defects: knownDefectsOf(tag, stack),
        existingKeyOverwrites: webStack,
      );
      // The release's ops, then the ops today continues with: the encrypted runs
      // are planned, and their continuation is drawn under the same body limit.
      final encrypted = stack == 'webEncrypted';
      final released = encrypted
          ? webEncryptedPlan(seed)
          : generateOps(
              seed,
              fixtureReleaseOps,
              mix: opMixOf(compatTags[tag]!.api, stack, seed),
            );
      final ops = encrypted
          ? [...released, ...generateOps(100 + seed, 30, mix: webEncryptedMix)]
          : generateOps(
              seed,
              fixtureTotalOps,
              mix: opMixOf(compatTags[tag]!.api, stack, seed),
            );
      for (final op in released) {
        model.apply(op);
      }
      expect(
        StoreDump.ofModel(model),
        record['dump'],
        reason: '$stack/$seed: the committed dump differs from its own model',
      );
      final backend = IndexedDbBackend(databaseName: names.single);
      final cellar = _todayCellar(stack, backend);
      await cellar.open();
      final today = CellarCompatStore(cellar);
      try {
        final todayModel = ModelStore.continuing(
          model,
          existingKeyOverwrites: webStack,
        );
        expect(
          await StoreDump.of(today),
          StoreDump.ofModel(todayModel),
          reason: '$stack/$seed: today opens a different dump',
        );
        for (var i = released.length; i < ops.length; i++) {
          final expected = todayModel.apply(ops[i]);
          final actual = await runOne(today, ops[i]);
          expect(
            expected.matches(actual),
            isTrue,
            reason:
                '$stack/$seed, op $i (${ops[i].describe()}): expected '
                '${expected.text}, today answered ${actual.text}',
          );
        }
        expect(
          await StoreDump.of(today),
          StoreDump.ofModel(todayModel),
          reason: '$stack/$seed: the final dump differs',
        );
      } finally {
        await today.dispose();
        // The cellar leaves a backend it was given to the caller. One that is
        // open while its database is deleted looks for the database again, and
        // Safari on an iPhone (15.4, 26.2) keeps the name of a database such a
        // look did not find.
        await backend.dispose();
      }
    } finally {
      await deleteDatabases(names);
    }
  } finally {
    await replies.cancel();
  }
}

/// Runs the battery over every web fixture the generator wrote.
void registerCompatWebFixturesBattery() {
  group('today opens every IndexedDB store the release wrote', () {
    for (final tag in compatWebTagStacks.keys) {
      for (final stack in compatWebTagStacks[tag]!) {
        for (final seed in seedsOf(tag, stack)) {
          test(
            '$tag $stack/$seed: opened, equal to the model, and the next ops agree',
            () {
              return _checkRun(tag, stack, seed);
            },
            timeout: t(60),
          );
        }
      }
    }
  });
}
