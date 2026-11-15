# Copyparty Media Gateway & On-Demand Audio/Video Processor

A self-hosted disposable file-sharing gateway and on-demand FFmpeg media processor built on top of [Copyparty](https://github.com/9001/copyparty). Designed for rapid temporary media sharing and direct HTTP streaming to external players (such as VRChat/Unity/AVPro players, smart TVs, and mobile browsers).

## Key Capabilities (v0.3)

* **Proxy-Delegated Dual-Tier Auth (`owner` vs `pub`)**: Reverse-proxy IdP authentication with passwordless LAN/VPN `owner` access and IP-scoped `pub` deletes (`copyparty-pub-delete.sh` + `apply-uaxs-guard.py`).
* **Two Optional Background MP4 Modes**: Instant audio-only stream-copy MP4 (`convert-avpro`) and universal 1080p cover-art H.264 + AAC-LC MP4 (`convert`), plus lossless H.264 MKV/MOV faststart remuxing.
* **Smart Multi-Track Batch Audio Stitching (`stitch-b64`)**:
  * Combines 2+ uploaded or selected tracks into a single continuous mix (`!Mix-YYYY-MM-DD-xxxxxx.mp3`) via upload checkboxes or right-click menu, with optional append-to-existing-mix support.
  * Stream-copies MP3 tracks matching the majority sample rate and channel count (`-c:a copy`) and re-encodes only mismatched or lossless tracks in parallel across CPU cores.
  * Generates non-guessable random suffixes for automatic mix filenames.
* **Dynamic Per-Folder Auto-Expiry (`1 min – 7 days`)**: Live folder retention policy (`copyparty-lifetime-policy.sh`) with inherited `up2k.db` expiry clocks and hourly fallback pruning.
