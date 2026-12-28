import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/contract/errors.dart' show ReadError;
import 'package:web/web.dart' as web;

/// An [OldTx] view that returns stores only from its reader's spaces; every
/// reader call sees one of these, so a reader that asks for another layout's
/// store gets an error before the browser sees the request (wall 12).
final class ScopedOldTx implements OldTx {
  /// A view of a transaction that hands out the given stores alone.
  ScopedOldTx(this._inner, List<String> spaces) : _spaces = spaces.toSet();

  final OldTx _inner;
  final Set<String> _spaces;

  @override
  web.IDBObjectStore store(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
    return _inner.store(name);
  }

  @override
  void put(String store, JSAny? value, JSAny key) {
    _checkSpace(store);
    _inner.put(store, value, key);
  }

  @override
  void delete(String store, JSAny key) {
    _checkSpace(store);
    _inner.delete(store, key);
  }

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) {
    _checkSpace(store);
    _inner.deletePrefix(store, prefix, range);
  }

  @override
  void clear(String store) {
    _checkSpace(store);
    _inner.clear(store);
  }

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) {
    _checkSpace(store);
    _inner.deleteAt(store, cursor);
  }

  void _checkSpace(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
  }

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) =>
      _inner.read(request, then);

  @override
  void fail(Object error) => _inner.fail(error);
}

/// The failure of [request], a read for [key], with the browser's name for it.
ReadError requestFailure(String key, web.IDBRequest request) {
  final error = request.error;
  return ReadError(
    key,
    cause: error == null
        ? 'the request failed'
        : '${error.name}: ${error.message}',
  );
}

/// A transaction for reads alone: every write is an error.
final class ReadOldTx implements OldTx {
  /// A read view of the given transaction; the key names a failed read.
  ReadOldTx(this._tx, this._spaces, this._key, this._onError);

  final web.IDBTransaction _tx;
  final Set<String> _spaces;
  final String _key;
  final void Function(Object error, StackTrace stack) _onError;

  @override
  web.IDBObjectStore store(String name) {
    if (!_spaces.contains(name)) {
      throw StateError('the reader asked for a store outside its spaces');
    }
    return _tx.objectStore(name);
  }

  /// A read transaction writes nothing: a write through it is a bug in cellar.
  Never _readOnly(String call) =>
      throw StateError('$call writes through a read transaction');

  @override
  void put(String store, JSAny? value, JSAny key) => _readOnly('put');

  @override
  void delete(String store, JSAny key) => _readOnly('delete');

  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) =>
      _readOnly('deletePrefix');

  @override
  void clear(String store) => _readOnly('clear');

  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) =>
      _readOnly('deleteAt');

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = ((web.Event _) {
      try {
        then(request.result);
      } catch (error, stack) {
        _onError(error, stack);
      }
    }).toJS;
    request.onerror = ((web.Event _) {
      _onError(requestFailure(_key, request), StackTrace.current);
    }).toJS;
  }

  @override
  void fail(Object error) {
    _onError(error, StackTrace.current);
  }
}
