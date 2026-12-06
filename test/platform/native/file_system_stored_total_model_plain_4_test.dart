/// The stored total model over a real folder, `maxTouched` 4.
library;

import '../../harness/real_folder_model.dart';

void main() {
  runRealFolderModel(encrypted: false, maxTouched: 4, enforceOnWrite: false);
}
