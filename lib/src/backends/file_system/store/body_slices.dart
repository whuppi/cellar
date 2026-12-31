import 'dart:io' show FileSystemException;
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// The bytes the disk is handed in one write. Two slices are held at a time.
const int _sliceLength = 256 * 1024;

/// Writes [bytes] into the file at [temp] and, unless [crc] is null, adds what
/// it writes to [crc], and answers that checksum. [checkGoesOn] is asked before
/// each slice and throws when the write must end.
Future<int?> writeBody(
  MayChange fill,
  String temp,
  Uint8List bytes,
  Crc32? crc, {
  required void Function() checkGoesOn,
}) async {
  if (crc == null) {
    await fill.os.writeFile(temp, bytes);
  } else if (bytes.length <= _sliceLength) {
    await fill.os.writeFile(
      temp,
      await copyInTurns(bytes, 0, bytes.length, crc),
    );
  } else {
    await throughSink(
      fill,
      temp,
      (sink) => addSlices(sink, bytes, crc, checkGoesOn: checkGoesOn),
    );
  }
  return crc?.value;
}

/// Writes [bytes] to [sink] and, unless [crc] is null, adds what it writes to
/// [crc]: each slice is a copy, since the caller may change its own list while
/// the disk writes. While one slice is written the next is made ready.
Future<void> addSlices(
  FileWriter sink,
  List<int> bytes,
  Crc32? crc, {
  required void Function() checkGoesOn,
}) async {
  if (crc == null) return sink.add(bytes);
  Future<void>? before;
  for (var at = 0; at < bytes.length; at += _sliceLength) {
    final slice = await copyInTurns(
      bytes,
      at,
      min(at + _sliceLength, bytes.length),
      crc,
    );
    if (before != null) await before;
    checkGoesOn();
    // It may fail while the next slice is made, before anything waits for it.
    before = sink.add(slice)..ignore();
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
