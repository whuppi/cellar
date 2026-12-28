// Browser only: writes the committed IndexedDB store of sealed objects
// (`webSealed`), as a dump in the form of the other web stores. The plan is in
// sealed_plan.dart. Run it by hand, once for each format, from the repository
// root:
//
//   CELLAR_SEALED_OUT=<output folder> \
//     dart test -p chrome tool/compat/sealed/web_generate_test.dart
//
// A store whose two files are there is skipped, and one with a single file
// fails. The dump is loaded again and read before the files are written.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'sealed_plan.dart';
import 'web_store.dart';

void main() {
  test('writes the store of sealed objects', () async {
    final channel = spawnHybridUri('web_save_hybrid.dart');
    final replies = StreamIterator<Object?>(channel.stream);
    Future<String> ask(Map<String, Object?> request) async {
      channel.sink.add(request);
      await replies.moveNext();
      return replies.current! as String;
    }

    final state = await ask({'op': 'state', 'stack': sealedWebStack});
    if (state == 'there') {
      print('$sealedWebStack: already there, skipped');
      return;
    }
    expect(state, 'missing');
    final Uint8List dump = await sealedWebDump();
    await checkSealedWebDump(dump);
    expect(
      await ask({
        'op': 'save',
        'stack': sealedWebStack,
        'dump': base64.encode(dump),
        'record': sealedPlanRecord(),
      }),
      'written',
    );
    print('$sealedWebStack: written, ${dump.length} bytes before gzip');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
