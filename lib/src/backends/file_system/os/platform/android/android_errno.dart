import 'dart:ffi';

/// Lookups run once, on the first call of [androidErrno], so building a class
/// of another system never looks a symbol up.
final DynamicLibrary _process = DynamicLibrary.process();

/// The bionic accessor for the calling thread's `errno`: `__errno`. Null when
/// the library has no such accessor.
final Pointer<Int> Function()? _location = _process.providesSymbol('__errno')
    ? _process.lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
        '__errno',
      )
    : null;

/// The error number the last call of this thread left, read right after the
/// call; zero when the C library has no accessor for it.
int androidErrno() {
  final location = _location;
  return location == null ? 0 : location().value;
}
