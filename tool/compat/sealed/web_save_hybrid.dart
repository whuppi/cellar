// vm-only: the VM side of web_generate_test.dart. CELLAR_SEALED_OUT names the
// output folder. `state` says whether the two files of a stack are there, and
// `save` writes them.
library;

import 'dart:convert';
import 'dart:io';

import 'sealed_plan.dart' show sealedSeed;

/// Serves the browser's requests over the hybrid channel, each with one text.
void hybridMain(dynamic channel) {
  final out = Platform.environment['CELLAR_SEALED_OUT'] ?? '';
  channel.stream.listen((Object? message) {
    final request = message! as Map<Object?, Object?>;
    if (out.isEmpty) {
      channel.sink.add('set CELLAR_SEALED_OUT to the output folder');
      return;
    }
    final base = '$out/${request['stack']}/seed_$sealedSeed';
    final dump = File('$base.idb.json.gz');
    final record = File('$base.json');
    if (request['op'] == 'state') {
      channel.sink.add(switch ((dump.existsSync(), record.existsSync())) {
        (true, true) => 'there',
        (false, false) => 'missing',
        _ => '$base: one of its two files is there',
      });
      return;
    }
    dump
      ..createSync(recursive: true)
      ..writeAsBytesSync(
        gzip.encode(base64.decode(request['dump']! as String)),
      );
    record.writeAsStringSync(request['record']! as String);
    channel.sink.add('written');
  });
}
