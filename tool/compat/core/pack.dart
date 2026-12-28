/// The pack format of a native store: one byte string that holds each folder
/// and file of a store with its path, its bytes and its modification time. A
/// folder tree in git loses the times, so a store is committed as one pack and
/// unpacked, with its times, before a test opens it.
///
/// The format is frozen once a pack is committed. Its bytes, in order:
/// - the magic `CELLARPACK\n` (11 bytes), then the version byte `1`;
/// - the entries in order of their paths' UTF-8 bytes, each: a kind byte (`0`
///   a file, `1` a folder), the path length (uint32 big-endian), the path (UTF-8,
///   relative, `/`-separated, never empty, never absolute, no `.` or `..`
///   segment, no empty segment), the modification time (int64 big-endian,
///   microseconds since the epoch, UTC), and for a file its size (uint64
///   big-endian) and its bytes;
/// - the end byte `255`, and nothing after it.
///
/// A 64-bit integer is written and read as two 32-bit halves, so the bytes are
/// the same on every compiler, and the times stay under 2^53 on the browser.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The magic that opens every pack.
final Uint8List _magic = Uint8List.fromList(utf8.encode('CELLARPACK\n'));

/// The version byte this build writes and reads.
const int packVersion = 1;

const int _kindFile = 0;
const int _kindFolder = 1;
const int _endByte = 255;
const int _word = 4294967296;
const int _half = 2147483648;

/// One folder or file of a pack.
final class PackEntry {
  /// A file at [path] with [bytes], modified at [modifiedMicros].
  const PackEntry.file(this.path, this.modifiedMicros, Uint8List this.bytes)
    : isFolder = false;

  /// A folder at [path], modified at [modifiedMicros].
  const PackEntry.folder(this.path, this.modifiedMicros)
    : isFolder = true,
      bytes = null;

  /// The path, relative to the store's root, with `/` between segments.
  final String path;

  /// The modification time, in microseconds since the epoch, UTC.
  final int modifiedMicros;

  /// Whether this entry is a folder.
  final bool isFolder;

  /// The bytes of a file; null for a folder.
  final Uint8List? bytes;
}

/// The path of [listed] below [folder], with `/` between its segments. A listing
/// of [folder] gives [listed], and Windows puts a `\` there. A pack's entries and
/// a manifest's rows take their paths here, before they are sorted: a `/` sorts
/// before the capital letters, and a `\` after them.
String packPathOf(String listed, {required String folder}) =>
    listed.substring(folder.length + 1).replaceAll(r'\', '/');

/// Why [path] is not a pack path, or null when it is one.
String? packPathProblem(String path) {
  if (path.isEmpty) return 'the path is empty';
  if (path.startsWith('/')) return 'the path is absolute';
  for (final segment in path.split('/')) {
    if (segment.isEmpty) return 'the path has an empty segment';
    if (segment == '.' || segment == '..') {
      return 'the path has a $segment segment';
    }
  }
  return null;
}

/// The pack of [entries]. Entries are written in order of their paths' UTF-8
/// bytes. Throws [ArgumentError] for a bad path or a duplicate.
Uint8List encodePack(List<PackEntry> entries) {
  final sorted = [...entries]
    ..sort((a, b) => _compareBytes(_utf8Of(a.path), _utf8Of(b.path)));
  final out = <int>[..._magic, packVersion];
  for (var i = 0; i < sorted.length; i++) {
    final entry = sorted[i];
    final problem = packPathProblem(entry.path);
    if (problem != null) {
      throw ArgumentError.value(entry.path, 'path', problem);
    }
    if (i > 0 && entry.path == sorted[i - 1].path) {
      throw ArgumentError.value(entry.path, 'path', 'the path is a duplicate');
    }
    out.add(entry.isFolder ? _kindFolder : _kindFile);
    final pathBytes = _utf8Of(entry.path);
    _writeUint32(out, pathBytes.length);
    out.addAll(pathBytes);
    _writeInt64(out, entry.modifiedMicros);
    if (!entry.isFolder) {
      final bytes = entry.bytes!;
      _writeUint64(out, bytes.length);
      out.addAll(bytes);
    }
  }
  out.add(_endByte);
  return Uint8List.fromList(out);
}

/// The entries of [bytes], a pack. Throws [FormatException], naming the offset,
/// for a bad magic, an unknown version, a truncated entry, a path that is not
/// a pack path, a duplicate or out-of-order path, or bytes after the end.
List<PackEntry> decodePack(Uint8List bytes) {
  final reader = _PackReader(bytes);
  final magic = reader.take(_magic.length, 'the magic');
  for (var i = 0; i < magic.length; i++) {
    if (magic[i] != _magic[i]) {
      throw FormatException('not a pack: bad magic', bytes, 0);
    }
  }
  final version = reader.byte('the version');
  if (version != packVersion) {
    throw FormatException(
      'unknown pack version $version',
      bytes,
      reader.at - 1,
    );
  }
  final entries = <PackEntry>[];
  Uint8List? previous;
  while (true) {
    final at = reader.at;
    final kind = reader.byte('an entry kind');
    if (kind == _endByte) break;
    if (kind != _kindFile && kind != _kindFolder) {
      throw FormatException('unknown entry kind $kind', bytes, at);
    }
    final pathLength = reader.uint32('a path length');
    final pathStart = reader.at;
    final pathBytes = reader.take(pathLength, 'a path');
    String path;
    try {
      path = utf8.decode(pathBytes);
    } on FormatException {
      throw FormatException('a path is not UTF-8', bytes, pathStart);
    }
    final problem = packPathProblem(path);
    if (problem != null) {
      throw FormatException(problem, bytes, pathStart);
    }
    if (previous != null && _compareBytes(pathBytes, previous) <= 0) {
      throw FormatException(
        'a path is a duplicate or out of order',
        bytes,
        pathStart,
      );
    }
    previous = Uint8List.fromList(pathBytes);
    final modified = reader.int64('a modification time');
    if (kind == _kindFolder) {
      entries.add(PackEntry.folder(path, modified));
    } else {
      final size = reader.uint64('a file size');
      final body = reader.take(size, 'the bytes of a file');
      entries.add(PackEntry.file(path, modified, Uint8List.fromList(body)));
    }
  }
  if (reader.at != bytes.length) {
    throw FormatException('bytes after the end of the pack', bytes, reader.at);
  }
  return entries;
}

Uint8List _utf8Of(String text) => Uint8List.fromList(utf8.encode(text));

int _compareBytes(Uint8List a, Uint8List b) {
  final length = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < length; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

void _writeUint32(List<int> out, int value) {
  out.add(value ~/ 16777216);
  out.add((value ~/ 65536) % 256);
  out.add((value ~/ 256) % 256);
  out.add(value % 256);
}

void _writeUint64(List<int> out, int value) {
  final high = value ~/ _word;
  _writeUint32(out, high);
  _writeUint32(out, value - high * _word);
}

void _writeInt64(List<int> out, int value) {
  var high = value ~/ _word;
  var low = value - high * _word;
  if (low < 0) {
    low += _word;
    high -= 1;
  }
  _writeUint32(out, high % _word);
  _writeUint32(out, low);
}

/// Reads a pack's bytes in order, refusing whatever runs past its end.
final class _PackReader {
  _PackReader(this._bytes);

  final Uint8List _bytes;
  int at = 0;

  Uint8List take(int count, String what) {
    if (count > _bytes.length - at) {
      throw FormatException('truncated: $what runs past the end', _bytes, at);
    }
    final slice = Uint8List.sublistView(_bytes, at, at + count);
    at += count;
    return slice;
  }

  int byte(String what) => take(1, what)[0];

  int uint32(String what) {
    final b = take(4, what);
    return ((b[0] * 256 + b[1]) * 256 + b[2]) * 256 + b[3];
  }

  int uint64(String what) {
    final high = uint32(what);
    final low = uint32(what);
    return high * _word + low;
  }

  int int64(String what) {
    var high = uint32(what);
    final low = uint32(what);
    if (high >= _half) high -= _word;
    return high * _word + low;
  }
}
