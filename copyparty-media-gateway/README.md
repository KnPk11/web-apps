# Copyparty Media Gateway & On-Demand Audio/Video Processor

A self-hosted disposable file-sharing gateway and on-demand FFmpeg media processor built on top of [Copyparty](https://github.com/9001/copyparty). Designed for rapid temporary media sharing and direct HTTP streaming to external players (such as VRChat/Unity/AVPro players, smart TVs, and mobile browsers).

## Key Capabilities (v0.2)

* **Proxy-Delegated Dual-Tier Auth (`owner` vs `pub`)**: Authentication is handled entirely by the reverse proxy (Caddy). Trusted LAN/VPN clients map to passwordless `owner`; external uploaders authenticate via Basic auth as `pub` and can only delete files uploaded from their own IP (`copyparty-pub-delete.sh` + `apply-uaxs-guard.py`).
* **Two Optional Background MP4 Modes** (source audio preserved untouched):
  * **Instant Stream-Copy MP4 (`convert-avpro`)**: Stream-copies compatible audio into a faststart MP4 in ~1 second for audio-only MP4 players (e.g. AVPro).
  * **Universal Cover-Art MP4 (`convert`)**: Encodes 1 fps H.264 Constrained Baseline artwork (embedded art or `default_cover.jpg`) with AAC-LC audio for strict players (Unity, mobile browsers).
* **Upload Race Protection**: Waits for `up2k` `.PARTIAL` files to finish before invoking FFmpeg.
* **Dynamic Per-Folder Auto-Expiry (`1 min – 7 days`)**: Owner UI sets a live folder retention policy (`copyparty-lifetime-policy.sh`) applied retroactively to all files; converted MP4s inherit their source's expiry clock in `up2k.db`.
