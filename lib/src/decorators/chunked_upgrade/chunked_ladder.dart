/// The chunk old-format ladder: the list of readers and the one doorway the
/// engine may reach them through.
library;

import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/from_1/chunked_from_1_reader.dart';

/// Every registered old chunk-layout reader, oldest first.
const List<OldChunkReader> chunkedReaders = [ChunkedFrom1Reader()];

/// Opens the reader that serves the old chunk layout of a plain store.
///
/// A plain `StorageBackend` has no transaction or cheap layout probe, so the
/// single registered reader serves the old store directly.
OldChunkReader openChunkedReader() => chunkedReaders.first;
