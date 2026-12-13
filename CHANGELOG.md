# Changelog

## 1.10.0

- Add message summaries, exchange grouping and validation, tool output rewriting, fingerprints, usage accumulation and speech format inference. Share the stream opening retry budget across HTTP and early provider failures. Attach provider options to image input files and keep realtime sends serialized after failures.
  Compatibility: Existing AIMessage and ImageInputFile initializers are preserved. Retryable failures before output now use the configured request retry policy. Explicit stream retries retain their separate budget.
