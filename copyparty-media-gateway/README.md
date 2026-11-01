# Copyparty Media Gateway & On-Demand Audio/Video Processor

A self-hosted disposable file-sharing gateway and on-demand FFmpeg media processor built on top of [Copyparty](https://github.com/9001/copyparty). Designed for rapid temporary media sharing and direct HTTP streaming to picky media players (such as VRChat/Unity/AVPro players, smart TVs, and mobile browsers).

## Key Capabilities (v0.1)

* **Public Direct-Stream Playback**: Anonymous `GET`/`HEAD` read access for direct media links whilst directory listings and uploads require authentication.
* **Asynchronous FFmpeg MP4 Wrapping**: Background post-upload hook (`copyparty-vrchat-hook.sh`) converts uploaded audio (MP3/WAV/FLAC) into universal H.264 + AAC-LC faststart MP4 streams and losslessly remuxes H.264 MKV/MOV files.
* **Injected Web UI (`custom_ui.html`)**: Adds upload conversion controls and one-click direct-stream link helpers.
* **Automated 24-Hour Cleanup**: Systemd timer (`copyparty-prune.timer`) removes expired files and stale temporary outputs.

## Quick Start

1. Install Python 3 venv, FFmpeg, and `copyparty`.
2. Copy `copyparty-vrchat-hook.sh` and `copyparty-prune.sh` to `/usr/local/bin/` and make them executable.
3. Copy `copyparty.conf.example` to `copyparty.conf`, set `site` and `xff-src` for your reverse proxy, and secure with `chmod 600`.
4. Install `copyparty.service`, `copyparty-prune.service`, and `copyparty-prune.timer` under `/etc/systemd/system/`.
