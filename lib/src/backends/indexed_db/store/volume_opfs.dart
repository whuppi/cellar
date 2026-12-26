import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart'
    show jsErrorName;
import 'package:cellar/src/contract/errors.dart';
import 'package:web/web.dart' as web;

/// The folders of volumes in the origin private file system: found, sized and
/// copied.
abstract final class VolumeOpfs {
  /// The path of the volume folder [name] of [database].
  static String pathOf(String database, String name) =>
      '$root/d-${Uri.encodeComponent(database)}/$name';

  /// The folder of every volume, in the origin private file system.
  static const String root = 'cellar-volumes';

  /// The folder at [path], or null when it or the file system is not there. Any
  /// other failure of the browser is thrown as it is, for the caller to type.
  static Future<web.FileSystemDirectoryHandle?> at(
    String path, {
    bool create = false,
  }) async {
    final storage = manager();
    if (storage == null) return null;
    var folder = await storage.getDirectory().toDart;
    for (final segment in path.split('/')) {
      try {
        folder = await folder
            .getDirectoryHandle(
              segment,
              web.FileSystemGetDirectoryOptions(create: create),
            )
            .toDart;
      } catch (error, stack) {
        if (!create && jsErrorName(error) == 'NotFoundError') return null;
        Error.throwWithStackTrace(error, stack);
      }
    }
    return folder;
  }

  static Future<List<({String name, bool folder, JSObject handle})>> _entriesOf(
    web.FileSystemDirectoryHandle folder,
  ) async {
    final entries = <({String name, bool folder, JSObject handle})>[];
    final iterator = folder.callMethod<JSObject>('values'.toJS);
    while (true) {
      final next = await iterator
          .callMethod<JSPromise<JSObject>>('next'.toJS)
          .toDart;
      if (next.getProperty<JSBoolean>('done'.toJS).toDart) break;
      final handle = next.getProperty<JSObject>('value'.toJS);
      entries.add((
        name: handle.getProperty<JSString>('name'.toJS).toDart,
        folder: handle.getProperty<JSString>('kind'.toJS).toDart == 'directory',
        handle: handle,
      ));
    }
    return entries;
  }

  static Future<web.File> _readableFile(JSObject handle, String key) async {
    try {
      return await (handle as web.FileSystemFileHandle).getFile().toDart;
    } catch (_) {
      throw VolumeInUseError([key]);
    }
  }

  /// The bytes of the files under a folder.
  static Future<int> bytesOf(
    web.FileSystemDirectoryHandle folder,
    String key,
  ) async {
    var total = 0;
    for (final entry in await _entriesOf(folder)) {
      if (entry.folder) {
        total += await bytesOf(
          entry.handle as web.FileSystemDirectoryHandle,
          key,
        );
      } else {
        total += (await _readableFile(entry.handle, key)).size;
      }
    }
    return total;
  }

  /// The size and time of every file under a folder, by its path below it.
  static Future<Map<String, String>> stampsOf(
    web.FileSystemDirectoryHandle folder,
    String key, [
    String prefix = '',
  ]) async {
    final stamps = <String, String>{};
    for (final entry in await _entriesOf(folder)) {
      final path = '$prefix${entry.name}';
      if (entry.folder) {
        stamps.addAll(
          await stampsOf(
            entry.handle as web.FileSystemDirectoryHandle,
            key,
            '$path/',
          ),
        );
      } else {
        final file = await _readableFile(entry.handle, key);
        stamps[path] = '${file.size}:${file.lastModified}';
      }
    }
    return stamps;
  }

  /// Copies the files and folders of one folder into another.
  static Future<void> copy(
    web.FileSystemDirectoryHandle from,
    web.FileSystemDirectoryHandle to,
    String key,
  ) async {
    for (final entry in await _entriesOf(from)) {
      if (entry.folder) {
        final sub = await to
            .getDirectoryHandle(
              entry.name,
              web.FileSystemGetDirectoryOptions(create: true),
            )
            .toDart;
        await copy(entry.handle as web.FileSystemDirectoryHandle, sub, key);
      } else {
        final file = await _readableFile(entry.handle, key);
        final written = await to
            .getFileHandle(
              entry.name,
              web.FileSystemGetFileOptions(create: true),
            )
            .toDart;
        final writable = await written.createWritable().toDart;
        try {
          await file
              .stream()
              .pipeTo(writable, web.StreamPipeOptions(preventAbort: true))
              .toDart;
        } catch (error, stack) {
          try {
            await writable.abort().toDart;
          } catch (_) {
            // Nothing more to undo: the copy's folder is removed by its sweep.
          }
          Error.throwWithStackTrace(error, stack);
        }
      }
    }
  }

  /// The storage of this page or worker, or null where it has none.
  static web.StorageManager? manager() {
    final navigator = globalContext.getProperty<JSAny?>('navigator'.toJS);
    if (navigator.isUndefinedOrNull) return null;
    final storage = (navigator! as JSObject).getProperty<JSAny?>(
      'storage'.toJS,
    );
    if (storage.isUndefinedOrNull) return null;
    return (storage! as JSObject).has('getDirectory')
        ? storage as web.StorageManager
        : null;
  }

  /// Whether this page can write a file of the file system in a stream.
  static bool canWrite() {
    final handle = globalContext.getProperty<JSAny?>(
      'FileSystemFileHandle'.toJS,
    );
    if (handle.isUndefinedOrNull) return false;
    final prototype = (handle! as JSObject).getProperty<JSAny?>(
      'prototype'.toJS,
    );
    return !prototype.isUndefinedOrNull &&
        (prototype! as JSObject).has('createWritable');
  }
}
