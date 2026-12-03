// Example-showcase lane — the pinned pub.dev example output as its own
// make target / CI job. VM only: the showcase writes to a real directory.
library;

import 'package:test/test.dart';

import '../example/example_battery.dart';

void main() {
  group('example', registerExampleTests);
}
