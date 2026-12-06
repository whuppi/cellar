/// The stored total model over a real folder, `maxTouched` 4, with `enforceOnWrite`.
library;

import '../../harness/real_folder_model.dart';

void main() {
  runRealFolderModel(encrypted: false, maxTouched: 4, enforceOnWrite: true);
}
