import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import '../../test/platform/native/file_system_os_battery.dart'
    show registerAppleBackupEncodingTest;
import '../../test/runners/device_file_system_batteries.dart';
import '../../test/runners/native_batteries.dart';

Future<void> main() async {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerNativeBatteries();
  registerAppleBackupEncodingTest();
  final support = await getApplicationSupportDirectory();
  registerDeviceFileSystemBatteries(support.path);
}
