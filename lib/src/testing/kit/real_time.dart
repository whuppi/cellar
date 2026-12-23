/// A clock this test does not own (a file's date, the browser's) must read
/// later than now. Longer is always right. [so] names the event the wait is
/// for.
Future<void> clockMovesOn(Duration atLeast, {required String so}) =>
    Future<void>.delayed(atLeast);
