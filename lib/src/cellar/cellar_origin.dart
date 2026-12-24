/// Internal — which constructor a `Cellar` was made with.
enum CellarOrigin {
  /// The one that builds the backends of the platform.
  platform,

  /// The one over the caller's backends.
  withBackends,
}
