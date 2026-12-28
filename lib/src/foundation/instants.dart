/// A stored number as an instant. A [DateTime] throws an `ArgumentError` for a
/// number it cannot hold, and a stored number can be any: every parser of a
/// record asks here, and says itself what a number that is no instant means.
library;

/// The furthest instant a [DateTime] can hold, in milliseconds.
const int _latestMillis = 8640000000000000;

/// The instant [milliseconds] after 1970 in UTC, or null when no [DateTime]
/// holds it.
// Not by `abs`: the least 64-bit integer is its own.
DateTime? instantOfMillis(int milliseconds) =>
    milliseconds >= -_latestMillis && milliseconds <= _latestMillis
    ? DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true)
    : null;

/// The instant [microseconds] after 1970 in UTC, or null when no [DateTime]
/// holds it.
DateTime? instantOfMicros(int microseconds) =>
    microseconds >= -_latestMillis * 1000 &&
        microseconds <= _latestMillis * 1000
    ? DateTime.fromMicrosecondsSinceEpoch(microseconds, isUtc: true)
    : null;
