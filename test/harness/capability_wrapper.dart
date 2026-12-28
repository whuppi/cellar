import 'package:cellar/backend.dart';

/// A decorator of a test's own, built on [ForwardingBackend]: it offers what
/// its inner backend offers only when [passesOn] is true, and nothing
/// otherwise, as a third party's wrapper that does not know the capabilities
/// would.
class CapabilityWrapper extends ForwardingBackend {
  CapabilityWrapper(super.inner, {this.passesOn = false});

  /// Whether the wrapper offers its inner backend's capabilities.
  final bool passesOn;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = passesOn
      ? BackendCapabilities(
          volumes: inner.capabilities.volumes,
          mover: inner.capabilities.mover,
          storedBytes: inner.capabilities.storedBytes,
          conditions: inner.capabilities.conditions,
          encryption: inner.capabilities.encryption,
          otherWriters: inner.capabilities.otherWriters,
          verifier: inner.capabilities.verifier,
          materializer: inner.capabilities.materializer,
          persistence: inner.capabilities.persistence,
          leftovers: inner.capabilities.leftovers,
          ageStamps: inner.capabilities.ageStamps,
          clearer: inner.capabilities.clearer,
          keyLocks: inner.capabilities.keyLocks,
          storeAccess: inner.capabilities.storeAccess,
        )
      : super.capabilities;
}
