import 'dart:async';

import 'package:cellar/cellar.dart';

final cellar = Cellar(name: 'app');

void main() {
  // Show the first screen first; the store opens behind it.
  unawaited(openStore());
}

Future<void> openStore() async {
  while (true) {
    try {
      await cellar.open();
      return;
    } on StoreHeldError {
      await cellar.storeAccessChanges.firstWhere(
        (access) => access != StoreAccess.heldByOlderBuild,
      );
    }
  }
}
