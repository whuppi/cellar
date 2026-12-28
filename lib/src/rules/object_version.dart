import 'package:cellar/src/contract/object_info.dart';

/// Whether [now], what a store says of a key, is the version of the object that
/// it described as [before].
///
/// The etags decide. A store that keeps none is compared in all it says: the
/// sizes, the time, the content type, the metadata and the seal entry in it,
/// which every encrypted write makes anew. A version of the same length with
/// the same metadata, written in the same tick of the store's clock, is not
/// told apart.
bool isSameVersion(ObjectInfo before, ObjectInfo now) =>
    before.etag != null && now.etag != null
    ? now.etag == before.etag
    : now == before;
