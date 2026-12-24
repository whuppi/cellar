// vm-only: the VM side of the IndexedDB dump. The browser sends a dump to be
// stored, or asks for a stored one; the browser never touches the file system.
library;

import 'dart:convert';
import 'dart:io';

/// Answers the browser's requests over the hybrid channel: `save` writes the
/// base64 bytes it is given, gzipped, to `path`; `load` reads the gzipped file
/// at `path` and sends its bytes back as base64.
void hybridMain(dynamic channel) {
  channel.stream.listen((Object? message) {
    final request = message! as Map<Object?, Object?>;
    final path = request['path']! as String;
    if (request['op'] == 'text') {
      channel.sink.add(<String, Object?>{
        'text': File(path).readAsStringSync(),
      });
    } else if (request['op'] == 'save') {
      final bytes = base64.decode(request['bytes']! as String);
      File(path)
        ..createSync(recursive: true)
        ..writeAsBytesSync(gzip.encode(bytes));
      channel.sink.add(<String, Object?>{'ok': true});
    } else {
      final bytes = gzip.decode(File(path).readAsBytesSync());
      channel.sink.add(<String, Object?>{'bytes': base64.encode(bytes)});
    }
  });
}
