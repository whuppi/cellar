/// The stored total model over the encryption layer over a real folder, `maxTouched` 4, with `enforceOnWrite`.
library;

import '../../harness/real_folder_model.dart';

void main() {
  runRealFolderModel(encrypted: true, maxTouched: 4, enforceOnWrite: true);
}
