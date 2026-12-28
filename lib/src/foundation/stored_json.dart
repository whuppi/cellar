import 'dart:convert';

/// How deep lists and maps may lie in each other in a stored record. No record
/// has more than a few levels, a field of a later build included.
const int _mostLevels = 256;

/// The value of the JSON text in [bytes], as storage holds it. Throws a
/// [FormatException] for bytes that hold none.
///
/// A text with more than [_mostLevels] levels is refused before it is decoded.
/// Compiled to JavaScript, a decoded value is built where it is first read, so
/// the stack would overflow there, far from this call.
Object? decodeStoredJson(List<int> bytes) {
  if (_isTooDeep(bytes)) {
    throw const FormatException('the text is nested too deep');
  }
  return jsonDecode(utf8.decode(bytes));
}

bool _isTooDeep(List<int> bytes) {
  var levels = 0;
  var inText = false;
  for (var i = 0; i < bytes.length; i++) {
    switch (bytes[i]) {
      case 0x5C when inText: // A backslash: the next byte is no end.
        i++;
      case 0x22: // A quotation mark.
        inText = !inText;
      case 0x5B || 0x7B when !inText: // An opening bracket or brace.
        if (++levels > _mostLevels) return true;
      case 0x5D || 0x7D when !inText:
        levels--;
    }
  }
  return false;
}
