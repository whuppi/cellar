/// The refusal for a system cellar does not claim.
library;

/// Throws the error for [system], a system cellar has no file system for,
/// naming the system and pointing to the support document.
Never unsupportedSystem(String system) {
  throw UnsupportedError(
    'cellar has no file system for $system; '
    'see docs/SUPPORT.md for the systems it supports',
  );
}
