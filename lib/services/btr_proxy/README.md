# BTR proxy provenance

This directory is PiliWave's GPL-3.0 implementation of an Android online-VOD loopback proxy. Its architecture and behavioral requirements were adapted from `nishuodedui1145-del/PiliPlus@btr` at commit `e133cd90fe3a518aa986e58145912d21bfe8706f`, which is also GPL-3.0. The multi-Range concept was inspired by Bilibili-thread-ripper, licensed under MIT; no JavaScript source was copied.

The repository-level `LICENSE` applies. Live playback, local-file playback, and offline downloads are intentionally outside this module.

This is a small BTR-core MVP, not feature parity with the reference branch. It
implements an authenticated loopback proxy with ordered concurrent byte ranges,
strict range validation, cancellation, and direct-player fallback integration.
It does not implement the reference CDN pool/racer, adaptive concurrency, SIDX
planning, or proxy re-attachment behavior.
