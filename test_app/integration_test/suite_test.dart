import 'package:integration_test/integration_test.dart';

import '../../test/runners/native_batteries.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  registerNativeBatteries();
}
