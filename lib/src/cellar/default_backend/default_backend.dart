// Conditional re-export — picks the platform-correct implementation at
// compile time: dart:io on native, IndexedDB on the web.
//
// [Cellar.open] uses [initBackendForBucket] to build per-bucket
// raw backends; [initDefaultBackend] is the lower-level helper exposed
// via `package:cellar/backend.dart` for callers composing their
// own backend stacks (e.g. a remote store + local cache).

export 'default_backend_web.dart'
    if (dart.library.io) 'default_backend_io.dart';
