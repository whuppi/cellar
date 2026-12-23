/// Other tabs for the old-tab tests, as workers that speak the browser's
/// open protocol: a new tab whose open is blocked by an older tab, and a slow
/// upgrade that keeps a database busy without blocking anyone. Invoked ONLY by
/// the web suite.
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;

import '../../harness/step_log.dart';

const _blockedScript = r'''
self.onmessage = (event) => {
  const name = event.data;
  const request = indexedDB.open(name, __CURRENT__);
  request.onblocked = () => {
    navigator.locks.request(
      'cellar held ' + encodeURIComponent(name),
      () => new Promise(() => {}),
    );
    self.postMessage('blocked');
  };
  request.onupgradeneeded = () => self.postMessage('upgradeneeded');
  request.onsuccess = () => {
    self.postMessage('success');
    request.result.close();
  };
  request.onerror = () => self.postMessage('error');
};
''';

const _slowScript = r'''
self.onmessage = (event) => {
  const request = indexedDB.open(event.data, __CURRENT__);
  request.onupgradeneeded = () => {
    request.transaction.objectStore('files').put(
      new Uint8Array(64 * 1024 * 1024),
      'big',
    );
    self.postMessage('upgrading');
  };
  request.onsuccess = () => {
    self.postMessage('success');
    request.result.close();
  };
  request.onerror = () => self.postMessage('error');
};
''';

/// The script with its database versions filled in: the version this code
/// opens, and the version a newer build opens.
String _withVersions(String script) => script
    .replaceAll('__CURRENT__', '${databaseVersionOf(indexedDbSchemaVersion)}')
    .replaceAll(
      '__NEWER__',
      '${databaseVersionOf(indexedDbSchemaVersion + 1)}',
    );

web.Worker _newWorker(String script, void Function(String) onMessage) {
  final blob = web.Blob(
    [_withVersions(script).toJS].toJS,
    web.BlobPropertyBag(type: 'text/javascript'),
  );
  final url = web.URL.createObjectURL(blob);
  final worker = web.Worker(url.toJS);
  worker.onmessage = ((web.MessageEvent event) {
    onMessage((event.data as JSString).toDart);
  }).toJS;
  return worker;
}

/// A new tab whose open of the database is blocked by an older tab. Like
/// cellar, it holds the held lock until it lets go.
final class BlockedNewTab {
  BlockedNewTab._() {
    _worker = _newWorker(_blockedScript, _replies.add);
  }

  final StreamController<String> _replies =
      StreamController<String>.broadcast();
  late final web.Worker _worker;

  /// Starts the open of [databaseName] and completes when the browser has
  /// blocked it.
  static Future<BlockedNewTab> blocked(String databaseName) async {
    final tab = BlockedNewTab._();
    final reply = tab._next();
    tab._worker.postMessage(databaseName.toJS);
    final first = await reply.boundedStep(
      const Duration(seconds: 20),
      'the new tab is blocked by the older tab',
    );
    if (first != 'blocked') {
      tab.terminate();
      throw StateError('the new tab was not blocked: $first');
    }
    return tab;
  }

  Future<String> _next() => _replies.stream.first;

  /// Ends the worker, as a closed tab does: its request and its lock go.
  void terminate() {
    _worker.terminate();
    unawaited(_replies.close());
  }
}

/// A tab that upgrades the database from the 1.0.0 layout (version 1, a
/// `files` store) to version 2 and keeps the upgrade busy with a large write,
/// so an open behind it waits without a block.
final class SlowUpgrade {
  SlowUpgrade._() {
    _worker = _newWorker(_slowScript, _replies.add);
  }

  final StreamController<String> _replies =
      StreamController<String>.broadcast();
  late final web.Worker _worker;

  /// Starts the upgrade of [databaseName] and completes when it has begun.
  static Future<SlowUpgrade> start(String databaseName) async {
    final upgrade = SlowUpgrade._();
    final reply = upgrade._next();
    upgrade._worker.postMessage(databaseName.toJS);
    final first = await reply.boundedStep(
      const Duration(seconds: 20),
      'the slow upgrade begins',
    );
    if (first != 'upgrading') {
      upgrade.terminate();
      throw StateError('the upgrade did not begin: $first');
    }
    return upgrade;
  }

  Future<String> _next() => _replies.stream.first;

  /// Ends the worker.
  void terminate() {
    _worker.terminate();
    unawaited(_replies.close());
  }
}

const _newerScript = r'''
self.onmessage = (event) => {
  const request = indexedDB.open(event.data, __NEWER__);
  request.onsuccess = () => {
    self.postMessage('success');
    request.result.close();
  };
  request.onerror = () => self.postMessage('error');
};
''';

const _deleteScript = r'''
self.onmessage = (event) => {
  const request = indexedDB.deleteDatabase(event.data);
  request.onsuccess = () => self.postMessage('success');
  request.onerror = () => self.postMessage('error');
};
''';

/// Runs [script] once on [databaseName] in its own tab, and completes when it
/// reports success.
Future<void> _runOnce(String script, String databaseName, String label) async {
  final reply = Completer<String>();
  final worker = _newWorker(script, (String message) {
    if (!reply.isCompleted) reply.complete(message);
  });
  worker.postMessage(databaseName.toJS);
  try {
    final outcome = await reply.future.boundedStep(
      const Duration(seconds: 20),
      label,
    );
    if (outcome != 'success') throw StateError('$label: $outcome');
  } finally {
    worker.terminate();
  }
}

/// A newer build's tab: it upgrades [databaseName] to version 3 and closes.
Future<void> upgradeToNewer(String databaseName) => _runOnce(
  _newerScript,
  databaseName,
  'the newer tab upgrades $databaseName',
);

/// Another tab deletes [databaseName].
Future<void> deleteInOtherTab(String databaseName) =>
    _runOnce(_deleteScript, databaseName, 'another tab deletes $databaseName');
