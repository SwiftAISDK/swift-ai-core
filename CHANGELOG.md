# Changelog

## 1.8.0

- Bound native incremental SSE and expose stream-specific limits and typed failure with HTTP-body cancellation. Add typed text-loop completion and call-scoped warnings. Preserve steering receipts after stop, abort, or error and allow prepare-step metadata changes. Retain ordered simulated reasoning, and redact provider-owned request credentials from telemetry while preserving application data and errors. Reviewed npm @ai-sdk/provider-utils 5.0.83 to 5.0.85 and ai 7.0.179 to 7.0.184. Offline validation passed with 56 owning packages, 3839 reported owning tests, 1761 compatibility tests and 55 tooling tests. The source audit records matching-release changes and retained coverage gaps. Paid provider calls were skipped.
  Compatibility: Additive typed completion and per-call warning handlers. Existing selectors remain available. SSE parsing applies a 64 MiB default, with explicit limits for providers and custom transports.
