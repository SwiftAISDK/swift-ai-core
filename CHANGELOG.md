# Changelog

## 2.0.0

- Expose video frames on realtime clients, decode generated file text, preserve per-image MIME types and add tagged value persistence, native type validation and retry metadata for streaming transcription failures. Add direct realtime connections, tracked commands and a streaming binary JSON scanner.
  Compatibility: Exhaustive switches over AIRealtimeClientEvent must handle inputVideoAppend. LanguageStreamPart adds resetStep for a retracted attempt. Rebuild dependent packages with SwiftAI core 2.0.0.
