import 'dart:async';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/old_objects_host.dart';
import 'package:cellar/src/foundation/background_work.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// The objects an older build stored, moved by their own engine; see
/// `old_objects_engine.dart`.
final class OlderObjects {
  /// Made once by the backend, after the parts it works with.
  OlderObjects({required this._connection, required this._host});
  final IdbConnection _connection;
  final StoreHost _host;

  /// The work of the store no operation waits for.
  final BackgroundWork background = BackgroundWork();

  /// The engine that serves objects an older layout still holds, or null
  /// when the store holds none. It is built once, at the opening step.
  OldObjectsEngine? engine;

  /// The one look for older objects, started by the first operation that needs
  /// it.
  Future<void>? olderInit;

  /// What `IndexedDbStore.ensureOlder` does, for a call on [key].
  Future<void> ensure(String key) {
    if (_connection.isDisposed) return Future<void>.value();
    return namingFailedOpening(key, () => olderInit ??= _openOlder());
  }

  /// Takes the rows that a committed change of [key] left of an old object. The
  /// change awaits it, as it awaits the sweep of a replaced generation: it
  /// waits for no reader and never fails, and rows a reader holds stay for that
  /// reader's close. It is tracked too, since a close lets it end first.
  Future<void> reapAfterChange(String key) async {
    final rung = engine;
    if (rung == null) return;
    final reap = rung.reapRemoved(key);
    background.add(reap);
    await reap;
  }

  /// Takes the rows that a committed delete of every key under [prefix] left,
  /// as background work: it may be many objects, and each takes a lock and a
  /// transaction of its own.
  void reapAfterPrefix(String prefix) {
    final rung = engine;
    if (rung != null) background.add(rung.reapRemovedUnder(prefix));
  }

  Future<void> _openOlder() async {
    try {
      await _host.rungDatabase('');
      engine = await openOldObjects(_host, born: _connection.born);
      final rung = engine;
      if (rung != null) {
        background.add(rung.drain());
      }
    } catch (error, stack) {
      // A store that cannot be asked now is asked at the next operation.
      olderInit = null;
      Error.throwWithStackTrace(error, stack);
    }
  }
}
