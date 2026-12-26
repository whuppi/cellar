/// Opens the committed stores of the releases, compares each with its model and
/// goes on with it. Its time is the disk's, and beside another runner file a test
/// here takes three times as long. So `make test-unit` runs this file by itself:
/// the lane of the other files leaves its tag out.
@Tags(['committed-stores'])
library;

import 'package:test/test.dart';

import '../platform/native/compat_fixtures_battery.dart';

void main() => registerCompatFixturesTests();
