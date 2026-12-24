/// The whole number in a value read from JavaScript, or null when it is not
/// one.
///
/// `JSObject.dartify()` turns a JavaScript number into a [double] on
/// dart2wasm and into its integral [int] on dart2js, so a number read from a
/// dartified value is checked through here. On dart2js every number answers
/// yes to `is double`, `Infinity` included, so the double checks run first: a
/// finite whole double within ±2^53 is the integer it names, the range a
/// JavaScript number states exactly. A fraction, NaN, infinity, a larger
/// magnitude or a non-number is null; an [int] is itself.
int? wholeNumberOf(Object? value) {
  if (value is double) {
    if (!value.isFinite) return null;
    if (value != value.truncateToDouble()) return null;
    if (value.abs() > 9007199254740992.0) return null;
    return value.toInt();
  }
  if (value is int) return value;
  return null;
}
