import Testing

/// `ProcessRunnerTests`, `RunnerIntegrationTests`, and `FactStorePassTests` (and deleted it,
/// `FactStoreInitTests`) all spawn real subprocesses through the shared `ProcessRunner` and read (or, for the
/// launch-observer registry, are visible to) process-wide state it exposes: Swift Testing runs `@Suite`s
/// concurrently by default, and `.serialized` on a single suite only serializes the tests *inside* that suite
/// — it does nothing to stop two different suites from racing each other.
@Suite(.serialized)
enum ProcessGlobalStateTests {}
