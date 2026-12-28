/// The file names a key takes on a disk, and the strict inverse of that
/// mapping.
///
/// A volume may fold case or refuse a device name, so no key reaches the volume
/// as it is. Every key maps to names that hold only `a-z`, `0-9`, `.`, `-`, `_`
/// and `!`. Each upper-case letter becomes `!` and its small letter. Each other
/// character that is not in `a-z`, `0-9`, `.`, `-` or `_` becomes `!_` and two
/// lower-case hex digits for each byte of its UTF-8 form, and so does a `.`
/// that begins a segment unless the segment is a cellar record. A trailing dot
/// gets `!`, and a stem that is a Windows device name gets `!!` in front. A
/// name still over [_maxWholeName] is cut into pieces joined by [_splitMarker].
/// Pure Dart, so it compiles for the web.
library;

import 'dart:convert';

import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;

/// Stands for an upper-case letter and for a character that needs an escape.
/// No other name holds `!` except the device prefix, so every `!` in a name is
/// an escape.
const String _escape = '!';

/// Prefixed to a name whose stem is a device name, so Windows opens the file
/// and not the device.
const String _devicePrefix = '!!';

/// The mark after [_escape] that opens two hex digits of one byte. The same
/// character is a literal underscore in a name.
const String _hexMark = '_';

/// The name of the empty segment: a `!` that no other segment can give.
const String _emptyName = '!';

/// Starts every piece but the first and ends every piece but the last. An
/// escape is never followed by `-`, so a piece is never read as a letter.
const String _splitMarker = '!-';

/// Separates a stem from its extension, and begins a segment that is a dot
/// name.
const String _dot = '.';

/// Separates the segments of a key.
const String _keySeparator = '/';

/// Literal in a name: a dash, the one character besides the alphabet kept as
/// is.
const String _dash = '-';

/// The longest name left whole. 245 plus `.meta.json` (10) is the 255 that the
/// systems allow for one name.
const int _maxWholeName = 245;

/// The characters of one piece, markers not counted. The last piece, with its
/// marker and the 10 of `.meta.json`, is 253 of the 255 allowed.
const int _splitPiece = 241;

/// The distance from `A` to `a` in ASCII.
const int _caseDistance = 0x20;

/// The code points of `A` and `Z`, `a` and `z`, `0` and `9`.
const int _upperFirst = 0x41;
const int _upperLast = 0x5a;
const int _lowerFirst = 0x61;
const int _lowerLast = 0x7a;
const int _digitFirst = 0x30;
const int _digitLast = 0x39;

/// The code points of the UTF-16 surrogates, which no string may hold alone.
const int _surrogateFirst = 0xd800;
const int _surrogateLast = 0xdfff;

/// The Windows device stems. Windows takes the stem before the first dot, so
/// `nul.txt` opens the device `nul`. Upper-case forms need no entry: their
/// capitals are escaped before the stem is read.
const Set<String> _deviceStems = {
  'con',
  'prn',
  'aux',
  'nul',
  'com0',
  'com1',
  'com2',
  'com3',
  'com4',
  'com5',
  'com6',
  'com7',
  'com8',
  'com9',
  'lpt0',
  'lpt1',
  'lpt2',
  'lpt3',
  'lpt4',
  'lpt5',
  'lpt6',
  'lpt7',
  'lpt8',
  'lpt9',
};

/// Two lower-case hex digits, the form of a byte in a name.
final RegExp _lowerHexByte = RegExp(r'^[0-9a-f]{2}$');

/// The file name of one key segment, before any split. Total: every segment
/// gives a name, and the name holds no upper-case letter and no character that
/// a volume could fold or refuse.
///
/// A record is no segment: [pathOf] gives it its own name.
///
/// Throws [InvalidKeyError] when [segment] holds a lone surrogate, which has no
/// UTF-8 form.
String fileNameOf(String segment) {
  if (!_wellFormed(segment)) {
    throw InvalidKeyError(segment, 'not valid UTF-16: a lone surrogate');
  }
  if (segment.isEmpty) return _emptyName;
  if (_isKeptAsIs(segment)) return segment;
  final buffer = StringBuffer();
  var first = true;
  for (final rune in segment.runes) {
    final char = String.fromCharCode(rune);
    if (_isUpperRune(rune)) {
      buffer
        ..write(_escape)
        ..write(String.fromCharCode(rune + _caseDistance));
    } else if (_isLiteralRune(rune) && !(first && rune == _dot.codeUnitAt(0))) {
      buffer.write(char);
    } else {
      for (final byte in utf8.encode(char)) {
        buffer
          ..write(_escape)
          ..write(_hexMark)
          ..write(byte.toRadixString(16).padLeft(2, '0'));
      }
    }
    first = false;
  }
  if (segment.endsWith(_dot)) buffer.write(_escape);
  final encoded = buffer.toString();
  return _deviceStems.contains(_stemOf(encoded))
      ? '$_devicePrefix$encoded'
      : encoded;
}

/// The name of a file of its own, in a folder of its own, for the object at
/// [key]: the key's last segment as the caller wrote it, when the rule changes
/// that segment for letter case only. No other file is in that folder, so no
/// case of the name can meet another. A segment that the rule changes for any
/// other reason (a device name, a dot at its end, a character a system refuses)
/// or whose name is cut into pieces keeps the last name [pathOf] gives it.
String handleNameOf(String key) {
  final segment = key.substring(key.lastIndexOf(_keySeparator) + 1);
  return segment.length <= _maxWholeName && _isKeptAsIs(segment.toLowerCase())
      ? segment
      : pathOf(key).last;
}

/// The folder and file names of [key], in order. The last name is the object's
/// own file; every name before it is a folder. A record is its own one name.
///
/// Throws [InvalidKeyError] when [key] holds a lone surrogate.
List<String> pathOf(String key) {
  if (!_wellFormed(key)) {
    throw InvalidKeyError(key, 'not valid UTF-16: a lone surrogate');
  }
  if (isRecordName(key)) return [key];
  final names = <String>[];
  for (final segment in key.split(_keySeparator)) {
    names.addAll(_split(fileNameOf(segment)));
  }
  return names;
}

/// Whether [name] is a piece of a split segment that is not its last: a folder
/// the walk enters before the segment is whole.
bool isSplitPiece(String name) => name.endsWith(_splitMarker);

/// The one segment whose pieces are [pieces], or null when no segment gives
/// them.
///
/// The answer is strict: a segment is returned only after its name gives
/// [pieces] back exactly, so a needless split, an unescaped character, `!AA`,
/// `a!`, `!!foo`, a bad or upper-case hex digit and every other near miss is
/// null.
String? segmentOf(List<String> pieces) {
  if (pieces.isEmpty) return null;
  if (pieces.length == 1 &&
      pieces.first.isNotEmpty &&
      pieces.first.length <= _maxWholeName &&
      _isKeyStart(pieces.first.codeUnitAt(0)) &&
      _isKeptAsIs(pieces.first)) {
    return pieces.first;
  }
  final content = StringBuffer();
  for (var i = 0; i < pieces.length; i++) {
    var piece = pieces[i];
    if (i > 0) {
      if (!piece.startsWith(_splitMarker)) return null;
      piece = piece.substring(_splitMarker.length);
    }
    if (i < pieces.length - 1) {
      if (!piece.endsWith(_splitMarker)) return null;
      piece = piece.substring(0, piece.length - _splitMarker.length);
    }
    content.write(piece);
  }
  final segment = _decodeSegment(content.toString());
  if (segment == null) return null;
  return _sameNames(_split(fileNameOf(segment)), pieces) ? segment : null;
}

/// The key whose [pathOf] is [names], or null when no key gives them.
///
/// Names are grouped into segments by their markers, each group goes through
/// [segmentOf], and the key is returned only when [pathOf] gives [names] back
/// exactly. A lone record name is its own key.
String? keyOf(List<String> names) {
  if (names.length == 1 && isRecordName(names.first)) return names.first;
  if (names.isEmpty) return null;
  final segments = <String>[];
  var start = 0;
  while (start < names.length) {
    var end = start;
    while (names[end].endsWith(_splitMarker)) {
      end++;
      if (end == names.length) return null;
    }
    final segment = segmentOf(names.sublist(start, end + 1));
    if (segment == null) return null;
    segments.add(segment);
    start = end + 1;
  }
  final key = segments.join(_keySeparator);
  return _sameNames(pathOf(key), names) ? key : null;
}

/// The names of the bucket's own records that are safe on every volume as they
/// are: no capital, no dot after the first, no other character.
final RegExp _recordName = RegExp(r'^\.cellar-[a-z0-9]+(?:-[a-z0-9]+)*$');

/// Whether the file [name] at the root of a bucket is one of its own records,
/// kept beside the objects under its key. A record whose key is not safe as a
/// file name is escaped as any key is.
bool isRecordName(String name) =>
    isStateKey(name) &&
    name.length <= _maxWholeName &&
    _recordName.hasMatch(name);

/// Cuts an encoded name over [_maxWholeName] into pieces. The name is encoded
/// before the cut, so a device prefix stays on the first piece.
List<String> _split(String name) {
  if (name.length <= _maxWholeName) return [name];
  final pieces = <String>[];
  var start = 0;
  while (start < name.length) {
    final end = start + _splitPiece < name.length
        ? start + _splitPiece
        : name.length;
    final head = start == 0 ? '' : _splitMarker;
    final tail = end < name.length ? _splitMarker : '';
    pieces.add('$head${name.substring(start, end)}$tail');
    start = end;
  }
  return pieces;
}

/// Decodes the whole content of one segment, or returns null. The candidate is
/// accepted only when [fileNameOf] gives back the same name, so every malformed
/// spelling falls out here.
String? _decodeSegment(String content) {
  var text = content;
  if (text.startsWith(_devicePrefix)) {
    text = text.substring(_devicePrefix.length);
  }
  if (text.endsWith(_escape)) {
    text = text.substring(0, text.length - _escape.length);
  }
  final buffer = StringBuffer();
  final bytes = <int>[];
  var i = 0;
  while (i < text.length) {
    final char = text[i];
    if (char == _escape) {
      if (i + 1 >= text.length) return null;
      final mark = text[i + 1];
      if (mark == _hexMark) {
        if (i + 4 > text.length) return null;
        final hex = text.substring(i + 2, i + 4);
        if (!_lowerHexByte.hasMatch(hex)) return null;
        bytes.add(int.parse(hex, radix: 16));
        i += 4;
        continue;
      }
      if (!_isLower(mark)) return null;
      if (!_flushBytes(bytes, buffer)) return null;
      buffer.write(mark.toUpperCase());
      i += 2;
      continue;
    }
    if (!_flushBytes(bytes, buffer)) return null;
    if (_isUpper(char) || !_isLiteral(char)) return null;
    buffer.write(char);
    i += 1;
  }
  if (!_flushBytes(bytes, buffer)) return null;
  final candidate = buffer.toString();
  return _sameNames([fileNameOf(candidate)], [content]) ? candidate : null;
}

/// Writes the bytes gathered so far as UTF-8, and empties them. Answers false
/// when they are not a UTF-8 sequence.
bool _flushBytes(List<int> bytes, StringBuffer buffer) {
  if (bytes.isEmpty) return true;
  try {
    buffer.write(utf8.decode(bytes));
  } on FormatException {
    return false;
  }
  bytes.clear();
  return true;
}

String _stemOf(String name) => name.split(_dot).first;

/// Whether [text] holds no lone surrogate.
bool _wellFormed(String text) {
  for (final rune in text.runes) {
    if (rune >= _surrogateFirst && rune <= _surrogateLast) return false;
  }
  return true;
}

/// Whether [text] is its own name: every character is kept as it is, no dot
/// begins or ends it, and its stem is no device. One pass, no escape to add.
bool _isKeptAsIs(String text) {
  if (text.isEmpty) return false;
  final last = text.length - 1;
  for (var i = 0; i <= last; i++) {
    final unit = text.codeUnitAt(i);
    if (!_isLiteralRune(unit)) return false;
    if (unit == _dot.codeUnitAt(0) && (i == 0 || i == last)) return false;
  }
  final dot = text.indexOf(_dot);
  return !_deviceStems.contains(dot < 0 ? text : text.substring(0, dot));
}

/// Whether [unit] may begin a key segment: a lower-case letter or a digit, the
/// key grammar's first character once the names are decoded.
bool _isKeyStart(int unit) =>
    (unit >= _lowerFirst && unit <= _lowerLast) ||
    (unit >= _digitFirst && unit <= _digitLast);

bool _isUpperRune(int rune) => rune >= _upperFirst && rune <= _upperLast;

bool _isUpper(String char) => _isUpperRune(char.codeUnitAt(0));

bool _isLower(String char) {
  final unit = char.codeUnitAt(0);
  return unit >= _lowerFirst && unit <= _lowerLast;
}

/// Whether a code point is kept as it is in a name, except a dot that begins a
/// segment (checked by the caller).
bool _isLiteralRune(int rune) =>
    (rune >= _lowerFirst && rune <= _lowerLast) ||
    (rune >= _digitFirst && rune <= _digitLast) ||
    rune == _dot.codeUnitAt(0) ||
    rune == _dash.codeUnitAt(0) ||
    rune == _hexMark.codeUnitAt(0);

bool _isLiteral(String char) => _isLiteralRune(char.codeUnitAt(0));

bool _sameNames(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
