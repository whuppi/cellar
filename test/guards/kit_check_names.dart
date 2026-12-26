import 'package:cellar/testing.dart';

Never _noBackend() => throw StateError('a suite names its checks alone');

Never _noStack(String bucket) => _noBackend();

/// The names of the checks of six public suites, in order, one
/// `suite<TAB>name` line each. The suites are declared, never run.
List<String> kitCheckNames() {
  final lines = <String>[];
  void add(String suite, List<ContractCheck> checks) {
    for (final check in checks) {
      lines.add('$suite\t${check.name}');
    }
  }

  add(
    'StorageBackendConformance',
    StorageBackendConformance(create: _noStack).checks,
  );
  add('ConditionsConformance', ConditionsConformance(create: _noStack).checks);
  add(
    'SameKeyConformance',
    SameKeyConformance(
      create: _noStack,
      serialisesStreams: false,
      reportsProgress: true,
    ).checks,
  );
  add('IdentityConformance', IdentityConformance(create: _noStack).checks);
  add(
    'ObjectEncryptorConformance',
    const ObjectEncryptorConformance(
      create: _noBackend,
      encryptionKey: 'one',
      otherEncryptionKey: 'two',
    ).checks,
  );
  add(
    'CipherSuiteConformance',
    const CipherSuiteConformance(create: _noBackend).checks,
  );
  return lines;
}
