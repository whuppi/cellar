import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../conformance/broken_backends.dart';
import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// Each promise of the conformance kit has a backend that breaks it, and the
/// kit's checks catch it by name.
///
/// [_table] maps each fault to the checks that name the promise it breaks. A
/// test runs every kit against each fault and asserts that each of those
/// checks fails. The control, [Fault.none], must pass every check.
///
/// Every check of the kit is in [_table], or in [_fixtures], a check that
/// asserts the test's own data, not a promise.
void runBrokenFakesBattery() {
  group('broken fakes: the kit catches each promise it names', () {
    test('a backend that never answers a delete fails each check that waits '
        'on it, naming it, and every check gets a fresh backend', () async {
      var made = 0;
      final report = await StorageBackendConformance(
        create: (_) {
          made++;
          return BrokenBackend(InMemoryBackend(), Fault.hangsForever);
        },
        checkTimeout: const Duration(milliseconds: 300),
      ).run();

      expect(report.total, greaterThan(0));
      final stuck = [
        for (final check in report.failures)
          if (check.detail?.contains('did not finish within 300 ms') ?? false)
            check.name,
      ];
      expect(
        stuck,
        contains('missing key delete of a missing key is a no-op'),
        reason: 'a check that waits on the delete must fail at its bound',
      );
      expect(
        made,
        report.total,
        reason: 'each check ran over a backend of its own',
      );
    }, timeout: t(30));

    test('every check of every kit is in a table, a hole or a fixture', () {
      final named = {for (final row in _table.values) ...row};
      final every = _allChecks();
      expect(named.difference(every), isEmpty, reason: 'a name the kit lacks');
      expect(
        every.difference(named).difference(_fixtures),
        isEmpty,
        reason: 'a check no list names',
      );
    });

    test('the control passes every check', () async {
      final failures = await _failuresOf(Fault.none);
      expect(failures, isEmpty);
    }, timeout: t(30));

    for (final entry in _table.entries) {
      test('${entry.key.name} fails its checks by name', () async {
        final failures = await _failuresOf(entry.key);
        expect(
          failures,
          containsAll(entry.value),
          reason: 'the fault did not fail a check it names',
        );
      }, timeout: t(30));
    }
  });
}

/// Every name of the four kits, as the kits report it.
Set<String> _allChecks() {
  final names = <String>{};
  for (final check in StorageBackendConformance(
    create: (_) => InMemoryBackend(),
  ).checks) {
    names.add(check.name);
  }
  for (final check in IdentityConformance(
    create: (_) => InMemoryBackend(),
  ).checks) {
    names.add(check.name);
  }
  for (final check in ConditionsConformance(
    create: (_) =>
        ConditionsStack(backend: InMemoryBackend(), files: null, dispose: null),
  ).checks) {
    names.add(check.name);
  }
  for (final check in SameKeyConformance(
    create: (_) => SameKeyStack(
      backend: InMemoryBackend(),
      checkResidue: null,
      dispose: null,
    ),
    serializesStreams: false,
    reportsProgress: false,
  ).checks) {
    names.add(check.name);
  }
  for (final check in KeyLocksConformance(
    create: (_) => KeyLocksStack(
      backend: InMemoryBackend(),
      openSecond: () async => InMemoryBackend(),
    ),
  ).checks) {
    names.add(check.name);
  }
  return names;
}

/// The names of the checks that fail under [fault], in any kit.
Future<Set<String>> _failuresOf(Fault fault) async {
  final failures = <String>{};
  Future<void> collect(Future<ConformanceReport> report) async {
    for (final result in (await report).failures) {
      failures.add(result.name);
    }
  }

  await collect(
    StorageBackendConformance(
      create: (_) => BrokenBackend(InMemoryBackend(), fault),
      damageObject: (backend, key) =>
          (backend as BrokenBackend).damageObject(key),
    ).run(),
  );
  await collect(
    IdentityConformance(create: (_) => BrokenBackend(InMemoryBackend(), fault))
        .run(),
  );
  await collect(
    ConditionsConformance(
      create: (_) => ConditionsStack(
        backend: BrokenBackend(InMemoryBackend(), fault),
        files: null,
        dispose: null,
      ),
    ).run(),
  );
  await collect(
    ConditionsConformance(
      create: (_) => ConditionsStack(
        backend: BrokenBackend(InMemoryBackend(conditions: false), fault),
        files: null,
        dispose: null,
      ),
    ).run(),
  );
  await collect(
    SameKeyConformance(
      create: (_) => SameKeyStack(
        backend: BrokenBackend(InMemoryBackend(), fault),
        checkResidue: null,
        dispose: null,
      ),
      serializesStreams: false,
      reportsProgress: false,
    ).run(),
  );
  await collect(
    KeyLocksConformance(
      create: (_) {
        final memory = InMemoryBackend();
        return KeyLocksStack(
          backend: BrokenBackend(memory, fault),
          openSecond: () async => BrokenBackend(memory, fault),
        );
      },
    ).run(),
  );
  return failures;
}

const _k = 'a key is never both an object and a folder of objects';

/// The checks each fault must fail, by the name the kit gives them.
///
/// A fault that fails a check its name does not cover is listed too: the
/// deleteKeepsGhost folder checks write a key below an object they have just
/// deleted, the promise of its last lines, so that fault breaks them.
// The groups and names the kit gives its letter-case and name checks.
const _caseA = 'keys that differ only in letter case: aA, aa, AA';
const _caseB =
    'keys that differ only in letter case: Photos/x, photos/y, photos/X';
const _markerName = "a name that is the marker of another object's metadata";
const _markerGroup = 'names a file system treats specially: $_markerName';
const _deviceGroup =
    'names a file system treats specially: device and reserved names';
const _longName = 'a segment of 300 characters';
const _longGroup = 'names a file system treats specially: $_longName';

final Map<Fault, Set<String>> _table = {
  Fault.foldsCase: {
    '$_caseA each of aA, aa, AA keeps its own bytes, content type, metadata and size',
    '$_caseA a prefix lists only the keys of its own letter case, aA, aa, AA',
    '$_caseA deleting aa leaves its twins whole, aA, aa, AA',
    '$_caseA a copy beside Aa leaves aA, aa, AA whole',
    '$_caseA a move beside Aa leaves the destination whole and no source, aA, aa, AA',
    '$_caseA deletePrefix of aa removes aa and nothing else, aA, aa, AA',
    '$_caseB each of Photos/x, photos/y, photos/X keeps its own bytes, content type, metadata and size',
    '$_caseB a prefix lists only the keys of its own letter case, Photos/x, photos/y, photos/X',
    '$_caseB deleting photos/y leaves its twins whole, Photos/x, photos/y, photos/X',
    '$_caseB a copy beside Photos/y leaves Photos/x, photos/y, photos/X whole',
    '$_caseB a move beside Photos/Y leaves the destination whole and no source, Photos/x, photos/y, photos/X',
    '$_caseB deletePrefix of photos/ removes photos/y, photos/X and nothing else, Photos/x, photos/y, photos/X',
    '$_markerGroup a prefix lists its keys once, and no other, $_markerName',
  },
  Fault.takesNamesAsFiles: {
    '$_markerGroup each key keeps its own bytes, content type, metadata and size, $_markerName',
    '$_markerGroup a delete of one key leaves the rest whole, $_markerName',
    '$_deviceGroup each key keeps its own bytes, content type, metadata and size, device and reserved names',
    '$_deviceGroup a prefix lists its keys once, and no other, device and reserved names',
    '$_deviceGroup a delete of one key leaves the rest whole, device and reserved names',
    '$_longGroup each key keeps its own bytes, content type, metadata and size, $_longName',
    '$_longGroup a prefix lists its keys once, and no other, $_longName',
    '$_longGroup a delete of one key leaves the rest whole, $_longName',
  },
  Fault.flipsBytes: {
    'round-trip write then read returns the same bytes',
    'round-trip writeStream then readStream returns the same bytes',
    'round-trip a stream that fills one buffer again for each chunk stores the bytes each chunk had',
    'round-trip multi-chunk object round-trips (200 KiB)',
    'round-trip overwrite replaces the prior content',
  },
  Fault.emptyReadsOneByte: {'round-trip empty object round-trips'},
  Fault.rangeSkipsStart: {
    'readRange reads the tail',
    'readRange reads a mid-object slice crossing a chunk boundary',
  },
  Fault.rangeZeroShifted: {'readRange reads from the start'},
  Fault.rangeNoClamp: {
    'readRange an over-length read clamps to the available bytes',
  },
  Fault.rangeReadTears: {
    'reads a read and a range read issued before an overwrite completes give one whole object',
  },
  Fault.rangePastEndAnswers: {
    'readRange a start at or past the end answers no bytes',
  },
  Fault.capabilitiesRebuilt: {'capabilities is the same object on every read'},
  Fault.missingReadsEmpty: {
    'missing key read throws ObjectNotFoundError',
    'missing key readStream throws ObjectNotFoundError',
    'missing key readRange throws ObjectNotFoundError',
  },
  Fault.headOfMissingIsEmpty: {'missing key head returns null'},
  Fault.existsAlwaysTrue: {
    'missing key exists returns false',
    'metadata exists is true after write, false after delete',
    'move through a scope a missing key onto itself throws ObjectNotFoundError',
  },
  Fault.existsDeletes: {
    'move through a scope onto its own key leaves the object whole',
  },
  Fault.deleteMissingThrows: {'missing key delete of a missing key is a no-op'},
  Fault.dropsMetadata: {
    'metadata head reports every non-null contract field',
    'metadata contentType + metadata round-trip through list',
  },
  Fault.replaceMetadataMerges: {
    'replaceMetadata replaces contentType + metadata and leaves bytes intact',
  },
  Fault.replaceMetadataRewritesTime: {
    'replaceMetadata does not move lastModified: age is the age of the bytes',
  },
  Fault.replaceMetadataCreatesMissing: {
    'replaceMetadata a missing key throws ObjectNotFoundError and creates nothing',
  },
  Fault.listDuplicates: {
    'listPage a walk with limit 1 returns every key exactly once',
    'listPage a walk with limit 4 returns every key exactly once',
  },
  Fault.listDropsLast: {
    'list and deletePrefix list returns exactly the objects under a prefix',
    'listPage a walk with limit 4 returns every key exactly once',
    'listPage a walk with limit 7 returns every key exactly once',
    'listPage a walk with limit 100 returns every key exactly once',
  },
  Fault.prefixNeedsSlash: {
    'raw string-prefix contract bare prefix matches every raw-prefixed key',
  },
  Fault.prefixIgnoresSlash: {
    'raw string-prefix contract slash-terminated prefix scopes to the pseudo-directory',
  },
  Fault.prefixIgnored: {
    'raw string-prefix contract bare prefix matches every raw-prefixed key',
    'raw string-prefix contract slash-terminated prefix scopes to the pseudo-directory',
  },
  Fault.emptyPrefixEmpty: {
    'raw string-prefix contract empty prefix lists everything',
  },
  Fault.deletePrefixExact: {
    'list and deletePrefix deletePrefix removes the whole subtree, nothing else',
    'raw string-prefix contract slash-terminated deletePrefix removes only the subtree',
  },
  Fault.deletePrefixSiblings: {
    'raw string-prefix contract slash-terminated deletePrefix removes only the subtree',
  },
  Fault.deletePrefixNeedsSlash: {
    'raw string-prefix contract bare deletePrefix removes every raw match, nothing else',
  },
  Fault.copyMoves: {
    'copy copies bytes + metadata; the source survives',
    'copy onto its own key leaves the object whole',
  },
  Fault.copyMissingSilent: {
    'copy a missing source throws ObjectNotFoundError with the source key',
  },
  Fault.copyMissingCreatesEmpty: {
    'copy a missing source leaves the destination as it was',
    'copy a missing source creates no destination',
  },
  Fault.keyRuleOff: {
    '$_k write refuses a key below an object, naming both',
    '$_k writeStream refuses a key below an object, naming both',
    '$_k copy refuses a key below an object, naming both',
    '$_k a refused write leaves the objects as they were',
  },
  Fault.refusesSiblings: {
    '$_k write accepts siblings',
    '$_k writeStream accepts siblings',
    '$_k copy accepts siblings',
  },
  Fault.overwriteRefused: {
    '$_k write an overwrite is never a conflict',
    '$_k writeStream an overwrite is never a conflict',
    '$_k copy an overwrite is never a conflict',
  },
  Fault.deleteKeepsGhost: {
    '$_k write accepts the key below an object once it is deleted',
    '$_k writeStream accepts the key below an object once it is deleted',
    '$_k copy accepts the key below an object once it is deleted',
    '$_k write accepts the key of a folder, and the key below an object, once the object is deleted',
    '$_k writeStream accepts the key of a folder, and the key below an object, once the object is deleted',
    '$_k copy accepts the key of a folder, and the key below an object, once the object is deleted',
  },
  Fault.conflictNamesKey: {
    '$_k write refuses a key below an object, naming both',
    '$_k write refuses the key of a folder of objects, naming both',
    '$_k write names an object far below the key',
    '$_k write names the nearest ancestor that is an object',
    '$_k writeStream refuses a key below an object, naming both',
    '$_k writeStream refuses the key of a folder of objects, naming both',
    '$_k writeStream names an object far below the key',
    '$_k writeStream names the nearest ancestor that is an object',
    '$_k copy refuses a key below an object, naming both',
    '$_k copy refuses the key of a folder of objects, naming both',
    '$_k copy names an object far below the key',
    '$_k copy names the nearest ancestor that is an object',
  },
  Fault.streamKeepsBuffer: {
    'round-trip a stream that fills one buffer again for each chunk stores the bytes each chunk had',
  },
  Fault.failedStreamKeepsPartial: {
    'failed writeStream leaves the previous object fully intact',
    'failed writeStream leaves no readable object on a failed first write',
  },
  Fault.sharedWriteSlot: {
    'concurrent and cancelled operations parallel writes to distinct keys all land intact',
  },
  Fault.cancelReadDeletes: {
    'concurrent and cancelled operations cancelling a readStream mid-flight corrupts nothing',
  },
  Fault.readTears: {
    'reads a read that has started finishes on the object it started on when the key is overwritten',
    'reads a read that has started finishes on the object it started on when the key is deleted',
  },
  Fault.readMissingChunk: {
    'reads a read that has started never meets a missing chunk when a prefix that covers the key is deleted',
    'reads a read that has started finishes on the object it started on when the key is overwritten',
    'reads a read that has started finishes on the object it started on when the key is deleted',
  },
  Fault.overwriteTears: {
    'writes a streamed write that commits last wins whole over a buffered one',
    'writes a streamed write that commits last wins whole over a streamed one',
    'writes eight buffered writes started together leave one writer whole',
    'writes three writers in turn leave the one that commits last',
  },
  Fault.damagedEndsListing: {
    'a damaged object keeps its entry in a listing, with no info, beside the others',
  },
  Fault.damagedKeptByDelete: {'a damaged object is removed by a delete'},
  Fault.damagedKeptByPrefixDelete: {
    'a damaged object is removed by a prefix delete, and by a clear',
  },
  Fault.damagedRefusesWrite: {
    'a damaged object is replaced by a write with no condition',
    'a damaged object is replaced by a writeStream with no condition',
  },
  Fault.damagedReadsAsAbsent: {
    'a damaged object is left as it is by a call with a condition',
  },
  Fault.damagedRefusesTransfer: {
    'a damaged object is replaced by a copy and by a move onto it',
  },
  Fault.damagedCopiedAsEmpty: {
    'a damaged object is no source of a copy or a move, which fail and change nothing',
  },
  Fault.encryptionAskedStoredPlain: {
    'a write that asks for encryption is never stored plain write',
    'a write that asks for encryption is never stored plain writeStream',
  },
  Fault.overwriteKeepsContentType: {
    'writes a streamed write that commits last wins whole over a buffered one',
    'writes a streamed write that commits last wins whole over a streamed one',
    'writes the streamed write that commits last wins when the later start commits later',
    'writes three writers in turn leave the one that commits last',
    'reads a read that has started finishes on the object it started on when the key is overwritten',
  },
  Fault.fillSplitByDelete: {
    'deletes while a write is filling a delete that completes while a write fills leaves the write whole',
    'deletes while a write is filling a prefix delete that completes while a write fills leaves no object or a whole one',
  },
  Fault.moveKeepsSource: {
    'the mover capability leaves no object at the source',
    'move through a scope to another key leaves the destination and no source',
  },
  Fault.moveOntoItselfRemoves: {
    'the mover capability onto its own key leaves the object as it is',
  },
  Fault.moveLosesTime: {
    'the mover capability keeps the time the object was written',
  },
  Fault.moveDropsMetadata: {
    'the mover capability moves the bytes, the content type and the metadata',
  },
  Fault.moveKeepsDestinationMetadata: {
    'the mover capability replaces a destination, and its content type and metadata with it',
    'the mover capability gives a destination with metadata the none of a source with none',
  },
  Fault.moveMissingSilent: {
    'the mover capability a missing key onto itself throws ObjectNotFoundError naming it, and stores nothing',
    'the mover capability a missing source throws ObjectNotFoundError naming it, and the destination stays as it was',
    'move through a scope a missing source throws ObjectNotFoundError',
  },
  Fault.moveIgnoresKeyRule: {
    'the mover capability a destination below an object is a KeyConflictError, and the source stays whole',
    'the mover capability a destination that is the folder of an object is a KeyConflictError, and the source stays whole',
    'the mover capability a destination below the source is a KeyConflictError, and the source stays whole',
    'the mover capability a destination that is the folder of the source is a KeyConflictError, and the source stays whole',
  },
  Fault.missingKeyHandle: {
    'materialize a missing key throws ObjectNotFoundError',
    'materialize materializeStream hands out a handle that no object operation sees, and stores nothing under its key',
  },
  Fault.narrowStreamRefused: {
    'round-trip writeStream takes a stream of a narrower type, a Stream<Uint8List>',
  },
  Fault.narrowHandleRefused: {
    'materialize materializeStream takes a stream of a narrower type, a Stream<Uint8List>',
  },
  Fault.disposeTwice: {'dispose is idempotent'},
  Fault.disposeReadsLive: {
    'dispose every operation throws StateError afterwards',
  },
  Fault.disposeWalksLive: {
    'dispose every operation throws StateError afterwards',
  },
  Fault.ignoresIfAbsent: {
    'ifAbsent fails on a held key and changes nothing',
    'Cellar announces nothing for a failed condition, one event for a passed one',
  },
  Fault.ifAbsentRefusesEmpty: {'ifAbsent writes to an empty key'},
  Fault.ignoresIfMatchOnWrite: {
    'ifMatch on write fails on an older etag and on a made-up one',
  },
  Fault.ifMatchPassesOnEmpty: {
    'ifMatch on write fails on an empty key with no actual etag',
  },
  Fault.ifMatchRefusesMatch: {'ifMatch on write writes over the etag it names'},
  Fault.ignoresIfMatchOnDelete: {
    'ifMatch on delete fails on an older etag and on a made-up one',
    'ifMatch on delete fails on an empty key, where a plain delete is a no-op',
  },
  Fault.deleteRefusesMatch: {'ifMatch on delete deletes the etag it names'},
  Fault.ignoresIfMatchOnReplaceMetadata: {
    'ifMatch on replaceMetadata fails on an older etag and on a made-up one',
    'ifMatch on replaceMetadata fails on an empty key, never as a missing object',
  },
  Fault.replaceMetadataRefusesMatch: {
    'ifMatch on replaceMetadata changes the etag it names',
  },
  Fault.conditionErrorKeyWrong: {
    'a failed condition names the key the caller used through a scope with a prefix',
  },
  Fault.failedConditionStillWrites: {
    'a failed condition leaves the files of the store as they were',
  },
  Fault.etagFromBytes: {
    'the etag changes with the same bytes written again',
    'the etag changes with a metadata change',
    'the etag changes with a content type change',
    'the etag differs across a delete and a write of the same bytes',
    'no etag repeats for two states of a key over a generated run of writes, metadata changes, moves and deletes',
  },
  Fault.etagByLength: {
    'an etag is compared for equality: its own copy meets its condition, and the text with one character changed does not',
  },
  Fault.etagConstant: {'the etag changes with other bytes'},
  Fault.etagUnstable: {
    'the etag is there, and equal for two reads with nothing between',
  },
  Fault.moveReusesEtag: {
    'a move gives the destination an etag no state of its key had',
  },
  Fault.refusedAcceptsConditions: {
    'refuses every conditional call and changes nothing',
    'refuses a conditional Cellar write without announcing it',
    'refuses a conditional call of a scope, naming the caller\'s key',
  },
  Fault.refusedHasEtag: {'has no etag'},
  Fault.listEmptyCursor: {
    'listPage an empty bucket gives no entries and no cursor',
  },
  Fault.listInfoAlways: {
    'listPage a page carries no information unless asked for it',
  },
  Fault.listInfoWrong: {
    'listPage with information, each entry is what head answers',
  },
  Fault.listEtagWrong: {
    'the etag is equal between head and the entry list returns',
  },
  Fault.entryStoredBytesWrong: {
    'listPage an entry agrees with head for the same object',
  },
  Fault.withInfoDropsEntry: {
    'listPage the walk is the same with information and without it',
  },
  Fault.listLimitZero: {'listPage a limit below one is an ArgumentError'},
  Fault.listBadCursor: {
    'listPage a cursor the backend cannot read is an ArgumentError',
  },
  Fault.listDeletedCursor: {
    'listPage a key deleted between two pages breaks no walk',
  },
  Fault.volumeInListing: {
    'listPage a volume is in no listing and no page where the stack hosts one',
  },
  Fault.smallPagesIgnorePrefix: {
    'listPage a prefix narrows a walk to the keys list returns',
  },
  Fault.earlierStreamOverwritesLater: {
    'writes the streamed write that commits last wins when the later start commits later',
  },
  Fault.keyLockReentrant: {
    'two exclusive takes in one instance: the second is refused',
  },
  Fault.keyLockSharedAsExclusive: {'shared holds of one key run together'},
  Fault.keyLockOneSpace: {
    'the change space and the pins space of one key never meet',
  },
  Fault.keyLockReleaseThrowsSecond: {
    'a release twice does nothing, and a dispose releases no hold',
  },
  Fault.keyLockDisposeReleases: {
    'a release twice does nothing, and a dispose releases no hold',
  },
  Fault.keyLockWaitIgnoresRelease: {
    'a take that waits is granted once the other instance releases',
  },
  Fault.keyLockNoExclusion: {
    'a shared and an exclusive hold of one key exclude each other across instances',
  },
  Fault.keyLockBlocksWrite: {
    'a holder may call the backend on the key it holds',
  },
};

/// Checks that assert the test's own data, not a promise of the backend: the
/// fixture of the listing checks is a constant of the suite, and no fault can
/// change it.
const Set<String> _fixtures = {
  'listPage the fixture holds 25 keys in three folder depths',
};
