import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

import '../harness/in_memory_backend.dart';

/// One promise of the conformance kit, broken on purpose. Each value is
/// a backend that breaks exactly the promise named by its doc comment, and
/// keeps every other one. The table in `broken_fakes_battery.dart` says
/// which checks each value must fail.
enum Fault {
  /// Keeps every promise. The control: the kit must pass it.
  none,

  /// Reads return the first byte of a non-empty object flipped.
  flipsBytes,

  /// A ranged read that starts past zero begins one byte later.
  rangeSkipsStart,

  /// A ranged read longer than the object throws instead of clamping.
  rangeNoClamp,

  /// A range that starts at or past the end answers the object's last bytes
  /// instead of none.
  rangePastEndAnswers,

  /// The capabilities value is a new object on every read.
  capabilitiesRebuilt,

  /// A read of a missing key returns no bytes instead of throwing.
  missingReadsEmpty,

  /// A head of a missing key answers an empty object instead of null.
  headOfMissingIsEmpty,

  /// Exists answers true for every key.
  existsAlwaysTrue,

  /// A delete of a missing key throws instead of doing nothing.
  deleteMissingThrows,

  /// A write keeps no metadata, so head reports none.
  dropsMetadata,

  /// A metadata replace keeps the metadata the object had before.
  replaceMetadataMerges,

  /// A metadata replace writes the bytes again, so the time moves.
  replaceMetadataRewritesTime,

  /// A metadata replace of a missing key creates an empty object.
  replaceMetadataCreatesMissing,

  /// A listing page repeats its first entry.
  listDuplicates,

  /// A prefix matches only the keys under it with a slash, never the raw
  /// string prefix.
  prefixNeedsSlash,

  /// A delete of a prefix removes the key the prefix names and nothing
  /// under it.
  deletePrefixExact,

  /// A store that folds the letter case of every key: `aA` and `aa` are one
  /// object, and a listing answers the lower-case key.
  foldsCase,

  /// A store that takes each key as a Windows path: it drops one dot at the
  /// end of a segment (`end.` is `end`), keeps no object under a device name
  /// (`con`, `aux.txt`, `NUL`) or under the metadata name of another object
  /// (`x.META.JSON`), and refuses a segment over 255 bytes.
  takesNamesAsFiles,

  /// A delete of a slash-terminated prefix also removes what shares its name
  /// without the slash.
  deletePrefixSiblings,

  /// A copy also removes its source, so a copy onto its own key removes
  /// the object.
  copyMoves,

  /// A copy of a missing source returns without throwing.
  copyMissingSilent,

  /// A copy of a missing source writes an empty destination, then throws.
  copyMissingCreatesEmpty,

  /// A write, a stream write or a copy onto a key that conflicts with an
  /// object stores it anyway.
  keyRuleOff,

  /// `writeStream` keeps the caller's chunk without copying it.
  streamKeepsBuffer,

  /// A stream write that fails part-way stores the bytes it had read.
  failedStreamKeepsPartial,

  /// Writes share one slot, so two writes at once store the same bytes.
  sharedWriteSlot,

  /// Cancelling a read stream deletes the object it reads.
  cancelReadDeletes,

  /// A stream read that overlaps an overwrite or delete returns the first
  /// half of the old object and the second half of the new one.
  readTears,

  /// A move leaves the source in place.
  moveKeepsSource,

  /// A move removes the source's name last, so a move onto the object's own
  /// key removes the object.
  moveOntoItselfRemoves,

  /// A move writes the destination again, so its time moves.
  moveLosesTime,

  /// A move keeps no metadata or content type on the destination.
  moveDropsMetadata,

  /// A move onto an object keeps the destination's old metadata.
  moveKeepsDestinationMetadata,

  /// A move of a missing source returns without throwing.
  moveMissingSilent,

  /// A move that conflicts with the key rule stores the destination anyway.
  moveIgnoresKeyRule,

  /// A handle to a missing key is handed out instead of an error.
  missingKeyHandle,

  /// A streamed write binds its transformer to the stream's own type, so a
  /// stream of a narrower type fails.
  narrowStreamRefused,

  /// [narrowStreamRefused], in the maker of handles.
  narrowHandleRefused,

  /// A delete never completes: the backend never answers it.
  hangsForever,

  /// A second dispose throws.
  disposeTwice,

  /// A read after dispose still answers.
  disposeReadsLive,

  /// A walk after dispose still answers.
  disposeWalksLive,

  /// A listing over a damaged object fails.
  damagedEndsListing,

  /// A delete of a damaged object fails.
  damagedKeptByDelete,

  /// A prefix delete passes a damaged object by.
  damagedKeptByPrefixDelete,

  /// A write over a damaged object fails.
  damagedRefusesWrite,

  /// A conditional call over a damaged object goes on as if nothing were there.
  damagedReadsAsAbsent,

  /// A copy or a move onto a damaged object fails.
  damagedRefusesTransfer,

  /// A copy or a move of a damaged object leaves an empty destination.
  damagedCopiedAsEmpty,

  /// A write that asks for encryption is stored plain, with no error.
  encryptionAskedStoredPlain,

  /// A write ignores `ifAbsent`.
  ignoresIfAbsent,

  /// A write ignores `ifMatch`.
  ignoresIfMatchOnWrite,

  /// An `ifMatch` on a missing key passes.
  ifMatchPassesOnEmpty,

  /// A delete ignores `ifMatch`.
  ignoresIfMatchOnDelete,

  /// A metadata replace ignores `ifMatch`.
  ignoresIfMatchOnReplaceMetadata,

  /// An etag is a hash of the bytes only: the same bytes give the same etag
  /// whatever else changed.
  etagFromBytes,

  /// An `ifMatch` compares the length of the etag only.
  etagByLength,

  /// A stack that refuses conditions accepts them and ignores them.
  refusedAcceptsConditions,

  /// A stack that refuses conditions still answers an etag.
  refusedHasEtag,

  /// A listing of an empty bucket answers a cursor.
  listEmptyCursor,

  /// A listing without `withInfo` still answers information.
  listInfoAlways,

  /// A listing with `withInfo` answers a size one byte too large.
  listInfoWrong,

  /// A listing with a limit below one answers an empty page, not an error.
  listLimitZero,

  /// A listing with a cursor it cannot read starts again from the top.
  listBadCursor,

  /// A listing with a cursor whose key was deleted throws.
  listDeletedCursor,

  /// A listing drops its last entry.
  listDropsLast,

  /// A slash-terminated prefix matches what shares its name without the slash.
  prefixIgnoresSlash,

  /// A write refuses a key that shares its folder with an object.
  refusesSiblings,

  /// A write over an object is refused.
  overwriteRefused,

  /// A deleted object's key still refuses the keys below it.
  deleteKeepsGhost,

  /// A ranged read from the start begins one byte later.
  rangeZeroShifted,

  /// An empty object reads as one zero byte.
  emptyReadsOneByte,

  /// Every head answers a new etag.
  etagUnstable,

  /// A move gives the destination the etag it had before the move.
  moveReusesEtag,

  /// A conflict names the key refused, not the object in its way.
  conflictNamesKey,

  /// A write over an object keeps the old object's tail when it is longer.
  overwriteTears,

  /// A write over an object stores its bytes with the content type of the
  /// object it replaces.
  overwriteKeepsContentType,

  /// A write whose condition fails still stores its bytes, then throws.
  failedConditionStillWrites,

  /// A precondition failure names a key other than the one the caller used.
  conditionErrorKeyWrong,

  /// A write given both `ifAbsent` and `ifMatch` accepts them, dropping `ifAbsent`.
  acceptsBothConditions,

  /// A ranged read taken across an overwrite returns the new object's bytes.
  rangeReadTears,

  /// A write with `ifAbsent` to a missing key fails.
  ifAbsentRefusesEmpty,

  /// A write with an `ifMatch` that matches fails.
  ifMatchRefusesMatch,

  /// A delete with an `ifMatch` that matches fails.
  deleteRefusesMatch,

  /// A metadata replace with an `ifMatch` that matches fails.
  replaceMetadataRefusesMatch,

  /// A listing with information drops its last entry.
  withInfoDropsEntry,

  /// An entry reports one byte more than the object holds.
  entryStoredBytesWrong,

  /// A delete of a prefix spares the keys that share its text without a slash.
  deletePrefixNeedsSlash,

  /// A listing with the empty prefix lists nothing.
  emptyPrefixEmpty,

  /// Every etag is the same string.
  etagConstant,

  /// A listing's information carries an etag that head does not give.
  listEtagWrong,

  /// A listing ignores its prefix.
  prefixIgnored,

  /// A volume made by the host is an object in the listing.
  volumeInListing,

  /// A stream read that meets a deleted object after its first chunk fails
  /// with a missing chunk, not with the object's absence.
  readMissingChunk,

  /// A stream write that a delete overlaps stores only the first half of its bytes.
  fillSplitByDelete,

  /// An exists answer removes the object it asks about.
  existsDeletes,

  /// A listing with a small page ignores its prefix; a large page keeps it.
  smallPagesIgnorePrefix,

  /// A stream write that finishes after a later-started stream has started
  /// waits, and is applied after the later stream commits, so the earlier
  /// start overwrites the later one.
  earlierStreamOverwritesLater,

  /// A second exclusive take in the same instance is granted, as if the
  /// instance's own hold did not count.
  keyLockReentrant,

  /// A shared take is held exclusive.
  keyLockSharedAsExclusive,

  /// The change and pins spaces of a key are one lock.
  keyLockOneSpace,

  /// A second release of one hold throws.
  keyLockReleaseThrowsSecond,

  /// A dispose releases the holds its instance took.
  keyLockDisposeReleases,

  /// A take that waits answers null at once when the lock is held, and is
  /// never granted after the holder releases.
  keyLockWaitIgnoresRelease,

  /// A hold excludes no other instance.
  keyLockNoExclusion,

  /// A write of a key its instance holds in the change space fails.
  keyLockBlocksWrite,
}

/// An [InMemoryBackend] with one [Fault] wired in. Every promise it does not
/// break is the in-memory store's own.
final class BrokenBackend extends ForwardingBackend implements ObjectMover {
  /// Wraps [_memory] with [fault].
  BrokenBackend(this._memory, this.fault) : super(_memory);

  @override
  Future<void> move(String sourceKey, String destKey) {
    checkNotDisposed();
    return _FaultMover(
      this,
      _memory,
    ).move(_stored(sourceKey), _stored(destKey));
  }

  final InMemoryBackend _memory;

  /// The key [damageObject] damaged last, while its object stands so.
  String? _damagedKey;

  /// Damages the object at [key], for the kit's `damageObject`.
  void damageObject(String key) {
    _memory.damageObject(key);
    _damagedKey = key;
  }

  Future<bool> _isDamaged(String key) async {
    if (key != _damagedKey) return false;
    try {
      await _memory.head(key);
      return false;
    } on CorruptedObjectError {
      return true;
    }
  }

  Future<void> _refuseDamaged(String key) async {
    if (await _isDamaged(key)) throw CorruptedObjectError(key, cause: 'broken');
  }

  /// The promise this backend breaks.
  final Fault fault;

  bool _closed = false;

  Uint8List? _slot;
  Completer<void>? _slotGate;
  final _MutationTracker _mutations = _MutationTracker();

  final Map<String, String> _etagOf = {};

  final Set<String> _ghosts = {};

  int _fillsOpen = 0;

  int _streamSeq = 0;

  int _latestStarted = 0;

  final List<({int seq, String key, Uint8List bytes, WriteOptions options})>
  _deferred = [];

  bool _deletedDuringFill = false;

  int _ticks = 0;

  // ── helpers ──────────────────────────────────────────────────────────

  /// The key this store keeps for [key] under the two name faults: the
  /// lower-case key when it folds case, and each segment with one dot taken
  /// off its end when it takes names as Windows paths. Any other fault keeps
  /// the key.
  String _stored(String key) => switch (fault) {
    Fault.foldsCase => key.toLowerCase(),
    Fault.takesNamesAsFiles => [
      for (final segment in key.split('/')) _windowsSegment(segment),
    ].join('/'),
    _ => key,
  };

  static String _windowsSegment(String segment) {
    if (utf8.encode(segment).length > 255) {
      throw StateError('a segment of more than 255 bytes is refused');
    }
    return segment.endsWith('.')
        ? segment.substring(0, segment.length - 1)
        : segment;
  }

  static const Set<String> _deviceNames = {
    'con',
    'prn',
    'aux',
    'nul',
    'com1',
    'lpt1',
  };

  /// Whether the store under `takesNamesAsFiles` keeps nothing for [key]: a
  /// device name, or the metadata name of another object.
  bool _dropped(String key) {
    if (fault != Fault.takesNamesAsFiles) return false;
    if (key.toLowerCase().endsWith('.meta.json')) return true;
    return key
        .split('/')
        .any(
          (segment) =>
              _deviceNames.contains(segment.split('.').first.toLowerCase()),
        );
  }

  Future<bool> _conflicting(String key) async {
    try {
      _memory.requireFreeKey(key);
      return false;
    } on KeyConflictError {
      return true;
    }
  }

  /// Throws the precondition failure a length-only etag comparison gives.
  Future<void> _requireLength(String key, String? ifMatch) async {
    if (ifMatch == null) return;
    final actual = (await _memory.head(key))?.etag;
    if (actual == null || actual.length != ifMatch.length) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
    }
  }

  ObjectInfo _rebuild(
    ObjectInfo info, {
    int? size,
    Map<String, String>? metadata,
    String? etag,
    bool dropEtag = false,
  }) => ObjectInfo(
    key: info.key,
    size: size ?? info.size,
    storedBytes: size ?? info.storedBytes,
    lastModified: info.lastModified,
    encrypted: info.encrypted,
    contentType: info.contentType,
    metadata: metadata ?? info.metadata,
    etag: dropEtag ? null : (etag ?? info.etag),
    agedFrom: info.agedFrom,
  );

  String _bytesEtag(Uint8List bytes) {
    var hash = 0x811c9dc5;
    for (final byte in bytes) {
      hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
    }
    return 'h${bytes.length}-$hash';
  }

  Future<List<String>> _allKeys() async {
    final page = await _memory.listPage('', limit: 1 << 20);
    return [for (final entry in page.entries) entry.key];
  }

  /// Throws the precondition failure a condition gives, or returns when the
  /// object meets it, for the etag-of-bytes fault.
  Future<void> _requireEtag(String key, String? ifMatch) async {
    if (ifMatch == null) return;
    final actual = _etagOf[key];
    if (actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  // ── the StorageBackend contract ─────────────────────────────────────

  late final BackendCapabilities _offered = _capabilitiesOf();

  @override
  BackendCapabilities get capabilities =>
      fault == Fault.capabilitiesRebuilt ? _capabilitiesOf() : _offered;

  BackendCapabilities _capabilitiesOf() {
    final real = _memory.capabilities;
    final mover = real.mover;
    return BackendCapabilities(
      volumes: fault == Fault.volumeInListing ? _FaultVolumes(_memory) : null,
      mover: mover == null ? null : _FaultMover(this, mover),
      storedBytes: null,
      conditions: real.conditions,
      encryption: real.encryption,
      otherWriters: null,
      verifier: null,
      materializer: switch (fault) {
        Fault.missingKeyHandle => _FaultMaterializer(),
        Fault.narrowHandleRefused => _NarrowMaterializer(_memory),
        _ => null,
      },
      persistence: null,
      leftovers: null,
      ageStamps: null,
      clearer: null,
      keyLocks: _offersKeyLocks ? _keyLocks : null,
      storeAccess: null,
    );
  }

  /// Whether this backend offers key locks: the control and the key-lock
  /// faults do, every other fault offers none.
  bool get _offersKeyLocks =>
      fault == Fault.none || fault.name.startsWith('keyLock');

  late final _FaultKeyLocks _keyLocks = _FaultKeyLocks(
    this,
    _tableOf(_memory),
    fault,
  );

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    if (_dropped(key)) return;
    if (fault == Fault.keyLockBlocksWrite &&
        _tableOf(_memory).holds.any((hold) => hold.name == 'change $key')) {
      throw WriteError(key, cause: 'the key is held');
    }
    key = _stored(key);
    _mutations.begin();
    try {
      try {
        await _write(key, bytes, options);
      } on KeyConflictError catch (error, stack) {
        if (fault == Fault.conflictNamesKey) {
          throw KeyConflictError(key, conflictsWith: key);
        }
        Error.throwWithStackTrace(error, stack);
      } on PreconditionFailedError catch (error, stack) {
        if (fault == Fault.conditionErrorKeyWrong) {
          throw PreconditionFailedError(
            'wrong',
            expected: error.expected,
            actual: error.actual,
          );
        }
        Error.throwWithStackTrace(error, stack);
      }
    } finally {
      _mutations.end();
    }
  }

  Future<void> _write(String key, Uint8List bytes, WriteOptions options) async {
    if (fault == Fault.failedConditionStillWrites) {
      try {
        await _memory.write(key, bytes, options);
        return;
      } on PreconditionFailedError catch (error, stack) {
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
          ),
        );
        Error.throwWithStackTrace(error, stack);
      }
    }
    switch (fault) {
      case Fault.acceptsBothConditions:
        if (options.ifAbsent && options.ifMatch != null) {
          await _memory.write(
            key,
            bytes,
            WriteOptions(
              contentType: options.contentType,
              metadata: options.metadata,
              ifMatch: options.ifMatch,
            ),
          );
          return;
        }
        await _memory.write(key, bytes, options);
      case Fault.ifAbsentRefusesEmpty:
        if (options.ifAbsent && !await _memory.exists(key)) {
          throw PreconditionFailedError(key);
        }
        await _memory.write(key, bytes, options);
      case Fault.ifMatchRefusesMatch:
        final match = options.ifMatch;
        if (match != null && await _memory.exists(key)) {
          throw PreconditionFailedError(
            key,
            expected: match,
            actual: (await _memory.head(key))!.etag,
          );
        }
        await _memory.write(key, bytes, options);
      case Fault.overwriteTears:
        final old = await _memory.exists(key) ? await _memory.read(key) : null;
        final torn = old != null && old.length > bytes.length
            ? Uint8List.fromList([...bytes, ...old.sublist(bytes.length)])
            : bytes;
        await _memory.write(key, torn, options);
      case Fault.damagedRefusesWrite:
        await _refuseDamaged(key);
        await _memory.write(key, bytes, options);
      case Fault.damagedReadsAsAbsent:
        if (await _isDamaged(key)) await _memory.delete(key);
        await _memory.write(key, bytes, options);
      case Fault.encryptionAskedStoredPlain:
        await _memory.write(key, bytes, options.copyWith(encrypt: false));
      case Fault.overwriteKeepsContentType:
        final replaced = await _memory.head(key);
        await _memory.write(
          key,
          bytes,
          options.copyWith(contentType: replaced?.contentType),
        );
      case Fault.keyRuleOff:
        if (await _conflicting(key)) {
          _memory.plant(key, bytes);
          return;
        }
        await _memory.write(key, bytes, options);
      case Fault.overwriteRefused:
        if (await _memory.exists(key)) {
          throw KeyConflictError(key, conflictsWith: key);
        }
        await _memory.write(key, bytes, options);
      case Fault.refusesSiblings:
        final slash = key.lastIndexOf('/');
        if (slash > 0 && !await _memory.exists(key)) {
          final folder = '${key.substring(0, slash)}/';
          for (final sibling in await _allKeys()) {
            if (sibling.startsWith(folder)) {
              throw KeyConflictError(key, conflictsWith: sibling);
            }
          }
        }
        await _memory.write(key, bytes, options);
      case Fault.deleteKeepsGhost:
        for (final ghost in _ghosts) {
          if (key.startsWith('$ghost/')) {
            throw KeyConflictError(key, conflictsWith: ghost);
          }
        }
        await _memory.write(key, bytes, options);
      case Fault.ignoresIfAbsent:
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
            ifMatch: options.ifMatch,
          ),
        );
      case Fault.ignoresIfMatchOnWrite:
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
            ifAbsent: options.ifAbsent,
          ),
        );
      case Fault.ifMatchPassesOnEmpty:
        final ifMatch = options.ifMatch;
        final held = await _memory.exists(key);
        await _memory.write(
          key,
          bytes,
          held || ifMatch == null
              ? options
              : WriteOptions(
                  contentType: options.contentType,
                  metadata: options.metadata,
                ),
        );
      case Fault.etagFromBytes:
        if (options.ifAbsent && _etagOf.containsKey(key)) {
          throw PreconditionFailedError(key, actual: _etagOf[key]);
        }
        await _requireEtag(key, options.ifMatch);
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
          ),
        );
        _etagOf[key] = _bytesEtag(bytes);
      case Fault.sharedWriteSlot:
        _slot = bytes;
        final waiting = _slotGate;
        if (waiting == null) {
          final gate = _slotGate = Completer<void>();
          await Future.any([gate.future, eventLoopTurn()]);
          if (identical(_slotGate, gate)) _slotGate = null;
        } else {
          _slotGate = null;
          if (!waiting.isCompleted) waiting.complete();
        }
        await _memory.write(key, _slot!, options);
      case Fault.etagByLength:
        await _requireLength(key, options.ifMatch);
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
            ifAbsent: options.ifAbsent,
          ),
        );
      case Fault.refusedAcceptsConditions:
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            metadata: options.metadata,
          ),
        );
      case Fault.dropsMetadata:
        await _memory.write(
          key,
          bytes,
          WriteOptions(
            contentType: options.contentType,
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
          ),
        );
      default:
        await _memory.write(key, bytes, options);
    }
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    final got = BytesBuilder(copy: fault != Fault.streamKeepsBuffer);
    final seq = ++_streamSeq;
    _latestStarted = seq;
    _fillsOpen++;
    try {
      final source = fault == Fault.narrowStreamRefused
          ? _transformed(byteStream)
          : byteStream;
      await for (final chunk in source) {
        got.add(chunk);
      }
    } on Object catch (error, stack) {
      _fillsOpen--;
      if (fault == Fault.failedStreamKeepsPartial) {
        await write(key, got.takeBytes(), options);
      }
      Error.throwWithStackTrace(error, stack);
    }
    _fillsOpen--;
    var bytes = got.takeBytes();
    if (fault == Fault.fillSplitByDelete && _deletedDuringFill) {
      bytes = bytes.sublist(0, bytes.length ~/ 2);
    }
    if (_fillsOpen == 0) _deletedDuringFill = false;
    if (fault == Fault.earlierStreamOverwritesLater && _latestStarted > seq) {
      _deferred.add((seq: seq, key: key, bytes: bytes, options: options));
      return;
    }
    await write(key, bytes, options);
    if (fault == Fault.earlierStreamOverwritesLater) {
      final due = [
        for (final entry in _deferred)
          if (entry.seq < seq) entry,
      ]..sort((a, b) => a.seq.compareTo(b.seq));
      _deferred.removeWhere((entry) => entry.seq < seq);
      for (final entry in due) {
        await _memory.write(entry.key, entry.bytes, entry.options);
      }
    }
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    key = _stored(key);
    switch (fault) {
      case Fault.flipsBytes:
        yield await read(key);
      case Fault.missingReadsEmpty:
        if (await _memory.exists(key)) yield* _memory.readStream(key);
      case Fault.readMissingChunk:
        yield* _gatedRead(key, missingChunk: true);
      case Fault.readTears:
        yield* _gatedRead(key);
      case Fault.cancelReadDeletes:
        yield* _cancellableRead(key);
      default:
        yield* _memory.readStream(key);
    }
  }

  // A gate whose other end is a concurrent call lets a lone call go on after
  // one event-loop turn (`sharedWriteSlot` above and `_window` below). That
  // rests on a fact about the checks: concurrent calls enter synchronously
  // before that turn. If that ever stops holding, the fault stops showing and
  // `broken_fakes_battery` goes red loudly, never silently.

  /// Waits for a mutation that overlaps the read window: one already finished
  /// lets the read go on at once; one in flight is held until it ends; with
  /// none in flight the read waits for the next mutation or cancel, or one
  /// event-loop turn for a lone read.
  Future<void> _window(int startEpoch, {Completer<void>? cancel}) async {
    if (_mutations.epoch != startEpoch) return;
    if (_mutations.active > 0) {
      await _mutations.waitIdle(cancel);
      return;
    }
    await Future.any([
      _mutations.nextDone,
      eventLoopTurn(),
      if (cancel != null) cancel.future,
    ]);
  }

  Stream<List<int>> _gatedRead(String key, {bool missingChunk = false}) {
    late StreamController<List<int>> controller;
    final cancel = Completer<void>();
    Future<void> pump() async {
      try {
        final startEpoch = _mutations.epoch;
        final first = await _memory.read(key);
        final half = first.length ~/ 2;
        if (cancel.isCompleted || controller.isClosed) return;
        controller.add(first.sublist(0, half));
        await _window(startEpoch, cancel: cancel);
        if (cancel.isCompleted || controller.isClosed) return;
        if (missingChunk) {
          if (!await _memory.exists(key)) {
            throw StateError('a chunk of $key is missing');
          }
          final now = await _memory.read(key);
          if (cancel.isCompleted || controller.isClosed) return;
          controller.add(now.sublist(half));
        } else {
          final now = await _memory.read(key);
          if (cancel.isCompleted || controller.isClosed) return;
          controller.add(now.sublist(now.length < half ? now.length : half));
        }
        await controller.close();
      } on Object catch (error, trace) {
        if (!controller.isClosed) {
          controller.addError(error, trace);
          await controller.close();
        }
      }
    }

    controller = StreamController<List<int>>(
      onListen: () => unawaited(pump()),
      onCancel: () {
        if (!cancel.isCompleted) cancel.complete();
      },
    );
    return controller.stream;
  }

  Stream<List<int>> _cancellableRead(String key) {
    late StreamController<List<int>> controller;
    final cancel = Completer<void>();
    Future<void> pump() async {
      try {
        final startEpoch = _mutations.epoch;
        final bytes = await _memory.read(key);
        final half = bytes.length ~/ 2;
        if (cancel.isCompleted || controller.isClosed) return;
        controller.add(bytes.sublist(0, half));
        await _window(startEpoch, cancel: cancel);
        if (cancel.isCompleted || controller.isClosed) return;
        controller.add(bytes.sublist(half));
        await controller.close();
      } on Object catch (error, trace) {
        if (!controller.isClosed) {
          controller.addError(error, trace);
          await controller.close();
        }
      }
    }

    controller = StreamController<List<int>>(
      onListen: () => unawaited(pump()),
      onCancel: () {
        if (!cancel.isCompleted) cancel.complete();
        return _memory.delete(key);
      },
    );
    return controller.stream;
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      fault == Fault.disposeWalksLive
      ? _memory.walk(prefix, withInfo: withInfo)
      : super.walk(prefix, withInfo: withInfo);

  @override
  Future<Uint8List> read(String key) async {
    if (fault != Fault.disposeReadsLive) checkNotDisposed();
    key = _stored(key);
    switch (fault) {
      case Fault.flipsBytes:
        final bytes = Uint8List.fromList(await _memory.read(key));
        if (bytes.isNotEmpty) bytes[0] ^= 0xFF;
        return bytes;
      case Fault.missingReadsEmpty:
        if (!await _memory.exists(key)) return Uint8List(0);
        return _memory.read(key);
      case Fault.emptyReadsOneByte:
        final bytes = await _memory.read(key);
        return bytes.isEmpty ? Uint8List.fromList([0]) : bytes;
      default:
        return _memory.read(key);
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    key = _stored(key);
    switch (fault) {
      case Fault.rangePastEndAnswers:
        final whole = await _memory.read(key);
        if (start < whole.length) {
          return _memory.readRange(key, start: start, length: length);
        }
        final tail = whole.length > length ? whole.length - length : 0;
        return Uint8List.fromList(whole.sublist(tail));
      case Fault.missingReadsEmpty:
        if (!await _memory.exists(key)) return Uint8List(0);
        return _memory.readRange(key, start: start, length: length);
      case Fault.rangeSkipsStart:
        final whole = await _memory.read(key);
        final from = start > 0 && start < whole.length ? start + 1 : start;
        final to = (from + length) < whole.length
            ? from + length
            : whole.length;
        return Uint8List.fromList(whole.sublist(from, to));
      case Fault.rangeNoClamp:
        final whole = await _memory.read(key);
        if (start + length > whole.length) {
          throw RangeError('read of $length past ${whole.length}');
        }
        return _memory.readRange(key, start: start, length: length);
      case Fault.rangeReadTears:
        final startEpoch = _mutations.epoch;
        final before = await _memory.read(key);
        await _window(startEpoch);
        final now = await _memory.read(key);
        final end = (start + length) < now.length ? start + length : now.length;
        final middle = start + (end - start) ~/ 2;
        final from = start < before.length ? start : before.length;
        final mixed = [
          ...before.sublist(
            from,
            middle < before.length ? middle : before.length,
          ),
          ...now.sublist(middle < now.length ? middle : now.length, end),
        ];
        return Uint8List.fromList(mixed);
      case Fault.rangeZeroShifted:
        final whole = await _memory.read(key);
        final from = start == 0 && whole.length > 1 ? 1 : start;
        final to = (from + length) < whole.length
            ? from + length
            : whole.length;
        return Uint8List.fromList(whole.sublist(from, to));
      default:
        return _memory.readRange(key, start: start, length: length);
    }
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    key = _stored(key);
    var info = await _memory.head(key);
    final mapped = _etagOf[key];
    if (info != null && mapped != null) info = _rebuild(info, etag: mapped);
    switch (fault) {
      case Fault.etagUnstable:
        return info == null ? null : _rebuild(info, etag: 'u${++_ticks}');
      case Fault.etagConstant:
        return info == null ? null : _rebuild(info, etag: 'constant');
      case Fault.headOfMissingIsEmpty:
        if (info != null) return info;
        return ObjectInfo(
          key: key,
          size: 0,
          storedBytes: 0,
          lastModified: DateTime.utc(2000),
          encrypted: false,
        );
      case Fault.dropsMetadata:
        return info == null ? null : _rebuild(info, metadata: const {});
      case Fault.etagFromBytes:
        return info == null
            ? null
            : _rebuild(info, etag: _etagOf[key] ?? info.etag);
      case Fault.etagByLength:
        return info;
      case Fault.refusedHasEtag:
        return info == null ? null : _rebuild(info, etag: 'e${info.size}');
      case Fault.listInfoWrong:
        return info;
      default:
        return info;
    }
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    key = _stored(key);
    if (fault == Fault.existsAlwaysTrue) return true;
    final held = await _memory.exists(key);
    if (fault == Fault.existsDeletes && held) await _memory.delete(key);
    return held;
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    key = _stored(key);
    if (_fillsOpen > 0) _deletedDuringFill = true;
    if (fault == Fault.hangsForever) return Completer<void>().future;
    _mutations.begin();
    try {
      try {
        if (fault == Fault.deleteRefusesMatch &&
            ifMatch != null &&
            await _memory.exists(key)) {
          throw PreconditionFailedError(
            key,
            expected: ifMatch,
            actual: (await _memory.head(key))!.etag,
          );
        }
        await _delete(key, ifMatch: ifMatch);
      } on PreconditionFailedError catch (error, stack) {
        if (fault == Fault.conditionErrorKeyWrong) {
          throw PreconditionFailedError(
            'wrong',
            expected: error.expected,
            actual: error.actual,
          );
        }
        if (fault == Fault.failedConditionStillWrites) {
          await _memory.delete(key);
        }
        Error.throwWithStackTrace(error, stack);
      }
    } finally {
      _mutations.end();
    }
  }

  Future<void> _delete(String key, {String? ifMatch}) async {
    switch (fault) {
      case Fault.deleteMissingThrows:
        if (!await _memory.exists(key)) throw ObjectNotFoundError(key);
        await _memory.delete(key, ifMatch: ifMatch);
      case Fault.ignoresIfMatchOnDelete:
        await _memory.delete(key);
      case Fault.etagFromBytes:
        await _requireEtag(key, ifMatch);
        await _memory.delete(key);
        _etagOf.remove(key);
      case Fault.etagByLength:
        await _requireLength(key, ifMatch);
        await _memory.delete(key);
      case Fault.refusedAcceptsConditions:
        await _memory.delete(key);
      case Fault.damagedKeptByDelete:
        await _refuseDamaged(key);
        await _memory.delete(key, ifMatch: ifMatch);
      case Fault.deleteKeepsGhost:
        if (await _memory.exists(key)) _ghosts.add(key);
        await _memory.delete(key);
      default:
        await _memory.delete(key, ifMatch: ifMatch);
    }
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    prefix = _stored(prefix);
    if (_fillsOpen > 0) _deletedDuringFill = true;
    _mutations.begin();
    try {
      switch (fault) {
        case Fault.deletePrefixExact:
          if (await _memory.exists(prefix)) await _memory.delete(prefix);
        case Fault.deletePrefixNeedsSlash:
          for (final key in await _allKeys()) {
            if (key == prefix || key.startsWith('$prefix/')) {
              await _memory.delete(key);
            }
          }
        case Fault.deletePrefixSiblings:
          if (!prefix.endsWith('/')) {
            await _memory.deletePrefix(prefix);
            return;
          }
          final stem = prefix.substring(0, prefix.length - 1);
          for (final key in await _allKeys()) {
            if (key.startsWith(stem)) await _memory.delete(key);
          }
        case Fault.damagedKeptByPrefixDelete:
          for (final key in await _allKeys()) {
            if (key.startsWith(prefix) && !await _isDamaged(key)) {
              await _memory.delete(key);
            }
          }
        default:
          await _memory.deletePrefix(prefix);
      }
    } finally {
      _mutations.end();
    }
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    sourceKey = _stored(sourceKey);
    destKey = _stored(destKey);
    switch (fault) {
      case Fault.damagedRefusesTransfer:
        await _refuseDamaged(destKey);
        await _memory.copy(sourceKey, destKey);
      case Fault.damagedCopiedAsEmpty:
        if (await _isDamaged(sourceKey)) {
          await _memory.write(destKey, Uint8List(0));
        }
        await _memory.copy(sourceKey, destKey);
      case Fault.conflictNamesKey:
        try {
          await _memory.copy(sourceKey, destKey);
        } on KeyConflictError {
          throw KeyConflictError(destKey, conflictsWith: destKey);
        }
      case Fault.overwriteRefused:
        if (await _memory.exists(destKey)) {
          throw KeyConflictError(destKey, conflictsWith: destKey);
        }
        await _memory.copy(sourceKey, destKey);
      case Fault.refusesSiblings:
        final slash = destKey.lastIndexOf('/');
        if (slash > 0 && !await _memory.exists(destKey)) {
          final folder = '${destKey.substring(0, slash)}/';
          for (final sibling in await _allKeys()) {
            if (sibling.startsWith(folder)) {
              throw KeyConflictError(destKey, conflictsWith: sibling);
            }
          }
        }
        await _memory.copy(sourceKey, destKey);
      case Fault.copyMissingSilent:
        if (!await _memory.exists(sourceKey)) return;
        await _memory.copy(sourceKey, destKey);
      case Fault.copyMissingCreatesEmpty:
        if (!await _memory.exists(sourceKey)) {
          await _memory.write(destKey, Uint8List(0));
          throw ObjectNotFoundError(sourceKey);
        }
        await _memory.copy(sourceKey, destKey);
      case Fault.copyMoves:
        await _memory.copy(sourceKey, destKey);
        await _memory.delete(sourceKey);
      case Fault.deleteKeepsGhost:
        for (final ghost in _ghosts) {
          if (destKey.startsWith('$ghost/')) {
            throw KeyConflictError(destKey, conflictsWith: ghost);
          }
        }
        await _memory.copy(sourceKey, destKey);
      case Fault.keyRuleOff:
        if (await _conflicting(destKey)) {
          final bytes = await _memory.read(sourceKey);
          _memory.plant(destKey, bytes);
          return;
        }
        await _memory.copy(sourceKey, destKey);
      default:
        await _memory.copy(sourceKey, destKey);
    }
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    key = _stored(key);
    try {
      if (fault == Fault.replaceMetadataRefusesMatch &&
          ifMatch != null &&
          await _memory.exists(key)) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: (await _memory.head(key))!.etag,
        );
      }
      await _replaceMetadata(
        key,
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
      );
    } on PreconditionFailedError catch (error, stack) {
      if (fault == Fault.conditionErrorKeyWrong) {
        throw PreconditionFailedError(
          'wrong',
          expected: error.expected,
          actual: error.actual,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    switch (fault) {
      case Fault.replaceMetadataMerges:
        final old = await _memory.head(key);
        if (old == null) throw ObjectNotFoundError(key);
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: {...old.metadata, ...metadata},
          ifMatch: ifMatch,
        );
      case Fault.replaceMetadataRewritesTime:
        final before = await _memory.head(key);
        final bytes = await _memory.read(key);
        await _memory.write(
          key,
          bytes,
          WriteOptions(contentType: contentType, metadata: metadata),
        );
        if (before != null) {
          _memory.setLastModified(
            key,
            before.lastModified.add(const Duration(milliseconds: 20)),
          );
        }
      case Fault.replaceMetadataCreatesMissing:
        if (!await _memory.exists(key)) {
          await _memory.write(key, Uint8List(0));
          return;
        }
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
          ifMatch: ifMatch,
        );
      case Fault.ignoresIfMatchOnReplaceMetadata:
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
        );
      case Fault.etagByLength:
        await _requireLength(key, ifMatch);
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
        );
      case Fault.refusedAcceptsConditions:
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
        );
      default:
        await _memory.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
          ifMatch: ifMatch,
        );
    }
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    prefix = _stored(prefix);
    switch (fault) {
      case Fault.damagedEndsListing:
        if (_damagedKey case final damaged?) await _refuseDamaged(damaged);
      case Fault.listLimitZero:
        if (limit < 1) return const ListPage(entries: [], cursor: null);
        return _memory.listPage(
          prefix,
          cursor: cursor,
          limit: limit,
          withInfo: withInfo,
        );
      case Fault.listBadCursor:
        try {
          return await _memory.listPage(
            prefix,
            cursor: cursor,
            limit: limit,
            withInfo: withInfo,
          );
        } on ArgumentError {
          return _memory.listPage(prefix, limit: limit, withInfo: withInfo);
        }
      case Fault.listDeletedCursor:
        if (cursor != null && !await _memory.exists(cursor)) {
          throw ArgumentError.value(cursor, 'cursor', 'its object was deleted');
        }
        return _memory.listPage(
          prefix,
          cursor: cursor,
          limit: limit,
          withInfo: withInfo,
        );
      default:
        break;
    }
    if (fault == Fault.emptyPrefixEmpty && prefix.isEmpty) {
      return const ListPage(entries: [], cursor: null);
    }
    final effective = fault == Fault.prefixIgnored
        ? ''
        : fault == Fault.smallPagesIgnorePrefix && limit < 100
        ? ''
        : fault == Fault.prefixIgnoresSlash && prefix.endsWith('/')
        ? prefix.substring(0, prefix.length - 1)
        : prefix;
    final page = await _memory.listPage(
      effective,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    var entries = page.entries;
    switch (fault) {
      case Fault.listEmptyCursor:
        if (entries.isEmpty && page.cursor == null) {
          return ListPage(entries: entries, cursor: 'empty');
        }
      case Fault.listDuplicates:
        if (entries.isNotEmpty) entries = [...entries, entries.first];
      case Fault.listDropsLast:
        if (entries.isNotEmpty) {
          entries = entries.sublist(0, entries.length - 1);
        }
      case Fault.withInfoDropsEntry:
        if (withInfo && entries.isNotEmpty) {
          entries = entries.sublist(0, entries.length - 1);
        }
      case Fault.entryStoredBytesWrong:
        entries = [
          for (final entry in entries)
            ObjectEntry(
              key: entry.key,
              storedBytes: entry.storedBytes + 1,
              lastModified: entry.lastModified,
              info: entry.info,
            ),
        ];
      case Fault.listEtagWrong:
        entries = [
          for (final entry in entries)
            ObjectEntry(
              key: entry.key,
              storedBytes: entry.storedBytes,
              lastModified: entry.lastModified,
              info: entry.info == null
                  ? null
                  : _rebuild(entry.info!, etag: 'x${entry.info!.etag}'),
            ),
        ];
      case Fault.prefixNeedsSlash:
        final under = prefix.endsWith('/') ? prefix : '$prefix/';
        entries = [
          for (final entry in entries)
            if (entry.key == prefix || entry.key.startsWith(under)) entry,
        ];
      case Fault.listInfoAlways:
        if (!withInfo) {
          entries = [
            for (final entry in entries)
              ObjectEntry(
                key: entry.key,
                storedBytes: entry.storedBytes,
                lastModified: entry.lastModified,
                info: await _memory.head(entry.key),
              ),
          ];
        }
      case Fault.listInfoWrong:
        if (withInfo) {
          entries = [
            for (final entry in entries)
              ObjectEntry(
                key: entry.key,
                storedBytes: entry.storedBytes,
                lastModified: entry.lastModified,
                info: entry.info == null
                    ? null
                    : _rebuild(entry.info!, size: entry.info!.size + 1),
              ),
          ];
        }
      default:
        break;
    }
    return ListPage(entries: entries, cursor: page.cursor);
  }

  @override
  Future<void> dispose() async {
    if (fault == Fault.disposeTwice && _closed) {
      throw StateError('dispose called twice');
    }
    _closed = true;
    if (_offersKeyLocks) _keyLocks.disposed();
    markDisposed();
  }
}

/// The key-lock table of one in-memory store, shared by every instance over it.
final class _KeyLockTable {
  final List<_KeyHold> holds = [];
  final List<Completer<void>> waiting = [];

  bool blocks(
    String name,
    bool exclusive,
    Object owner, {
    required bool reentrant,
  }) => holds.any(
    (hold) =>
        hold.name == name &&
        (exclusive || hold.exclusive) &&
        !(reentrant && identical(hold.owner, owner)),
  );

  void release(_KeyHold hold) {
    holds.remove(hold);
    for (final waiter in waiting) {
      if (!waiter.isCompleted) waiter.complete();
    }
    waiting.clear();
  }
}

final Expando<_KeyLockTable> _keyLockTables = Expando<_KeyLockTable>(
  'key lock table',
);

_KeyLockTable _tableOf(InMemoryBackend memory) =>
    _keyLockTables[memory] ??= _KeyLockTable();

final class _KeyHold {
  _KeyHold(this.name, this.exclusive, this.owner);

  final String name;
  final bool exclusive;
  final Object owner;
}

/// The key locks of one [BrokenBackend] with its [Fault] wired in.
final class _FaultKeyLocks implements KeyLocks {
  _FaultKeyLocks(this._owner, this._table, this._fault);

  final Object _owner;
  final _KeyLockTable _table;
  final Fault _fault;
  final List<_KeyHold> _mine = [];

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) async {
    final name = _fault == Fault.keyLockOneSpace ? key : '${space.name} $key';
    final mode = exclusive || _fault == Fault.keyLockSharedAsExclusive;
    final reentrant = _fault == Fault.keyLockReentrant;
    while (_fault != Fault.keyLockNoExclusion &&
        _table.blocks(name, mode, _owner, reentrant: reentrant)) {
      if (!wait || _fault == Fault.keyLockWaitIgnoresRelease) return null;
      final woken = Completer<void>();
      _table.waiting.add(woken);
      await woken.future;
    }
    final hold = _KeyHold(name, mode, _owner);
    _table.holds.add(hold);
    _mine.add(hold);
    return _FaultKeyHold(this, hold);
  }

  void releaseHold(_KeyHold hold) {
    _mine.remove(hold);
    _table.release(hold);
  }

  bool get throwsOnSecondRelease => _fault == Fault.keyLockReleaseThrowsSecond;

  /// The holds of the owner end with it, for the one fault that breaks the
  /// promise that a dispose releases no hold.
  void disposed() {
    if (_fault != Fault.keyLockDisposeReleases) return;
    for (final hold in List.of(_mine)) {
      releaseHold(hold);
    }
  }
}

final class _FaultKeyHold implements KeyLock {
  _FaultKeyHold(this._locks, this._hold);

  final _FaultKeyLocks _locks;
  final _KeyHold _hold;
  bool _released = false;

  @override
  bool get holds => true;

  @override
  Future<void> release() async {
    if (_released) {
      if (_locks.throwsOnSecondRelease) throw StateError('released twice');
      return;
    }
    _released = true;
    _locks.releaseHold(_hold);
  }
}

/// Counts mutations in flight and the epoch of their completions.
final class _MutationTracker {
  int active = 0;
  int epoch = 0;
  Completer<void>? _done;

  void begin() => active++;

  void end() {
    active--;
    epoch++;
    final done = _done;
    _done = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> get nextDone {
    final done = _done;
    if (done != null) return done.future;
    final fresh = Completer<void>();
    _done = fresh;
    return fresh.future;
  }

  Future<void> waitIdle(Completer<void>? cancel) async {
    while (active > 0) {
      final done = nextDone;
      if (cancel == null) {
        await done;
      } else {
        await Future.any([done, cancel.future]);
        if (cancel.isCompleted) return;
      }
    }
  }
}

/// The mover a [BrokenBackend] offers: the in-memory store's own, unless the
/// fault breaks a promise of a move.
final class _FaultMover implements ObjectMover {
  _FaultMover(this._owner, this._real);

  final BrokenBackend _owner;
  final ObjectMover _real;

  InMemoryBackend get _memory => _owner._memory;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    switch (_owner.fault) {
      case Fault.moveKeepsSource:
        final before = await _memory.head(sourceKey);
        final bytes = await _memory.read(sourceKey);
        await _real.move(sourceKey, destKey);
        await _memory.write(
          sourceKey,
          bytes,
          WriteOptions(
            contentType: before?.contentType,
            metadata: before?.metadata ?? const {},
          ),
        );
      case Fault.moveOntoItselfRemoves:
        await _real.move(sourceKey, destKey);
        if (sourceKey == destKey) await _memory.delete(sourceKey);
      case Fault.moveLosesTime:
        await _real.move(sourceKey, destKey);
        final info = (await _memory.head(destKey))!;
        final bytes = await _memory.read(destKey);
        await _memory.write(
          destKey,
          bytes,
          WriteOptions(contentType: info.contentType, metadata: info.metadata),
        );
        _memory.setLastModified(
          destKey,
          info.lastModified.add(const Duration(milliseconds: 20)),
        );
      case Fault.moveDropsMetadata:
        await _real.move(sourceKey, destKey);
        await _memory.replaceMetadata(destKey, metadata: const {});
      case Fault.moveKeepsDestinationMetadata:
        final old = await _memory.head(destKey);
        await _real.move(sourceKey, destKey);
        if (old != null) {
          await _memory.replaceMetadata(
            destKey,
            contentType: old.contentType,
            metadata: old.metadata,
          );
        }
      case Fault.moveMissingSilent:
        if (!await _memory.exists(sourceKey)) return;
        await _real.move(sourceKey, destKey);
      case Fault.moveIgnoresKeyRule:
        if (!await _memory.exists(sourceKey) ||
            !await _owner._conflicting(destKey)) {
          await _real.move(sourceKey, destKey);
          return;
        }
        _memory.plant(destKey, await _memory.read(sourceKey));
        await _memory.delete(sourceKey);
      case Fault.moveReusesEtag:
        final prior = (await _memory.head(destKey))?.etag;
        await _real.move(sourceKey, destKey);
        if (prior != null) _owner._etagOf[destKey] = prior;
      case Fault.etagFromBytes:
        final etag = _owner._etagOf[sourceKey];
        await _real.move(sourceKey, destKey);
        if (etag != null) {
          _owner._etagOf.remove(sourceKey);
          _owner._etagOf[destKey] = etag;
        }
      default:
        await _real.move(sourceKey, destKey);
    }
  }
}

/// The volume host a [BrokenBackend] offers under `volumeInListing`: a volume
/// is made as an empty object at its key, so the listing shows it. Only
/// [create] is used by the kit's volume check; the rest answer what the
/// object store answers for the same keys.
final class _FaultVolumes implements VolumeHost {
  _FaultVolumes(this._memory);

  final InMemoryBackend _memory;

  @override
  Future<Volume> create(String key, {VolumeForm? form}) async {
    await _memory.write(key, Uint8List(0));
    return VolumeDirectory(key: key, path: '/volumes/$key');
  }

  @override
  Future<Set<VolumeForm>> forms() async => {VolumeForm.directory};

  @override
  Future<List<String>> keys(String prefix) async {
    final page = await _memory.listPage(prefix, limit: 1 << 20);
    return [for (final entry in page.entries) entry.key];
  }

  @override
  Future<int?> size(String key) async => (await _memory.head(key))?.size;

  @override
  Future<void> delete(String key) => _memory.delete(key);

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) =>
      throw UnsupportedError('the volume check makes no copy');

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) =>
      throw UnsupportedError('the volume check makes no move');
}

/// [source] through a transformer of its parameter's type, which Dart checks
/// against the type the stream has: a `Stream<Uint8List>` is a [TypeError].
Stream<List<int>> _transformed(Stream<List<int>> source) =>
    source.transform(StreamTransformer<List<int>, List<int>>.fromHandlers());

/// The handle maker a [BrokenBackend] offers under `narrowHandleRefused`: whole
/// but for the type of the stream it takes.
final class _NarrowMaterializer implements ObjectMaterializer {
  _NarrowMaterializer(this._memory);

  final InMemoryBackend _memory;

  MaterializedObject _handle(String key) => MaterializedUri(
    uri: Uri.parse('blob:$key'),
    key: key,
    isSnapshot: true,
    dispose: () async {},
  );

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    if (!await _memory.exists(key)) throw ObjectNotFoundError(key);
    return _handle(key);
  }

  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    await _transformed(stream).drain<void>();
    return _handle(key);
  }
}

/// The handle maker a [BrokenBackend] offers under `missingKeyHandle`: it
/// hands out a handle to any key, with no error for a missing one.
final class _FaultMaterializer implements ObjectMaterializer {
  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    return MaterializedUri(
      uri: Uri.parse('blob:$key'),
      key: key,
      isSnapshot: true,
      dispose: () async {},
    );
  }

  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) {
    throw UnsupportedError('this fault hands out no handle to write through');
  }
}
