/// The sizes of the IndexedDB store's rows, spelled once. Kept apart from the
/// store's web code so the format's readers run on the VM.
library;

/// The fixed size of one stored part: 4 MiB. Measured on the web bench:
/// 16 MiB wrote small objects three times slower in the first prototype, and
/// 4 MiB is the default the design was proven at.
const int bodyPartSize = 4 * 1024 * 1024;
