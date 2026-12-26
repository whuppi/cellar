// Browser-only: the excludeFromBackup ask on the page's IndexedDB backend, the
// browser's row of the ask law.
//
// The row is declared, not argued. Apple's iCloud Backup page says "Any data on
// your device that isn't synced regularly will be stored in your iCloud Backup"
// (support.apple.com/en-in/108770), and it lists app data for the apps you have
// downloaded. Its security guide lists what an iCloud Backup holds
// (support.apple.com/en-in/guide/security/sec2c21e7f49/web) and names no
// website storage either way. Neither page says that a site's storage is never
// backed up, so the cellar cannot leave it out, and the notice says the system
// may back the bucket up.
library;

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../batteries/ask_law.dart';

var _databases = 0;

/// Opens one cellar whose bucket asks for [value] and returns what it said.
Future<AskSeen> _excludeSeen(bool value) async {
  final notices = <String>[];
  final cellar = Cellar(
    name: 'cellar_ask_law_${_databases++}',
    buckets: {'main': BucketConfig(excludeFromBackup: value)},
    defaultBucket: 'main',
    onNotice: (notice) => notices.add(notice.message),
  );
  await cellar.open();
  await cellar.dispose();
  return AskSeen('indexedDb', notices: notices);
}

/// Registers the `ask:` test of the excludeFromBackup ask on the browser. Its
/// outcome must be `declared`: the notice is the answer, and it is said once
/// for the bucket that asks.
void runIndexedDbAskLawBattery() {
  test('ask: BucketConfig.excludeFromBackup (IndexedDB)', () async {
    final outcome = await askLaw(
      'BucketConfig.excludeFromBackup on IndexedDB',
      values: [false, true],
      observe: (value) => _excludeSeen(value! as bool),
    );
    expect(
      outcome,
      AskOutcome.declared,
      reason:
          'BucketConfig.excludeFromBackup on IndexedDB: the outcome changed',
    );
  });
}
