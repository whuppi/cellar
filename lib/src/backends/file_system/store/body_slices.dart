import 'dart:io' show FileSystemException;
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// How many bytes are copied and summed before they are handed to the disk: a
/// third of a millisecond of work on a desktop machine.
const int _sliceLength = 256 * 1024;

/// The slice of [bytes] that begins at [at], as a copy that is added to [crc]:
/// the caller may change its own list while the disk writes, and the sum has to
/// be of what the file holds.
Uint8List _sliceOf(List<int> bytes, int at, Crc32 crc) {
  final length = min(_sliceLength, bytes.length - at);
  final slice = Uint8List(length)..setRange(0, length, bytes, at);
  crc.add(slice);
  return slice;
}

/// Writes [bytes] into the file at [temp], and answers their CRC-32 when
/// [wantCrc] is true. [checkGoesOn] is asked before each slice and throws when
/// the write must end.
Future<int?> writeBody(
  MayChange fill,
  String temp,
  Uint8List bytes, {
  required bool wantCrc,
  required void Function() checkGoesOn,
}) async {
  if (!wantCrc) {
    await fill.os.writeFile(temp, bytes);
    return null;
  }
  final crc = Crc32();
  if (bytes.length <= _sliceLength) {
    await fill.os.writeFile(temp, _sliceOf(bytes, 0, crc));
  } else {
    await throughSink(
      fill,
      temp,
      (sink) => addSlices(sink, bytes, crc, checkGoesOn: checkGoesOn),
    );
  }
  return crc.value;
}

/// Writes [bytes] to [sink] and, unless [crc] is null, adds what it writes to
/// [crc]. While the disk writes one slice the next is made ready, so at most
/// two are held.
Future<void> addSlices(
  FileWriter sink,
  List<int> bytes,
  Crc32? crc, {
  required void Function() checkGoesOn,
}) async {
  if (crc == null) return sink.add(bytes);
  Future<void>? before;
  for (var at = 0; at < bytes.length; at += _sliceLength) {
    final slice = _sliceOf(bytes, at, crc);
    if (before != null) await before;
    checkGoesOn();
    before = sink.add(slice);
  }
  if (before != null) await before;
}

/// Runs [write] on a sink of the file at [temp] and closes it, also when
/// [write] fails.
Future<void> throughSink(
  MayChange fill,
  String temp,
  Future<void> Function(FileWriter sink) write,
) async {
  final sink = await fill.os.openWrite(temp);
  try {
    await write(sink);
    await sink.close();
  } catch (error, stack) {
    try {
      await sink.close();
    } on FileSystemException {
      // The sink may already be broken; removing the temp is what matters.
    }
    Error.throwWithStackTrace(error, stack);
  }
}
