import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/indexed_db_store.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_opfs.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/caller_stream.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:web/web.dart' as web;

/// Hands out decrypted objects as files of the origin private file system, or
/// as Blobs where the page has no such files.
final class Handles {
  /// Made once by the backend, after the parts it works with.
  Handles({
    required this.checkNotDisposed,
    required this._raw,
    required this._onNotice,
  });

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final IndexedDbStore _raw;
  final void Function(StorageNotice notice)? _onNotice;

  /// What `materializeStream` of the materializer of `IndexedDbBackend` does.
  Future<MaterializedUri> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    return withCallerStream(
      stream,
      (source) => writeTyped(key, () async {
        final folder = await _takeHandleSlot();
        if (folder == null) return _blobOfBytes(key, source);
        return _fileOfBytes(key, source, folder);
      }),
    );
  }

  /// A copy of [bytes] that the browser reads with no copy of its own.
  static Future<Uint8List> _browserCopy(List<int> bytes) => copyInTurns(
    bytes,
    0,
    bytes.length,
    null,
    into: newChunkBuffer(bytes.length),
  );

  Future<MaterializedUri> _blobOfBytes(
    String key,
    Stream<List<int>> bytes,
  ) async {
    final parts = <JSAny>[];
    await for (final chunk in bytes) {
      parts.add(web.Blob([(await _browserCopy(chunk)).toJS].toJS));
    }
    final url = web.URL.createObjectURL(web.Blob(parts.toJS));
    return MaterializedUri(
      uri: Uri.parse(url),
      key: key,
      isSnapshot: true,
      dispose: () async {
        web.URL.revokeObjectURL(url);
      },
    );
  }

  Future<MaterializedUri> _fileOfBytes(
    String key,
    Stream<List<int>> bytes,
    web.FileSystemDirectoryHandle folder,
  ) async {
    final name = '${_nextHandle++}';
    final String url;
    try {
      final file = await folder
          .getFileHandle(name, web.FileSystemGetFileOptions(create: true))
          .toDart;
      final writable = await file.createWritable().toDart;
      try {
        await for (final chunk in bytes) {
          await writable.write((await _browserCopy(chunk)).toJS).toDart;
        }
        await writable.close().toDart;
      } catch (error, stack) {
        try {
          await writable.abort().toDart;
        } catch (_) {
          // The write failed already; the file is removed below.
        }
        Error.throwWithStackTrace(error, stack);
      }
      url = web.URL.createObjectURL(await file.getFile().toDart);
    } catch (error, stack) {
      await _removeHandleFile(folder, name);
      await _giveBackHandleSlot();
      Error.throwWithStackTrace(error, stack);
    }
    return MaterializedUri(
      uri: Uri.parse(url),
      key: key,
      isSnapshot: true,
      dispose: () async {
        web.URL.revokeObjectURL(url);
        await _removeHandleFile(folder, name);
        await _giveBackHandleSlot();
      },
    );
  }

  Future<void> _removeHandleFile(
    web.FileSystemDirectoryHandle folder,
    String name,
  ) async {
    try {
      await folder.removeEntry(name).toDart;
    } catch (_) {
      // The sweep of a later backend object takes it.
    }
  }

  late final String _handleInstance = newIncarnation();

  int _nextHandle = 0;

  /// The handles handed out and not yet let go of.
  int live = 0;

  /// Lets the lock of this instance's handle folder go, while it is held.
  Future<void> Function()? letGo;

  bool? _handlesAreFiles;

  /// Forces the fallback of a page that cannot make files, for a test that
  /// sets it before the first handle of an object and restores it after.
  static bool handlesInBlobs = false;

  Future<void> _handleTurn = Future<void>.value();

  /// The calls of [inTurn] that have not ended.
  int _turns = 0;

  /// Whether no turn runs or waits, and no lock of a handle folder is held.
  bool get atRest => _turns == 0 && letGo == null;

  /// Runs [body] after every earlier call: handles are counted one at a time.
  Future<T> inTurn<T>(Future<T> Function() body) {
    _turns++;
    final run = _handleTurn.then((_) => body()).whenComplete(() => _turns--);
    _handleTurn = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<web.FileSystemDirectoryHandle?> _takeHandleSlot() => inTurn(() async {
    if (_handlesAreFiles == false) return null;
    final locks = globalLockManager();
    if (_handlesAreFiles == null &&
        (handlesInBlobs ||
            locks == null ||
            VolumeOpfs.manager() == null ||
            !VolumeOpfs.canWrite())) {
      _useBlobHandles();
      return null;
    }
    Future<void> Function()? taken;
    try {
      if (live == 0) {
        taken = await holdLock(
          locks!,
          handleLockName(_raw.databaseName, _handleInstance),
        );
      }
      var folder = await VolumeOpfs.manager()!.getDirectory().toDart;
      for (final name in [
        _handlesFolder,
        _handleDatabaseFolder,
        _handleInstance,
      ]) {
        folder = await folder
            .getDirectoryHandle(
              name,
              web.FileSystemGetDirectoryOptions(create: true),
            )
            .toDart;
      }
      if (taken != null) letGo = taken;
      live++;
      _handlesAreFiles = true;
      return folder;
    } catch (error, stack) {
      await taken?.call();
      if (_handlesAreFiles == null && _pageRefusesFiles(error)) {
        _useBlobHandles();
        return null;
      }
      Error.throwWithStackTrace(error, stack);
    }
  });

  Future<void> _giveBackHandleSlot() => inTurn(() async {
    live--;
    if (live == 0) {
      final letGo = this.letGo;
      this.letGo = null;
      await letGo?.call();
    }
  });

  void _useBlobHandles() {
    _handlesAreFiles = false;
    tell(
      () => _onNotice?.call(
        StorageNotice(
          'The origin private file system or Web Locks are not available '
          'here: a materialized object of the database "${_raw.databaseName}" is a '
          'Blob in memory, which may not be readable above a few hundred '
          'megabytes.',
        ),
      ),
    );
  }

  /// Removes the handle folders of instances that are gone.
  Future<void> sweep() async {
    if (_raw.isDisposed) return;
    final locks = globalLockManager();
    final storage = VolumeOpfs.manager();
    if (locks == null || storage == null) return;
    try {
      final root = await storage.getDirectory().toDart;
      if (_raw.isDisposed) return;
      final handles = await root.getDirectoryHandle(_handlesFolder).toDart;
      if (_raw.isDisposed) return;
      final database = await handles
          .getDirectoryHandle(_handleDatabaseFolder)
          .toDart;
      final instances = <String>[];
      final names = database.callMethod<JSObject>('keys'.toJS);
      while (true) {
        final step = await names
            .callMethod<JSPromise<JSObject>>('next'.toJS)
            .toDart;
        if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
        instances.add(step.getProperty<JSString>('value'.toJS).toDart);
      }
      for (final instance in instances) {
        if (_raw.isDisposed) return;
        if (instance == _handleInstance) continue;
        try {
          final letGo = await holdLock(
            locks,
            handleLockName(_raw.databaseName, instance),
            ifAvailable: true,
          );
          if (letGo == null) continue;
          try {
            if (_raw.isDisposed) return;
            await database
                .removeEntry(
                  instance,
                  web.FileSystemRemoveOptions(recursive: true),
                )
                .toDart;
          } finally {
            await letGo();
          }
        } catch (_) {
          // The next sweep takes it.
        }
      }
    } catch (_) {
      // No folder of handles yet, or the browser refused the walk.
    }
  }

  static const String _handlesFolder = 'cellar-handles';

  String get _handleDatabaseFolder =>
      'd-${Uri.encodeComponent(_raw.databaseName)}';

  static bool _pageRefusesFiles(Object error) => const {
    'SecurityError',
    'NotSupportedError',
    'TypeError',
  }.contains(jsErrorName(error));
}
