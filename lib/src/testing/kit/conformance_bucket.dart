/// The name of the bucket the suites build a stack for: what every `create`
/// receives, and the one bucket of a cellar that a check opens over the stack.
/// It is no bucket an application has by default, so a layer built for another
/// name is refused at once.
const String conformanceBucket = 'conformance';
