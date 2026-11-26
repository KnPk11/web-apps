# Copyparty Media Gateway & On-Demand Audio/Video Processor

A self-hosted disposable file-sharing gateway and on-demand FFmpeg media processor built on top of [Copyparty](https://github.com/9001/copyparty). Designed for rapid temporary media sharing and direct HTTP streaming to external players (such as VRChat/Unity/AVPro players, smart TVs, and mobile browsers).

## Key Capabilities (v0.4)

* **Proxy-Delegated Dual-Tier Auth (`owner` vs `pub`)** and **Dynamic Per-Folder Auto-Expiry (`1 min – 7 days`)** with `copyparty-rescan-guard.py` protecting the background `up2k` scanner against missing files.
* **Optimised MP4 Wrapping**:
  * Instant audio-only stream-copy MP4 (`convert-avpro`).
  * Universal H.264 cover + AAC-LC MP4 (`convert`) using a 1-minute still-image loop-copy (`-stream_loop` + `-t`) to avoid re-encoding static frames across long mixes.
* **High-Efficiency Multi-Track Batch Stitching**:
  * Direct Python MPEG Layer III frame-header parsing (eliminating slow per-track `ffprobe` spawns).
  * 500 MB LRU `encode-cache` reusing previously re-encoded odd tracks across stitches.
  * Nearest-bitrate snapping and owner-selectable LAME quality (`fast` / `normal` / `best`) plus configurable inter-track silence (`0–60 s`).
  * Dynamic `/dev/shm` tmpfs RAM staging to avoid flash I/O contention during concatenation.
  * Persistent bottom-corner progress bar tracking remaining tracks to convert across tab refreshes.
