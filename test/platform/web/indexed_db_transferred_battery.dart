/// The transferred objects of 1.0.0 in IndexedDB (transferred_battery.dart). The
/// databases were made by the 1.0.0 package in Chrome
/// (tool/compat/cut_1_0_0/make_web_states.sh).
library;

import 'dart:async';
import 'dart:convert';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../../tool/compat/web/idb_io.dart';
import '../../batteries/transferred_battery.dart';
import 'indexed_db_helpers.dart';

/// Loads the dump of [state] into the browser, and answers its database's name.
Future<String> _loaded(String state) async {
  final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
  final replies = StreamIterator<Object?>(channel.stream);
  try {
    channel.sink.add({
      'op': 'text',
      'path': 'test/fixtures/cut_1_0_0/web/$state.idb.json',
    });
    await replies.moveNext();
    final text = (replies.current! as Map<Object?, Object?>)['text']! as String;
    await loadDatabases(utf8.encode(text));
  } finally {
    await replies.cancel();
    await channel.sink.close();
  }
  return '${state}__other';
}

void registerIndexedDbTransferredTests() {
  for (final state in ['transferDefaultOff', 'transferNoLayer']) {
    for (final drained in [false, true]) {
      runTransferredBattery(
        'IndexedDB, $state${drained ? ', drained at the start' : ''}',
        () async {
          final name = await _loaded(state);
          final backend = IndexedDbBackend(databaseName: name);
          addTearDown(() async {
            await backend.dispose();
            await deleteDatabases([name]);
          });
          Future<void> drain() async {
            await backend.exists('copied');
            await waitForOldStoreDrained(name, backend);
          }

          if (drained) await drain();
          return (backend: backend, bytesOf: null, drain: drain);
        },
        twice: state == 'transferNoLayer',
      );
    }
  }
}
