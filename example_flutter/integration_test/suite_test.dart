import 'package:integration_test/integration_test.dart';

import '../../test/platform/native/file_system_os_battery.dart'
    show registerAppleBackupEncodingTest;
import '../../test/runners/native_batteries.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerNativeBatteries();
  registerAppleBackupEncodingTest();
}
