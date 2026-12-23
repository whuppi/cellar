// vm-only: a program a test starts as a process of its own. It opens the chunk
// layer over one folder and stops at a point of its drain or of a stream,
// saying so on stdout and waiting for a line on stdin.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart'
    show debugAfterMoveWrite, debugAfterRemovalRecord, debugBeforeMoveWrite;

/// `chunk_upgrade move <root> <point>` drains the folder and stops on key `k`
/// at `point` (`before-copy`, `after-copy` or `after-record`) until a `go`
/// line arrives, then says `drained`.
///
/// `chunk_upgrade stream <root>` holds a stream of `k` open while the drain is
/// held on key `a`: it says `held` once the first chunk is read, then reads the
/// rest after a `rest` line and prints `bytes` with the whole body, then
/// releases the drain and says `done`. It waits for the `rest` line forever when
/// the test kills it.
Future<void> main(List<String> args) async {
  final commands = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  final root = args[1];
  final store = FileSystemBackend(root);
  switch (args.first) {
    case 'move':
      final point = args[2];
      Future<void> Function(String key) gate(String name) => (key) async {
        if (key != 'k' || name != point) return;
        await _say('at $name');
        await _waitFor(commands, 'go');
      };
      debugBeforeMoveWrite = gate('before-copy');
      debugAfterMoveWrite = gate('after-copy');
      debugAfterRemovalRecord = gate('after-record');
      final up = ChunkedBackendUpgrade(oldStore: store, current: store);
      await chunkedBackendUpgradeDrained(up);
      await up.dispose();
      await _say('drained');
      exit(0);
    case 'stream':
      final holdA = Completer<void>();
      debugBeforeMoveWrite = (key) async {
        if (key != 'a') return;
        await _say('at a');
        await holdA.future;
      };
      final up = ChunkedBackendUpgrade(oldStore: store, current: store);
      final reading = StreamIterator(up.readStream('k'));
      await reading.moveNext();
      await _say('held');
      await _waitFor(commands, 'rest');
      final bytes = <int>[...reading.current];
      while (await reading.moveNext()) {
        bytes.addAll(reading.current);
      }
      await _say('bytes ${bytes.join(',')}');
      holdA.complete();
      await chunkedBackendUpgradeDrained(up);
      await up.dispose();
      await _say('done');
      exit(0);
    default:
      stderr.writeln('unknown mode ${args.first}');
      exitCode = 2;
  }
}

Future<void> _say(String line) async {
  stdout.writeln(line);
  await stdout.flush();
}

/// Reads the next stdin line; exits with 3 when it is not [want].
Future<void> _waitFor(StreamIterator<String> commands, String want) async {
  if (!await commands.moveNext() || commands.current != want) exit(3);
}
