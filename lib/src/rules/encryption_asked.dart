import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';

/// What a backend with no encryption layer does with a write: nothing when
/// [options] does not ask for encryption, else [CapabilityMissingError] for
/// `encryption` naming [backend], before a byte is stored. A caller that asked
/// for an encrypted object is never given an unencrypted one.
void refuseEncryptionAsked(String key, WriteOptions options, String backend) {
  if (options.encrypt ?? false) {
    throw encryptionMissing(
      key,
      backend,
      needed: 'a write with encrypt: true needs an encryption layer',
    );
  }
}

/// The error for a call on [backend], which has no encryption layer, that
/// needs one for the reason [needed].
CapabilityMissingError encryptionMissing(
  String key,
  String backend, {
  required String needed,
}) => CapabilityMissingError(
  key: key,
  capability: 'encryption',
  backend: backend,
  needed: needed,
);
