/// The bare names an encrypted object carries from the older layout, and the one
/// rule that reads them. Frozen: a store born before 2.0.0 keeps them, and
/// nothing outside this folder reads them.
library;

import 'package:cellar/src/format/specs/encryption/format_1_0.dart'
    show encryptedName1_0, originalSizeName1_0;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaEncrypted;

/// Whether the bare encryption name of the older layout makes [metadata] an
/// encrypted object: no `cellar.encrypted`, a store born before 2.0.0, and the
/// bare name set to `'true'`.
bool isBareEncrypted(Map<String, String> metadata, int storeBorn) =>
    metadata[metaEncrypted] == null &&
    storeBorn == 1 &&
    metadata[encryptedName1_0] == 'true';

/// The bare plaintext size of an object [isBareEncrypted] holds, else null.
String? bareOriginalSize(Map<String, String> metadata, int storeBorn) =>
    isBareEncrypted(metadata, storeBorn) ? metadata[originalSizeName1_0] : null;

/// Whether [name] is one of the bare names of the older layout.
bool isBareName(String name) =>
    name == encryptedName1_0 || name == originalSizeName1_0;
