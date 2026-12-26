import 'package:cellar/cellar.dart';

/// Each profile's objects under that profile's own wrapping key. A profile
/// that is locked has no entry in [unlocked], so nobody reads or writes its
/// objects.
final class ProfileKeys implements WrappingKeys {
  ProfileKeys(this.unlocked);

  /// The wrapping keys of the profiles that are unlocked now, by profile.
  final Map<String, WrappingKey> unlocked;

  // the storage key 'profile/dad/episodes/...' belongs to dad
  WrappingKey? _of(ObjectPlace place) {
    final parts = place.key.split('/');
    if (parts.length < 3 || parts.first != 'profile') return null;
    return unlocked[parts[1]];
  }

  @override
  WrappingKey? current(ObjectPlace place) => _of(place);

  // the id comes from the stored record, which another person can change:
  // answer only the wrapping key of the profile that owns the place
  @override
  WrappingKey? withId(String id, ObjectPlace place) {
    final wrappingKey = _of(place);
    return wrappingKey?.id == id ? wrappingKey : null;
  }
}
