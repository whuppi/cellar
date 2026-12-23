// vm-only: a program a test starts as a process of its own. It writes one
// object through the plain Cellar under the folder it is given, and ends its
// work without a dispose.
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

Future<void> main(List<String> args) async {
  final cellar = Cellar(
    name: 'never_disposed',
    roots: StorageRoots(persistent: args.single, purgeable: args.single),
  );
  await cellar.open();
  await cellar.write('k', Uint8List(4));
  print('written ${(await cellar.read('k')).length}');
}
