/// The stored total model over the encryption layer over a real folder, `maxTouched` 1024, with `enforceOnWrite`.
library;

import '../../harness/real_folder_model.dart';

void main() {
  runRealFolderModel(encrypted: true, maxTouched: 1024, enforceOnWrite: true);
}
