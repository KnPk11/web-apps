# Copyparty Media Gateway & On-Demand Audio/Video Processor

A self-hosted, disposable file-sharing gateway and on-demand FFmpeg media processor built on top of [Copyparty](https://github.com/9001/copyparty). Designed for rapid temporary media sharing and direct HTTP streaming to picky media players—such as **VRChat / Unity / AVPro world players**, smart TVs, mobile browsers, and external network players—without authentication barriers on playback links.

![Copyparty Media Gateway custom web UI preview](preview.jpg)

```text
                                  ┌────────────────────────────────────────────────────────┐
                                  │                      Media Host                        │
┌─────────────────────────┐       │   ┌────────────────────┐      ┌────────────────────┐   │
│         Client          │       │   │     Copyparty      │      │  Post-Upload Hook  │   │
│  (Browser / HTTP Player)│       │   │   (Python venv)    │─────▶│  (/usr/local/bin/  │   │
└────────────┬────────────┘       │   │      :3923         │      │   vrchat-hook.sh)  │   │
             │ HTTPS              │   └─────────┬──────────┘      └─────────┬──────────┘   │
             ▼                    │             │                           │              │
┌─────────────────────────┐  LAN  │             ▼                           ▼              │
│      Reverse Proxy      │───────┼──▶┌────────────────────────────────────────────────┐   │
│         (Caddy)         │       │   │                Media Storage                   │   │
└─────────────────────────┘       │   │   • Source audio & video uploads               │   │
                                  │   │   • Stitched mixes & wrapped faststart MP4s    │   │
                                  │   └────────────────────────────────────────────────┘   │
                                  └────────────────────────────────────────────────────────┘
```

## Key Capabilities

* **Public Direct-Stream Playback (`HTTP 206` Range Requests)**: Anonymous get-only (`g: *`) access lets external players (e.g. Unity/AVPro players like ProTV and USharpVideo, VLC, or smart TVs) stream direct media URLs immediately without exposing directory listings or upload controls.
* **Native Dual-Tier Auth (`owner` vs `pub`)**: Authentication is handled natively by Copyparty using `scrypt`-hashed credentials, `usernames` mode, and persistent `HttpOnly; Secure; SameSite=Strict` session cookies on both LAN and WAN:
  * **`owner`** (admin login): Full upload, move, delete, and folder-policy controls (with `copyparty-lifetime-policy.sh` additionally requiring a private/VPN source IP as defence in depth).
  * **`pub`** (shared visitor login): Can upload and rename, and can only delete files uploaded from their own IP address (`copyparty-pub-delete.sh` via `xbd` hook + `apply-uaxs-guard.py`).
* **Two Optional Background MP4 Wrapping Modes**: Source audio files are kept untouched; optional background FFmpeg hooks write an independent `song.mp4` beside the source:
  * **Instant Stream-Copy MP4 (`convert-avpro`)**: Stream-copies compatible audio straight into a faststart MP4 (`-map 0:a:0 -c:a copy`) with no video track—finishing an hour-long mix in ~1 second for players that accept audio-only MP4 containers (e.g. AVPro on PC & Quest).
  * **Universal Cover-Art MP4 (`convert`)**: Encodes a 1 fps H.264 Constrained Baseline still image (from embedded album artwork or `default_cover.jpg`, scaled to 1920×1080) with 192 kbps AAC-LC audio (`-movflags +faststart`) for strict players requiring both video and AAC tracks (e.g. Unity video players, mobile browsers, and cross-platform streams).
* **Lossless Container Remuxing**: Remuxes H.264 video streams from `.mkv` and `.mov` into faststart `.mp4` containers without re-encoding video.
* **Smart Multi-Track Batch Audio Stitching (`stitch-b64`)**:
  * Combines 2+ uploaded or selected tracks into a single continuous mix (`!Mix-YYYY-MM-DD-xxxxxx.mp3`)—or appends to an existing mix.
  * Inspects raw MP3 frame headers directly (avoiding per-file `ffprobe` overhead), stages matching tracks in `/dev/shm` tmpfs where RAM permits, and stream-copies identical sample-rate/channel tracks (`-c:a copy`).
  * Re-encodes only mismatched or lossless (WAV/FLAC) tracks in parallel across CPU cores (`libmp3lame`, selectable `fast` / `normal` / `best` quality) backed by a 500 MB LRU `encode-cache`.
  * Supports **browser-side ID3 `POPM` star-rating sorting & filtering** (skipping low-rated or unrated tracks *before* upload), configurable **silence gaps** (`0–60 s`), and **automatic hour-splitting** (`1`, `2`, or `3` hours—packing whole tracks without cutting mid-song).
* **Dynamic Per-Folder Auto-Expiry (`1 minute` – `7 days`)**: The `owner` UI sets a live folder retention policy (`copyparty-lifetime-policy.sh`) that retroactively applies to every existing and newly arrived file (tying generated MP4 expiry to its source audio's upload clock), enforced by a 1-minute systemd timer plus an hourly fallback pruner (`copyparty-prune.sh`).
* **Custom Browser UI (`custom_ui.html`)**: Injects upload confirmation options, multi-select right-click convert/stitch menus, a persistent bottom-corner progress bar, and one-click direct-stream URL badges.

---

## Engineering Notes & Design Decisions

This gateway evolved iteratively on constrained, low-power hardware (limited CPU, ~2 GB RAM, single flash disk). Several non-obvious engineering trade-offs shaped the implementation:

### 1. Eliminating Upload Race Conditions (`.PARTIAL` Guard & Locking)
Copyparty's `up2k` uploader reserves the final filename immediately whilst streaming chunks into `*.PARTIAL`. Firing FFmpeg on initial upload arrival opens an empty placeholder and fails. Both the browser poller and `copyparty-vrchat-hook.sh` wait until the `.PARTIAL` file vanishes and the source is non-empty, coordinated with per-output `flock` locks so overlapping requests cannot corrupt an in-progress encode.

### 2. Optimising Media Processing for Low-Power & Flash-Bound Hosts
* **Direct MPEG Frame-Header Parsing**: Spawning `ffprobe` for every file in a 60+ track batch takes ~20 seconds on low-power CPUs. The stitch hook parses ID3v2 synchsafe tags and validates two consecutive MPEG Layer III frame headers directly in Python (~0.18 s for 66 tracks), falling back to `ffprobe` only for non-MP3 or ambiguous inputs. Duration planning for hour-splits reads Xing/Info/VBRI tags (or multi-frame bitrate averages) rather than trusting the first frame's bitrate.
* **Majority-Shape Stream Copy + 500 MB LRU Cache**: Rather than re-encoding entire mixes, the hook picks the most common MP3 sample rate and channel count in each chunk and concatenates matching tracks losslessly (`-c:a copy`, preserving mixed bitrates as valid VBR MP3). Only mismatched or lossless (WAV/FLAC) tracks are re-encoded in parallel across CPU cores (`ThreadPoolExecutor`) snapped to the nearest standard MP3 bitrate, backed by a 500 MB LRU `encode-cache` keyed on source path, size, mtime, target shape, bitrate, and LAME quality level.
* **Dynamic `/dev/shm` RAM Staging**: Simultaneously reading dozens of tracks and writing a 500 MB output mix to the same flash device bottlenecks I/O. Before concatenation, the hook budgets `min(MemAvailable, tmpfs_free) - 128 MB` to stage a leading run of inputs in `/dev/shm`, seamlessly leaving remaining files on disk when RAM is tight.
* **1-Minute H.264 Still Loop-Copy**: Encoding a static 1080p cover across an hour-long mix wastes CPU, yet stretching a single video frame breaks seeking and early-stops playback in strict players. Full MP4 mode encodes 60 seconds of 1 fps H.264 Constrained Baseline once (`-tune stillimage -preset ultrafast`) and stream-copies it with a finite `-stream_loop` and `-t` matching the exact audio length.
* **Pipeline & Scheduling Hygiene**: Multi-chunk loops load the entire chunk plan into memory (`mapfile`) before running FFmpeg with `-nostdin </dev/null` (preventing FFmpeg from consuming the shell loop's stdin), whilst background encodes run at `nice 15` so the web server stays responsive.

### 3. Database-Consistent Retention & Defensive Runtime Guards
* **Inherited Expiry Clocks (`up2k.db`)**: Copyparty expires files when `at < now - volume_lifetime`. Dynamic folder retention (`1 min – 7 days`) works by deterministically backdating `at = arrival_mt + policy - volume_lifetime`, and generated MP4s/stitched mixes inherit their source's clock so derived outputs never outlive the originals.
* **Self-Healing Runtime Patches**: `apply-uaxs-guard.py` patches `authsrv.py` so `xbd` permission lookups for proxy-injected IdP accounts and internal expiry jobs return no rights instead of raising `KeyError` (HTTP 500). `copyparty-rescan-guard.py` (`ExecStartPre`) guards `up2k.py` so a file disappearing mid-expiry cannot crash the background rescan thread and wedge subsequent uploads.

### 4. Defence-in-Depth Auth & Client-Side Efficiency
* **Native Cookie Auth + `g: *` + Proxy-Only Firewall**: Copyparty stores `scrypt`-hashed `username:password` credentials for `owner` and `pub` and enforces login on directory listings even on the LAN, whilst `g: *` keeps direct playback links streamable anonymously. Restricting port `3923` to the reverse proxy IP prevents direct LAN bypasses and `X-Forwarded-For` spoofing, and `copyparty-lifetime-policy.sh` still verifies a private/VPN client IP before allowing `owner` to alter global retention or stitch defaults.
* **Pre-Upload ID3 Rating Filtering**: `custom_ui.html` parses ID3v2 `POPM` frames directly in the browser so low-rated or unrated tracks are dropped *before* uploading, saving both bandwidth and server disk writes.
* **Non-Guessable Links & Storage Floor**: Auto-generated mixes use a cryptographically random 6-character suffix (`!Mix-YYYY-MM-DD-xxxxxx`), and `df: 2` reserves free disk headroom so uploads cannot exhaust the root filesystem.

---

## Repository Files

| File | Purpose |
| :--- | :--- |
| `copyparty.conf.example` | Sanitised server configuration template (native `scrypt` auth, `g: *`, `e2d`, hooks, `html_head`) |
| `custom_ui.html` | Injected frontend UI (upload options, ID3 rating filter, context menus, progress bar) |
| `copyparty-vrchat-hook.sh` | Asynchronous FFmpeg hook for MP4 wrapping, container remuxing, and batch stitching |
| `copyparty-lifetime-policy.sh` | Dynamic folder retention policy, stitch defaults, and live progress endpoint |
| `copyparty-pub-delete.sh` | `xbd` hook restricting `pub` deletions to the original uploader's IP |
| `copyparty-pub-lifetime.sh` | Helper for public upload lifetime enforcement |
| `copyparty-prune.sh` | Hourly fallback retention & orphan `.tmp`/`.PARTIAL` cleanup script |
| `apply-uaxs-guard.py` | Patch preventing `KeyError` HTTP 500 on IdP/internal accounts during `xbd` lookups |
| `copyparty-rescan-guard.py` | `ExecStartPre` guard protecting the background scanner against missing files |
| `default_cover.jpg` | Fallback 1920×1080 cover artwork for tracks without embedded art |
| `copyparty*.service` / `.timer` | Systemd service and timer units for the server, lifetime policy, and hourly prune |

---

## Quick-Start Installation

### 1. Dependencies & Directories
```bash
sudo apt update && sudo apt install -y python3 python3-venv ffmpeg fonts-dejavu-core
sudo mkdir -p /opt/copyparty /opt/copyparty/media-drop
python3 -m venv /opt/copyparty/venv
/opt/copyparty/venv/bin/pip install --upgrade pip copyparty
```

### 2. Deploy Hooks, UI & Config
1. Copy `copyparty-vrchat-hook.sh`, `copyparty-lifetime-policy.sh`, `copyparty-pub-delete.sh`, `copyparty-pub-lifetime.sh`, `copyparty-prune.sh`, and `copyparty-rescan-guard.py` to `/usr/local/bin/` and mark them executable (`chmod +x`).
2. Copy `custom_ui.html` and `default_cover.jpg` into your Copyparty working directory (updating paths at the top of the hooks and systemd units if you use a directory other than `/opt/web-apps-private/copyparty`).
3. Copy `copyparty.conf.example` to `copyparty.conf`, set `site`, `xff-src` (your reverse proxy IP), `ah-salt`, and `scrypt`-hashed `[accounts]` (`printf '%s\n' "owner:<PASSWORD>" | copyparty --ah-alg scrypt --ah-salt <SALT> --ah-gen -`), then secure with `chmod 600`.
4. Run `apply-uaxs-guard.py` against your venv's `copyparty/authsrv.py` (re-run after Copyparty upgrades—still needed for Copyparty's internal expiry scanner account).
5. Firewall TCP port `3923` on the media host so only the reverse proxy IP can connect.
6. Install and enable `copyparty.service`, `copyparty-lifetime.timer`, and `copyparty-prune.timer` in `/etc/systemd/system/`.

### 3. Reverse Proxy Pattern (Caddy Example)
```caddyfile
media.example.com {
    # 1. Anonymous direct media playback via copyparty's g:* permission (HTTP 206 Range requests)
    @public_media {
        method GET HEAD
        path_regexp (?i)\.(mp3|mp4|m4a|aac|flac|ogg|opus|wav|mkv|webm|mov|avi|m4v|jpg|jpeg|png|gif|webp)$
    }
    handle @public_media {
        reverse_proxy <BACKEND_HOST>:3923 {
            header_up Host {host}
            header_up X-Real-IP {remote_host}
            # Under g:*, missing files return 403/404; return plain 404 to video players
            @missing status 403 404
            handle_response @missing {
                respond "Not found" 404
            }
        }
    }

    # 2. All UI, listings, uploads, and admin actions handled by Copyparty native accounts
    handle {
        reverse_proxy <BACKEND_HOST>:3923 {
            header_up Host {host}
            header_up X-Real-IP {remote_host}
        }
    }
}
```

---

## Verification

Verify HTTP 206 byte-range support required by streaming media players:

```bash
curl -i -r 0-1023 https://media.example.com/example.mp4
```

Expected response headers include `HTTP/2 206 Partial Content`, `accept-ranges: bytes`, and `content-range: bytes 0-1023/<TOTAL_SIZE>`.
