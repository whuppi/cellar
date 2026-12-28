// vm-only: a real temp directory; used by the suites in test/platform/native/.
import 'dart:io';

import 'package:test/test.dart';

/// Create a fresh temp directory for a test. Caller is responsible for
/// deleting it, with [deleteTempDir], once it has closed what it opened there.
Future<Directory> makeTempDir([String prefix = 'cellar_test_']) {
  return Directory.systemTemp.createTemp(prefix);
}

/// Deletes [folder], a temp directory of a test, and fails the test when it
/// cannot: Windows deletes no folder with an open file in it, so a folder that
/// stays names a store or a handle that the test left open.
Future<void> deleteTempDir(Directory folder) async {
  try {
    await folder.delete(recursive: true);
  } on FileSystemException catch (error) {
    final left = [
      if (folder.existsSync())
        for (final entity in folder.listSync(
          recursive: true,
          followLinks: false,
        ))
          if (entity is! Directory)
            entity.path.substring(folder.path.length + 1),
    ];
    const most = 20;
    fail(
      'the temp folder ${folder.path} stays: ${error.osError ?? error.message}\n'
      '${left.length} files in it:\n'
      '${left.take(most).map((path) => '  $path').join('\n')}'
      '${left.length > most ? '\n  and ${left.length - most} more' : ''}',
    );
  }
}
