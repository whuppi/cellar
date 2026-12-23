// vm-only: the cross-version web suite's copy of the built 1.0.0 page. The
// browser cannot read a file, so this file reads the page that
// tool/compat/web/build_old_page.sh wrote (CELLAR_OLD_PAGE_JS names it) and
// sends its text back. It sends an empty text when the variable is unset or
// the file is missing, and the suite then skips with its reason.
library;

import 'dart:io';

/// Sends the built page's text, or an empty string, over [channel]. The type of
/// [channel] is not named here, so the package is not a dependency of this file.
void hybridMain(dynamic channel) {
  final path = Platform.environment['CELLAR_OLD_PAGE_JS'] ?? '';
  final file = path.isEmpty ? null : File(path);
  final text = file != null && file.existsSync() ? file.readAsStringSync() : '';
  (channel as dynamic).sink.add(text);
}
