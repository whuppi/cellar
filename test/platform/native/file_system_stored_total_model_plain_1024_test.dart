/// The stored total model over a real folder, `maxTouched` 1024.
library;

import '../../harness/real_folder_model.dart';

void main() {
  runRealFolderModel(encrypted: false, maxTouched: 1024, enforceOnWrite: false);
}
