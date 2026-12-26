/// Lane D's web batteries alone, while the whole tree does not build. It goes
/// when web_batteries.dart builds again.
@TestOn('browser')
library;

import 'package:test/test.dart';

import '../platform/web/compat_fixtures_web_battery.dart';
import '../platform/web/indexed_db_blob_battery.dart';
import '../platform/web/indexed_db_old_tab_battery.dart';
import '../platform/web/indexed_db_plaintext_handles_battery.dart';
import '../platform/web/indexed_db_storage_battery.dart';
import '../platform/web/indexed_db_transferred_battery.dart';
import '../platform/web/old_stores.dart';

void main() {
  setUpAll(loadOldStores);
  registerCompatWebFixturesBattery();
  registerIndexedDbTransferredTests();
  runIndexedDbBlobBattery();
  runIndexedDbPlaintextHandlesBattery();
  runIndexedDbStorageBattery();
  runIndexedDbOldTabBattery();
}
