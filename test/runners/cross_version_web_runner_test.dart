/// The browser half of the cross-version run: the release's own page of cellar
/// 1.0.0, built by tool/compat/web/build_old_page.sh, beside today's build in
/// real Chrome. `make test-cross-version` runs it, after the build.
///
/// Run with `dart test -p chrome test/runners/cross_version_web_runner_test.dart -t cross-version`.
@TestOn('browser')
@Tags(['cross-version'])
library;

import 'package:test/test.dart';

import '../platform/web/indexed_db_old_page_battery.dart';

void main() => registerOldPageTests();
