/// The 32-bit FNV-1a hash of [key], over its UTF-16 code units.
///
/// It gives the same number for the same key on the VM, in a browser and in
/// every run, which `String.hashCode` does not promise: the bits it selects
/// are saved and loaded again. The state is two 16-bit halves, so no
/// intermediate value passes 2^27 and a browser, which holds an integer as a
/// double, loses nothing.
int keyHash(String key) {
  var high = 0x811C;
  var low = 0x9DC5;
  for (var i = 0; i < key.length; i++) {
    low ^= key.codeUnitAt(i);
    // (high * 2^16 + low) * 0x01000193 modulo 2^32, with 0x01000193 =
    // 0x0100 * 2^16 + 0x0193: the high half of the prime times the high half
    // of the state is a multiple of 2^32 and drops out.
    final product = low * 0x0193;
    high = (high * 0x0193 + low * 0x0100 + product ~/ 0x10000) & 0xFFFF;
    low = product & 0xFFFF;
  }
  return high * 0x10000 + low;
}
