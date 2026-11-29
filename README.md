<div align="center">

# 🎬 TorBox Media Server

**A single-command, zero-storage personal streaming setup - powered by TorBox cloud.**

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Docker](https://img.shields.io/badge/Requires-Docker-blue?logo=docker)](https://docs.docker.com/get-docker/)
[![TorBox](https://img.shields.io/badge/Powered%20by-TorBox-orange)](https://torbox.app)

</div>

> **Your request → TorBox finds & stores → You stream. Zero local storage.**

A single script that installs, configures, and runs a complete debrid-powered media server using Docker. **No media is stored locally** - everything streams from [TorBox](https://torbox.app)'s cloud. Think of it as your own personal Netflix where *you* decide what's available, backed by TorBox's cloud download and cache infrastructure.

*Disclaimer: This is an independent open-source project and is not affiliated with or endorsed by TorBox. This project does not condone or allow piracy; users are solely responsible for ensuring they have the legal right to access and stream any content.*

## ⚡ Quick Start

### Linux

```bash
git clone https://github.com/Screenmax1234/torbox-media-center.git
cd torbox-media-center
bash setup.sh
```

#### Alpine Linux / Alpine Docker LXC

Alpine is supported through the separate `setup-alpine.sh` entry point. It
installs the Alpine packages required by the stack, enables and starts Docker
with OpenRC, checks Docker Compose v2 and FUSE, then passes all options to the
same main installer used on other Linux distributions:

```bash
git clone https://github.com/Screenmax1234/torbox-media-center.git
cd torbox-media-center
TORBOX_API_KEY="your-api-key" bash setup-alpine.sh --yes
```

For Silo with GPU transcoding, pass `/dev/dri` through to the Alpine VM/LXC:

```bash
TORBOX_API_KEY="your-api-key" TORBOX_MEDIA_SERVER=silo bash setup-alpine.sh --yes
```

If the host has no render device, use `TORBOX_SILO_GPU=none` for CPU-only Silo.
The Alpine wrapper requires `apk`, OpenRC, Docker, Docker Compose v2, and
`/dev/fuse`. In a Proxmox LXC, enable nesting/keyctl and pass through both
`/dev/fuse` and `/dev/dri` when hardware transcoding is needed. Running the
wrapper as root is recommended for an Alpine Docker LXC; when run as another
user it uses `sudo` for the host setup and installer handoff. The wrapper does
not replace the normal `setup.sh`; it only prepares Alpine-specific host
dependencies and then delegates to it. The same `TORBOX_ENABLE_AIOSTREAMS`,
Usenet, cache, and `TORBOX_AIOSTREAMS_BASE_URL` options documented below work
through this wrapper. On non-Alpine systems, use `setup.sh`.

For unattended installs:

```bash
TORBOX_API_KEY="your-api-key" TORBOX_MEDIA_SERVER="plex" bash setup.sh --yes
```

### Silo server (Linux, including Android TV)

Silo is a first-class media-server choice in the main installer. For a new
installation, use one command:

```bash
TORBOX_API_KEY="your-api-key" TORBOX_MEDIA_SERVER="silo" bash setup.sh --yes
```

The installer creates the full TorBox/*arr stack, Silo's persistent database,
read-only TorBox media mounts, and `/dev/dri` passthrough for Intel/AMD
transcoding. Silo opens at `http://SERVER-IP:8090`. It requires Docker Compose
2.24+ and a render device; set `TORBOX_SILO_GPU=none` only for a CPU-only trial.
On a fresh Silo database, the installer also creates the admin account and
Movies/TV libraries through Silo's documented API. The generated credentials
are printed after setup and can be viewed later with `./manage.sh keys`.
The Requests plugin and Android TV client are installed/enabled separately in
Silo's administrator interface, as documented in [docs/SILO.md](docs/SILO.md).

To add Silo to an existing working Plex/Jellyfin installation, use the same
central script and preserve the current media server:

```bash
TORBOX_ENABLE_SILO=true TORBOX_SILO_GPU=dri bash setup.sh --yes
```

The rerun preserves API keys, credentials, Silo's encryption key and database,
and the existing media server. It validates the new Compose files before
restarting the stack. The older `add-silo.sh` command remains as a backwards
compatible safe add-on for installations that should not run a full update.

Read [the Silo guide](docs/SILO.md) for Android TV discovery and requests,
transcoding verification, automatic import scanning, ports and backups. Silo is
prerelease software; its database key must be saved separately and never
regenerated.

### Optional AIOStreams and Usenet

AIOStreams is an optional service in the same Compose deployment. It is based
on the upstream `ghcr.io/viren070/aiostreams:latest` image and is disabled by
default, so existing TorBox-only installations do not gain extra containers or
privileges.

Enable it interactively by running `bash setup.sh` and answering **yes** when
asked about AIOStreams. For an unattended install:

```bash
TORBOX_API_KEY="your-key" \
TORBOX_ENABLE_AIOSTREAMS=true \
TORBOX_AIOSTREAMS_USENET_MODE=both \
TORBOX_USENET_HOST="news.newshosting.com" \
TORBOX_USENET_PORT=563 \
TORBOX_USENET_USER="your-newshosting-user" \
TORBOX_USENET_PASS="your-newshosting-password" \
TORBOX_NEWZNAB_URL="https://your-indexer.example/api" \
TORBOX_NEWZNAB_API_KEY="your-indexer-key" \
bash setup.sh --yes
```

The workflow choices are:

| Mode | Behavior |
|---|---|
| `both` | Direct AIOStreams/Stremio streaming plus an AIOStreams SABnzbd-compatible client for Radarr/Sonarr. |
| `direct` | Direct AIOStreams/Stremio streaming only. No FUSE mount is added. |
| `arr` | Radarr/Sonarr use AIOStreams as a Usenet download client. Releases are imported as symlinks, so media bytes are streamed on demand. |

In `both` or `arr` mode, the installer adds `/dev/fuse`, `SYS_ADMIN`, shared
mount propagation, and the `/mnt/aiostreams` library mount to AIOStreams,
Radarr, Sonarr, and the selected media server. The TorBox mount remains at
`/mnt/torbox-media`; the two providers do not share a mount or overwrite each
other.

Hardware transcoding remains configured separately for the selected media
server: `TORBOX_HW_ACCEL=intel|amd|nvidia` controls Plex/Jellyfin, and Silo's
GPU mode passes `/dev/dri` when `TORBOX_SILO_GPU=dri`. AIOStreams itself serves
the stream and does not replace that media-server transcoder.

AIOStreams is available at `http://SERVER-IP:3000` by default. The installer
uses the host's detected LAN address for generated addon links when it can;
set `TORBOX_AIOSTREAMS_BASE_URL` explicitly if the address is dynamic or you
are using a reverse proxy. Its generated login is stored in the installed
private `.env` and can be viewed with:

```bash
cd torbox-media-server
./manage.sh keys --show-secrets
```

For Android TV, install the [AIOStreams Android/TV app](https://docs.aiostreams.viren070.me/apps/android)
or open its web app and sign in to the LAN URL. Open `/stremio/configure` on
that same URL to create the Stremio addon configuration. AIOStreams can play
its own Usenet streams directly, so this path does not require Plex, Jellyfin,
or Silo.

The installer defaults AIOStreams' segment disk cache to `0`, so media bytes
are streamed without a local media cache. Interactive setup asks for a cache
size in bytes; unattended installs can set
`TORBOX_AIOSTREAMS_CACHE_BYTES` (for example `2147483648` for 2 GiB) if faster
repeat playback or seeking is more important than keeping disk use near zero.

The Newshosting provider can be entered during setup or later under
**AIOStreams → Usenet → Providers**. Newznab/AltHub details are saved locally
when supplied, but AIOStreams indexer addons are configured under
**AIOStreams → Addons → Newznab** because those addon profiles live in its
database. For external Stremio clients, set `TORBOX_AIOSTREAMS_BASE_URL` to a
reachable LAN hostname or HTTPS URL. For a domain, put a reverse proxy such as
Caddy or Nginx Proxy Manager in front of `http://aiostreams:3000`, enable HTTPS,
and set the base URL to that HTTPS address. For a home server, a Cloudflare
Tunnel can publish the same internal service without port forwarding: create a
cloudflared tunnel, add a Published Application route to `http://aiostreams:3000`,
then set the public HTTPS URL in the installed `.env` as `AIOSTREAMS_BASE_URL`
and restart the stack (or rerun `setup.sh` with `TORBOX_AIOSTREAMS_BASE_URL`).
`--refresh-management` only regenerates `manage.sh`; it does not change runtime
URLs. Keep the tunnel token private, and keep the raw Compose admin ports behind
your firewall.

### Optional NZBHydra2 indexer aggregator

NZBHydra2 is an optional self-hosted web service for aggregating Usenet
indexers. It is independent of Decypharr: Decypharr remains the SABnzbd-style
download client, while NZBHydra2 supplies searchable NZB results. Enable it
during a new install or rerun:

```bash
TORBOX_ENABLE_NZBHYDRA=true bash setup.sh
```

For an existing running installation, add only NZBHydra2 without recreating
the current stack:

```bash
cd /root/torbox-media-center
git pull --ff-only
bash setup-fixed.sh --add-nzbhydra /root/torbox-media-center/torbox-media-server
```

The add-on creates a persistent `configs/nzbhydra` directory, pulls the latest
stable LinuxServer image, validates the combined Compose files, and starts only
the `nzbhydra` service. Existing Silo, Decypharr, *arr databases and media data
are left in place. The default LAN URL is `http://SERVER-IP:5076`; override it
with `TORBOX_NZBHYDRA_PORT`.

After first start, open the NZBHydra2 web UI and add your indexers there. Then
add NZBHydra2 to Prowlarr as a **Newznab** indexer using the API URL and key
shown by NZBHydra2. Sync Prowlarr to Radarr and Sonarr. Keep NZBHydra2 and its
indexer credentials behind your LAN firewall; do not publish it directly to
the internet.

### Optional Listseerr list automation

[Listseerr](https://github.com/guillevc/listseerr) is the recommended way to
grow a library from curated or dynamic lists. It reads MDBList, Trakt, StevenLu
or AniList sources and submits new titles to Seerr. The normal download path
remains unchanged:

```text
MDBList/Trakt/StevenLu/AniList lists
        -> Listseerr
        -> Seerr requests
        -> Radarr
        -> Prowlarr/NZBHydra -> Decypharr -> Usenet/TorBox
        -> Silo
```

Listseerr stores only its database and configuration under
`configs/listseerr`; movie bytes still follow the existing zero-local-storage
path. On an existing installation, remove the old SuggestArr container first,
then add Listseerr:

```bash
cd /root/torbox-media-center
git pull --ff-only
bash setup-fixed.sh --remove-suggestarr /root/torbox-media-center/torbox-media-server
bash setup-fixed.sh --add-listseerr /root/torbox-media-center/torbox-media-server
```

The add-on validates the combined Compose files, pulls the latest stable
`ghcr.io/guillevc/listseerr:latest` image, and starts only Listseerr. It does
not restart or recreate the working media stack. The default UI is
`http://SERVER-IP:3001`; set `TORBOX_LISTSEERR_PORT` before the add-on if that
port is already in use. Complete its setup in the UI:

1. Add Seerr at `http://seerr:5055` (the container-to-container address) and
   paste Seerr's API key. Use `http://SERVER-IP:5055` only when configuring
   from outside Docker.
2. Add your MDBList API key and one or more lists. Trakt, StevenLu and AniList
   adapters are also available when you prefer them.
3. Set each source's maximum items per run and use a cron such as
   `0 * * * *` for hourly processing. For roughly eight requests per hour,
   use several lists with two or three items each, or one randomized list with
   a small per-run limit.
4. Make sure Seerr automatically approves requests for the user you select if
   you want a zero-click queue. Radarr's quality profile and indexer results
   still decide whether a release is actually downloaded.

Listseerr's `maxItems` value is a per-run fetch cap, not pagination. Re-running
the same static list can therefore return no new titles after its entries have
been requested. Use randomized MDBList sorting, large candidate lists, or
several genre/year lists to keep the queue moving. The central management
script includes `listseerr` in `urls`, `status`, `health`, `logs`, `shell`, and
image updates. The installer generates a 64-character encryption key and keeps
it in the private installed `.env` so the Listseerr database remains readable
after upgrades.

SuggestArr is retained only as a backwards-compatible legacy add-on. Remove
it from an existing install with:

```bash
bash setup-fixed.sh --remove-suggestarr /root/torbox-media-center/torbox-media-server
```

The command removes its container, profile and Compose overlay while preserving
`configs/suggestarr` and a private backup. Delete that directory manually only
after you are sure its old history is no longer needed.

OverCrawller was not used as a dependency because a maintained upstream project
could not be verified. Listseerr has an active upstream project, documented
Docker deployment, GUI scheduling, and adapters for MDBList, Trakt, StevenLu
and AniList. SuggestArr remains available only for legacy installs.

### Optional Silo watch-history discovery

If you want the library to grow automatically, the repository includes an
optional scheduler that follows the movies a viewer has watched in Silo and
asks Radarr to add similar movies. It uses Silo's Jellyfin-compatible API on
port `8097`, then follows the normal Radarr → Prowlarr/NZBHydra →
Decypharr/Usenet or TorBox path. AIOStreams is not enabled or required.

Enable it on an existing Silo installation with:

```bash
cd /root/torbox-media-center
git pull --ff-only
bash setup-fixed.sh --add-silo-discovery /root/torbox-media-center/torbox-media-server
```

The add-on asks for a Silo/Jellyfin-compatible account. A normal viewer
account is preferred; the Silo administrator also works if that account can
see the movie library. If Silo rejects the plain account name, enter its
compatibility identity as `username#profile` (for example `admin#admin`). The
account must have watched movies in its history.
The add-on writes the credentials only to the installed mode-600 `.env`,
creates `configs/silo-discovery/state.json`, and enables a systemd timer. It
does not restart Docker or regenerate the Silo database.

The defaults are **up to 8 movies per hour** and **192 per day**. Each run
reads the most recent watched movies, requests similar titles, ignores movies
already present in Radarr, and adds at most the remaining hourly allowance with
`searchForMovie=true`. Radarr's selected quality profile controls whether a
release is eligible; set `SILO_DISCOVERY_QUALITY_PROFILE` to the exact profile
name if `Any` is not your preferred profile. The default Radarr root folder is
`/data/media/movies`.

Test the integration without adding anything:

```bash
cd /root/torbox-media-center/torbox-media-server
./manage.sh discovery-once --dry-run
./manage.sh discovery-status
./manage.sh discovery-logs
```

Useful installed settings are `SILO_DISCOVERY_BATCH_SIZE`,
`SILO_DISCOVERY_DAILY_LIMIT`, `SILO_DISCOVERY_LOOKBACK`,
`SILO_DISCOVERY_QUALITY_PROFILE`, and `SILO_DISCOVERY_ROOT_FOLDER`. Edit the
private `.env`, then run `./manage.sh discovery-status`; the next hourly run
uses the new values. On systems without systemd, run
`./silo-discovery.sh once` from a cron job instead.

This feature preserves the zero-local-media-storage design: it only stores
small state and API metadata locally. Decypharr's `DECYPHARR_USENET_DISK_PATH`
stays empty, while the existing HDD bind mount provides the filesystem
capacity Radarr requires. A run can add fewer than eight movies when Silo has
no recommendations, Radarr cannot resolve a title, or the indexers have no
eligible release. Use this only for titles you are authorized to access.

### Usenet releases rejected for free disk space

Radarr and Sonarr enforce a minimum import floor of 100 MB; their current
versions do not accept `0`. The relevant filesystem check also includes the
download workspace. For this zero-media-storage layout, give the HDD to the
whole installed `data` directory so both `/data/media` and `/data/downloads`
report the large capacity. The HDD provides working space when a downloader
needs it; the cloud-backed library remains remote or symlinked.

### Repair an older installation

The repository also includes `setup-fixed.sh`, which uses the same installer
and adds a repair path for installations created by an older release:

```bash
TORBOX_API_KEY="your-api-key" TORBOX_MEDIA_SERVER="plex" bash setup-fixed.sh --yes
bash setup-fixed.sh --repair /path/to/torbox-media-server
```

On Windows, use the equivalent PowerShell repair command:

```powershell
.\repair-install.ps1 -InstallDir C:\torbox-media-server
```

The Decypharr image is built locally from `Dockerfile.decypharr`; it is not a
published image named `torbox-decypharr`. The fixed deployment copies that
Dockerfile into the install directory, builds it during startup, and excludes
it from remote image pulls. If Docker reports `pull access denied for
torbox-decypharr`, run the repair command above. It preserves `.env`, service
configuration, and media data while refreshing only the deployment files.
If setup is run as root and generates `PUID=0`, the Decypharr image reuses the
existing root account instead of trying to create another UID 0 user.

Run `bash setup-fixed.sh --help` for all available options.

### CasaOS (Ubuntu)

SSH into your CasaOS box, then clone the public repository and pass your TorBox API key:

```bash
curl -fsSL https://raw.githubusercontent.com/Screenmax1234/torbox-media-center/main/install-casaos.sh | TORBOX_API_KEY="your-api-key" bash
```

If you prefer to clone and run it manually:

```bash
git clone https://github.com/Screenmax1234/torbox-media-center.git /DATA/AppData/torbox-media-server-src
cd /DATA/AppData/torbox-media-server-src
TORBOX_INSTALL_DIR=/DATA/AppData/torbox-media-server TORBOX_CASAOS=true TORBOX_API_KEY="your-api-key" bash setup-fixed.sh --yes
```

What it does:
- Clones source to `/DATA/AppData/torbox-media-server-src`
- Installs configs + containers to `/DATA/AppData/torbox-media-server`
- Mounts media at `/DATA/Media/torbox-media`
- Exposes ports on your LAN (not just localhost)

After install, open **Seerr** at `http://YOUR-CASAOS-IP:5055` (replace with your box's IP).

```bash
cd /DATA/AppData/torbox-media-server && ./manage.sh status
```

> Containers run via Docker Compose - they **won't appear as CasaOS app tiles**. Use the URLs above or `manage.sh urls`.

If install failed or nothing is running, re-run the setup command above (it's safe to re-run), or manually:

```bash
cd /DATA/AppData/torbox-media-server-src
TORBOX_INSTALL_DIR=/DATA/AppData/torbox-media-server TORBOX_CASAOS=true TORBOX_API_KEY="your-api-key" bash setup-fixed.sh --yes
cd /DATA/AppData/torbox-media-server && ./manage.sh start
```

### Windows

Open **PowerShell** as **Administrator** and run:

```powershell
git clone https://github.com/Screenmax1234/torbox-media-center.git
cd torbox-media-center
.\setup.ps1
```

For unattended installs:

```powershell
$env:TORBOX_API_KEY="your-api-key"; $env:TORBOX_MEDIA_SERVER="plex"; .\setup.ps1 -y
```

Run `.\setup.ps1 --help` for all available options.

> **Prerequisites:**
> - **Linux:** A Linux machine with an internet connection, and a [TorBox paid plan](https://torbox.app). The script auto-installs Docker, FUSE, curl, jq, and openssl.
> - **Windows:** A Windows machine running Windows PowerShell 5.1+ or PowerShell Core, with [Docker Desktop](https://www.docker.com/products/docker-desktop/) installed and running, and a [TorBox paid plan](https://torbox.app).

---

## Current release and what changed from the original setup

This repository is the public maintained fork at [github.com/Screenmax1234/torbox-media-center](https://github.com/Screenmax1234/torbox-media-center). It keeps the original TorBox → Decypharr → *arr → Plex/Jellyfin architecture, but the deployment and recovery paths have been repaired after testing the original project.

### Image update policy

Published containers follow each upstream project's `latest` stable tag by
default. Running `./manage.sh update` pulls those tags before recreating the
stack, so security fixes do not wait for a source-checkout edit. This is less
reproducible than a fixed digest and a major upstream release can still require
configuration changes, so keep the automatic backup made before repairs and
use the image override variables in `.env` when you need to hold or roll back
one service.

| Container | Default image | Override |
|---|---|---|
| Decypharr | `cy01/blackhole:latest` (local wrapper build) | `DECYPHARR_IMAGE` |
| Prowlarr | `lscr.io/linuxserver/prowlarr:latest` | `PROWLARR_IMAGE` |
| NZBHydra2 | `lscr.io/linuxserver/nzbhydra2:latest` | `NZBHYDRA_IMAGE` |
| Listseerr | `ghcr.io/guillevc/listseerr:latest` | `LISTSEERR_IMAGE` |
| SuggestArr (legacy) | `ciuse99/suggestarr:latest` | `SUGGESTARR_IMAGE` |
| Byparr | `ghcr.io/thephaseless/byparr:latest` | `BYPARR_IMAGE` |
| Radarr | `lscr.io/linuxserver/radarr:latest` | `RADARR_IMAGE` |
| Sonarr | `lscr.io/linuxserver/sonarr:latest` | `SONARR_IMAGE` |
| Bazarr | `lscr.io/linuxserver/bazarr:latest` | `BAZARR_IMAGE` |
| Seerr | `ghcr.io/seerr-team/seerr:latest` | `SEERR_IMAGE` |
| Plex | `lscr.io/linuxserver/plex:latest` | `PLEX_IMAGE` |
| Jellyfin | `lscr.io/linuxserver/jellyfin:latest` | `JELLYFIN_IMAGE` |
| AIOStreams | `ghcr.io/viren070/aiostreams:latest` | `AIOSTREAMS_IMAGE` |
| Silo | `ghcr.io/silo-server/silo-server:latest` | `SILO_OMNIBUS_IMAGE` |

For a reproducible deployment, set an override to a release tag or digest in
the installed private `.env`. Keep a backup before major application-line
updates, especially Radarr, Sonarr, Jellyfin, Plex, and Silo.

### Changes that affect existing installations

The following table maps the original behavior to the maintained deployment so an existing user can see why a refresh is needed:

| Area | Original behavior | Current behavior and effect |
|---|---|---|
| Decypharr image | Compose referenced a registry-style `torbox-decypharr` image, which caused `pull access denied`. | Compose builds `Dockerfile.decypharr` locally on every start/update, using the upstream rolling stable image by default. |
| Decypharr runtime user | Root installs could try to create UID 0 again; non-root installs could lack a passwd entry for the runtime UID. | The wrapper skips an existing UID and creates a matching account only when needed, so both root and normal-user installs build successfully. |
| Decypharr configuration mount | A file-level config bind mount could fail when the image adjusted ownership of its config, logs or cache. | The complete `configs/decypharr/` directory is mounted at `/app`, allowing the image startup path to initialize its files. |
| Proxmox nested media mounts | Binding only the parent `data` directory could hide the LXC's separate HDD mounts inside Docker, leaving Decypharr downloads in its writable container layer. | `/data/media` and `/data/downloads` are explicitly bound into every relevant container, so the HDD mountpoints remain visible and Decypharr does not consume the root disk. |
| Decypharr Usenet staging | Usenet segment files were created as `/tmp/usenet-cache-*`, outside the media/download mounts, and could fill the Docker writable layer during active downloads. | Decypharr's `/tmp` is bound to `data/downloads/decypharr-tmp` on the HDD. |
| Host access | Several services were published only on loopback. | Every service port is published on the host LAN by default. From another device use the Linux host IP; container-to-container URLs still use Docker names. |
| TorBox throttling | The legacy repair path could preserve the obsolete `55/hour` request setting. | New configs use the provider’s general `250/minute` limit. Repair migrates only that exact legacy value and preserves custom values. |
| Prowlarr / Byparr | Byparr could be mistaken for a global HTTP/SOCKS proxy. | Byparr is configured as the FlareSolverr-compatible indexer proxy at `http://byparr:8191`; the global proxy remains disabled. |
| Seerr connections | Existing connections could be skipped or retained with stale API keys. | Setup and `diagnose-connections.sh --repair` authenticate, test and refresh the Radarr/Sonarr records before saving them. |
| Subtitle automation | The original stack had no subtitle manager, so subtitles required manual downloads or media-server-specific tools. | Bazarr is included on port `6767`, shares the same `/data` and `/mnt/remote` paths, and is automatically connected to Sonarr and Radarr. Provider credentials and language profiles remain user-selected. |
| Plex imports | Remote FUSE changes might not trigger a filesystem watcher, and old installs could have stale notifications. | `repair-plex.sh` repairs Radarr/Sonarr import notifications; Plex automatic title scanning is documented as the fallback for remote mounts. |
| Native Usenet | The original stack only sent torrent results to TorBox. | Optional Decypharr Usenet support adds a SABnzbd client to Radarr/Sonarr, supports primary and backup NNTP providers, and keeps the media disk path empty by default. |
| Management script | Older generated scripts accepted a required second argument for `keys`, causing `$2: unbound variable` when run as `./manage.sh keys`. | `keys` works by itself and masks secrets by default; use `keys --show-secrets` only when you need the values. The full command list below matches the generated script. |
| Updating | `manage.sh update` could be mistaken for a repository update. | `manage.sh update` refreshes images using the Compose file already installed. `git pull` plus `bash setup-fixed.sh --repair ...` refreshes Compose, Dockerfile and `manage.sh` while preserving `.env`, configs and media data. |

### Updating an existing Linux installation

Run this from the source checkout. The repair path copies the current Compose file, Decypharr Dockerfile and generated management script into the install directory, adds Bazarr and its generated connection key when upgrading an older install, validates Compose, rebuilds Decypharr and starts the stack. It preserves existing `.env`, configs and media data.

```bash
cd /root/torbox-media-center
git pull --ff-only
bash setup-fixed.sh --repair /root/torbox-media-center/torbox-media-server
```

Use your actual install path if it differs. Before applying a major image upgrade, make a backup with `cd /root/torbox-media-center/torbox-media-server && ./manage.sh backup`. If `git pull` reports local changes to installer files, save them before updating: `git stash push -m "local installer changes" -- repair-install.sh setup-fixed.sh setup.sh`, run the pull, then apply or discard that stash after checking the diff.

After the repair, the installed commands are:

```bash
cd /root/torbox-media-center/torbox-media-server
./manage.sh status
./manage.sh update       # pull current latest stable tags and rebuild Decypharr
./manage.sh logs sonarr
./manage.sh logs radarr
./manage.sh recyclarr-sync
./manage.sh keys
./manage.sh keys --show-secrets
```

`./manage.sh update` pulls the published images, rebuilds Decypharr and restarts the stack. It does not fetch a newer Compose file from GitHub. Repeat the `git pull` plus `setup-fixed.sh --repair` sequence when this repository publishes installer changes.

### Diagnosing and moving root-disk growth

Movie files should remain on the mounted media filesystem, but Silo keeps local
PostgreSQL metadata, artwork, plugins and temporary transcode/download files.
Docker images, build cache and container logs can also use the LXC root disk.
Run the report from the source checkout to see which path is actually growing:

```bash
cd /root/torbox-media-center
bash setup-fixed.sh --storage-report /root/torbox-media-center/torbox-media-server
```

If the HDD is mounted inside the LXC at `/data` (verify with `df -hT /data`),
move the configuration and Silo work directories to a separate HDD directory:

```bash
bash setup-fixed.sh --migrate-storage \
  /root/torbox-media-center/torbox-media-server \
  /data/torbox-system
```

The migration stops the stack, copies `configs/` and `silo-work/`, and also
moves `DATA_DIR` when it is still on the root filesystem. If `DATA_DIR` is
already on the HDD, it is left in place. The installed `.env` is updated,
Compose is validated, and the stack starts again. Container paths remain
`/data/media` and `/data/downloads`, so Radarr/Sonarr paths and the
zero-local-media design are preserved. The original directories are retained
as a rollback copy. Confirm
that Silo, Radarr, Seerr, Bazarr and Listseerr work, then remove only the old
copies reported by the script. Do not delete them while a service is still
using the old path.

#### Move artwork while keeping databases on the SSD

For a growing library, use the narrower artwork migration instead of moving
all configs. It moves Silo's `configs/silo/silo/artwork` and Radarr's
`configs/radarr/MediaCover` to the HDD. Databases, credentials, media paths,
Decypharr and GPU settings are preserved. Python 3, rsync, root access and
Docker Compose v2 are required; on Debian install rsync with
`apt-get install rsync` if it is missing.

Run inside the media-server LXC, from the source checkout, when nobody is
watching. Only Silo and Radarr are briefly stopped/recreated; images are not
updated and Decypharr remains running:

```bash
cd /root/torbox-media-center
git pull --ff-only
bash setup-fixed.sh --migrate-artwork \
  /root/torbox-media-center/torbox-media-server
```

The default target is `DATA_DIR/downloads/library-artwork`. This works with
Proxmox's separate HDD bind mounts on `data/media` and `data/downloads` even
when `/mnt/torbox-capacity` itself is not mounted inside the LXC. The command
refuses a target on the install filesystem. To choose a different mounted
HDD directory, pass it as a second argument. This is a copy of artwork only;
it does not copy movies or Decypharr's temporary Usenet cache.

The migration checks copies by checksum, preserves ownership, adds
`docker-compose.artwork.yml` to the existing private `.env` Compose list,
and verifies the running containers' mounts/readiness. Existing Compose
overlays, including `/dev/dri`, stay in that list. The generated overlay is
retained by repair and normal setup reruns; use the full Compose list (or
`./manage.sh`) instead of specifying only `-f docker-compose.yml`.

SSD originals are retained initially, so free space will not increase yet.
Check that posters load in Silo and Radarr, then reclaim those verified SSD
copies with:

```bash
bash setup-fixed.sh --cleanup-artwork \
  /root/torbox-media-center/torbox-media-server
df -h /
```

Cleanup verifies the HDD copies and live mounts again and deletes only the
inactive SSD artwork contents. If files differ it stops without deleting
anything. Migration failures retain the original artwork and attempt to
restore the original `.env` and services; the private deployment backup path
is reported on a restart failure. Before cleanup, a manual rollback is to
stop only Silo/Radarr, restore `.env` from the reported
`backup-before-artwork-*` directory and recreate those two services using the
original Compose list. After cleanup, a rollback also requires copying the
artwork back before restoring the original deployment. Keep the HDD mounted
for normal operation; no media mount or database should be deleted.

This relocates persistent artwork growth; it does not cap all disk use.
Databases, application updates and logs still occupy some SSD space. Native
Usenet can also use temporary HDD segment caches; the `/tmp` bind mount alone
does not guarantee a cache size limit or automatic cleanup.

If the report identifies Docker build cache or old images instead, review them
with `docker system df`; remove only unused cache/images after confirming no
active service depends on them. Transcode files should normally fall after
playback ends; persistent growth under `configs/silo/silo/artwork` or
`configs/silo/postgres` is Silo metadata/cache growth and is safe to place on
the HDD with the migration above.

For a non-destructive connection check after upgrading:

```bash
cd /root/torbox-media-center
bash diagnose-connections.sh
```

To refresh stale Seerr connections or migrate the legacy Decypharr rate limit, use `bash diagnose-connections.sh --repair`. To repair Plex import notifications, use `bash repair-plex.sh`. Both commands create private backups and avoid submitting downloads.

## 📑 Table of Contents

- [CasaOS (Ubuntu)](#casaos-ubuntu)
- [Current release and what changed from the original setup](#current-release-and-what-changed-from-the-original-setup)
- [How It Works](#how-it-works)
- [Architecture](#architecture)
- [Components](#components)
- [Before You Begin](#before-you-begin)
- [Setup Walkthrough](#setup-walkthrough)
- [What the Script Configures Automatically](#what-the-script-configures-automatically)
- [Post-Install Walkthrough](#post-install-walkthrough)
- [Management](#management)
- [Accessing From Other Devices](#accessing-from-other-devices)
- [Security Notes](#security-notes)
- [Updating](#updating)
- [Uninstalling](#uninstalling)
- [Troubleshooting](#troubleshooting)
- [Design Decisions](#design-decisions)
- [Glossary](#glossary)
- [Contributing](#contributing)
- [License](#license)

---

## How It Works

```
  You search for a movie in Seerr (or Radarr/Sonarr)
                    │
                    ▼
  Radarr/Sonarr search Prowlarr's indexers for the best torrent
                    │
                    ▼
  The torrent is sent to Decypharr (which pretends to be qBittorrent)
                    │
                    ▼
  Decypharr sends the torrent hash to TorBox via its API
                    │
                    ▼
  TorBox checks its cache - if someone else already downloaded it,
  it's available INSTANTLY. Otherwise, TorBox downloads it in the cloud.
                    │
                    ▼
  Decypharr mounts TorBox's storage via WebDAV and creates symlinks
  (shortcuts) that point to the cloud files
                    │
                    ▼
  Plex, Jellyfin, or Silo reads these symlinks and streams the content
  to any device on your network - phone, TV, tablet, computer
```

When AIOStreams is enabled, it runs alongside this TorBox path. Its built-in
NNTP engine can stream from Newshosting (or another provider) directly to
Stremio. In `arr`/`both` mode, Radarr and Sonarr send NZBs to AIOStreams through
`/api/v1/sabnzbd`; AIOStreams exposes a FUSE library and the *arrs import
symlinks into `/data/media`, so the video itself is never copied to local
storage.

### Optional native Decypharr Usenet path

Decypharr can also connect directly to one or more Usenet providers. Enable it
during setup when prompted, or set `TORBOX_DECYPHARR_USENET_ENABLED=true`.
The installer then:

1. Writes Decypharr's `usenet.providers` configuration.
2. Adds **Decypharr Usenet** as a SABnzbd download client in Radarr and Sonarr.
3. Gives that client priority `0` by default, so Arrs prefer NZB results over
   the TorBox torrent client (the priority can be changed with
   `TORBOX_DECYPHARR_USENET_PRIORITY`).
4. Leaves `usenet.disk_path` empty, which keeps the media stream in
   Decypharr's bounded memory window and preserves the zero local media-storage
   design.

The TorBox qBittorrent client remains available at the same time. Arrs choose
between them from the result protocol: NZB/Newznab results go to Decypharr's
SABnzbd client, while torrent/Torznab results go to the TorBox client. Provider
`priority` and `backup: true` only control fallback order among NNTP
providers. They do not make TorBox a backup for Usenet or vice versa.

For non-interactive setup, provide a private JSON provider list:

```bash
TORBOX_DECYPHARR_USENET_ENABLED=true \
TORBOX_DECYPHARR_USENET_PROVIDERS='[{"host":"news.provider.com","port":563,"username":"user","password":"pass","backbone":"Omicron","ssl":true,"max_connections":20,"priority":1,"backup":false}]' \
bash setup.sh --yes
```

You can add a second provider with `"priority":2,"backup":true`. The
provider JSON is written into the installed mode-600 `.env`; never commit it
or paste it into a public issue.

To add this to an existing installation, run the installer again with the
same install directory and preserve the existing settings when prompted:

```bash
TORBOX_INSTALL_DIR=/root/torbox-media-center/torbox-media-server \
TORBOX_DECYPHARR_USENET_ENABLED=true \
TORBOX_DECYPHARR_USENET_PROVIDERS='[{"host":"news.provider.com","port":563,"username":"user","password":"pass","ssl":true,"max_connections":20,"priority":1,"backup":false}]' \
bash setup.sh
```

The rerun merges the Usenet block into Decypharr's existing configuration,
refreshes the SABnzbd client credentials, and preserves the TorBox mount,
arr databases, media-server database, and other settings.

### Optional Recyclarr Trash Guides synchronization

Recyclarr can apply the maintained Trash Guides quality definitions, quality
profiles, and custom formats to the existing Radarr and Sonarr services. The
installer runs Recyclarr 9 as a persistent server. The profile import command
fetches the official catalog, including UHD profiles, and writes one instance
per Arr server using the existing API keys. It uses the guide's default custom
formats and scores for each profile, with the shared `movie` and `series`
quality definitions.

Recyclarr 9 has no page at `/`. Open `http://SERVER-IP:7982/scalar/` for its
API reference.

Enable it on a new install with:

```bash
TORBOX_ENABLE_RECYCLARR=true bash setup.sh --yes
```

Enable it on an existing installation by rerunning the installer from the
source checkout. Existing keys and databases are preserved:

```bash
TORBOX_INSTALL_DIR=/root/torbox-media-center/torbox-media-server \
TORBOX_ENABLE_RECYCLARR=true \
bash setup.sh --yes
```

Import and preview the profiles, then apply them:

```bash
cd /root/torbox-media-center/torbox-media-server
./manage.sh recyclarr-import-profiles && ./manage.sh recyclarr-sync
```

The import moves the prior active YAML into a private `profile-backup.*`
directory under `configs/recyclarr` and loads the new `recyclarr.yml`. It
recreates only the Recyclarr container to load the configuration. Use
`./manage.sh recyclarr-sync --preview` to check later edits before syncing.
Pass template IDs to import a selection, for example
`./manage.sh recyclarr-import-profiles hd-bluray-web sonarr-web-1080p`.
An import without IDs uses the full catalog. To list IDs, run
`docker compose exec recyclarr recyclarr config list templates`.

### Example: Requesting Your First Movie

1. You open **Seerr** in your browser and search for "Inception"
2. You click "Request" - Seerr tells Radarr to find it
3. **Radarr** asks **Prowlarr** to search torrent indexers for the best quality version
4. Prowlarr finds a 1080p Bluray torrent and sends it back to Radarr
5. Radarr sends the torrent to **Decypharr** (which looks like qBittorrent to Radarr)
6. Decypharr sends the torrent hash to **TorBox** - TorBox already has it cached (popular movie!), so it's available **instantly**
7. Decypharr creates a symlink: `/movies/Inception (2010) [imdbid-tt1375666]/Inception (2010) [Bluray-1080p].mkv`
8. Radarr imports the file and notifies **Plex/Jellyfin**
9. Bazarr watches the imported movie or episode and downloads matching subtitles after you enable a provider and language profile
10. You open Plex or Jellyfin on your TV and press play - it streams directly from TorBox's cloud

The whole process takes **seconds** for cached content (most popular movies/shows).

---

## Architecture

```
User Request                Search & Automation           Cloud Download
┌───────────┐   request   ┌────────────┐   search   ┌──────────────┐
│   Seerr   │ ──────────→│ Radarr     │ ─────────→│  Prowlarr    │
│   :5055   │            │ Sonarr     │           │  :9696       │
└───────────┘            └─────┬──────┘           │  + Byparr    │
                               │ grab torrent      └──────────────┘
                               ▼
                         ┌──────────────┐    TorBox API
                         │  Decypharr   │ ──────────────→ TorBox Cloud
                         │  :8282       │                 (download/cache)
                         │  (mock qBit) │ ←── WebDAV ──── TorBox WebDAV
                         └──────┬───────┘    mount via     webdav.torbox.app
                                │            rclone FUSE
                                │ symlink
                                ▼
                         ┌──────────────┐
                         │  Bazarr      │
                         │    :6767     │
                         │  subtitles   │
                         └──────┬───────┘
                                │ sidecars beside /data/media
                                ▼
                         ┌──────────────┐
                         │ Plex :32400  │    Streams to any device
                         │   or         │    Zero local storage
                         │ Jellyfin     │
                         │  :8096       │
                         └──────────────┘
```

---

## Components

| Service | Port | What It Does |
|---------|------|--------------| 
| **Decypharr** | 8282 | The bridge between Radarr/Sonarr and TorBox. Pretends to be qBittorrent, mounts TorBox's cloud storage via WebDAV, and creates symlinks (shortcuts) to cloud files. Its web UI/API is available on the host LAN. |
| **Prowlarr** | 9696 | Manages your torrent indexers (search sources). When Radarr/Sonarr need a torrent, Prowlarr searches all your configured sites. |
| **NZBHydra2** | 5076 | Optional Usenet indexer aggregator. Add it to Prowlarr as a Newznab source after configuring its indexers. |
| **Listseerr** | 3001 | Optional list automation. Imports MDBList, Trakt, StevenLu or AniList entries into Seerr on a schedule. |
| **SuggestArr (legacy)** | 5000 | Deprecated recommendation automation kept for existing installations. |
| **Byparr** | 8191 | Helps Prowlarr bypass Cloudflare protection on some indexer sites. Works automatically in the background. |
| **Radarr** | 7878 | Movie manager. Searches for movies, picks the best quality torrent, sends it to Decypharr, and organizes your movie library. |
| **Sonarr** | 8989 | TV show manager. Same as Radarr but for TV series - handles seasons, episodes, and ongoing shows automatically. |
| **Bazarr** | 6767 | Subtitle manager. Connects to Sonarr/Radarr and writes subtitle sidecars beside movies and episodes. Configure providers and language profiles in its web UI. |
| **Seerr** | 5055 | Beautiful web UI where you (and your family/friends) can browse and request movies and TV shows. Supports Plex, Jellyfin & Emby. |
| **AIOStreams** | 3000 | Optional Usenet and Stremio streaming service. In `arr`/`both` mode it also exposes a SABnzbd-compatible client and a FUSE library mount. |
| **Plex** | 32400 | Media server option 1. Streams your library to any device. Requires a free Plex account. |
| **Jellyfin** | 8096 | Media server option 2 (open-source, no account needed). Streams your library to any device. |
| **Silo** | 8090 | Optional media server option 3 with native Android TV playback, discovery and request-plugin support. |

From another device, replace `localhost` in these URLs with the server's LAN IP address, such as `http://10.11.12.61:5055`.

> **Note:** All published service ports are bound to the host LAN by default, so you can open the stack from another device using the server's IP address. Protect the host with a firewall and never expose these admin ports directly to the public internet.

---

## Before You Begin

Before running the setup script, make sure you have everything ready:

### Required

- [ ] **A Linux or Windows machine** - Designed for Linux (CachyOS/Arch, Ubuntu, etc.) or Windows (using PowerShell + Docker Desktop)
- [ ] **A TorBox account with a paid plan** - [Sign up at torbox.app](https://torbox.app) (plans start at a few dollars/month)
- [ ] **Your TorBox API key** - After signing up:
  1. Go to [torbox.app/settings](https://torbox.app/settings)
  2. Scroll to the "API Key" section
  3. Click "Create API Key" or copy your existing one
  4. Save it somewhere - you'll paste it during setup
- [ ] **~30 minutes** for the initial setup (most of it is automated)
- [ ] **~5–8 GB of bandwidth** for downloading Docker images on the first run

### Optional

- [ ] **Plex claim token** (only if you choose Plex as your media server):
  1. Go to [plex.tv/claim](https://www.plex.tv/claim/)
  2. Sign in to your Plex account (or create one for free)
  3. Copy the claim token (starts with `claim-`)
  4. **Use it within 4 minutes** - they expire quickly!

### Technical Prerequisites

The setup scripts check for these dependencies:

| Requirement | Purpose | Linux Auto-installed? | Windows Requirement |
|---|---|---|---|
| **Docker** + **Docker Compose** | Runs all services in containers | ✅ Yes | **Docker Desktop** (Installed & running) |
| **FUSE** | Enables rclone WebDAV mounts | Checked (usually pre-installed) | Handled inside WSL2 VM / Docker Desktop |
| **jq** | JSON API configuration | ✅ Yes | Handled natively via PowerShell |
| **openssl** | Random API keys and passwords | ✅ Yes | Handled natively via PowerShell RNGCrypto |

---

## Setup Walkthrough

The script will interactively ask you for:

| Prompt | What to enter |
|---|---|
| **TorBox API key** | Paste the API key from your [TorBox settings](https://torbox.app/settings) |
| **Plex or Jellyfin** | Choose `1` for Plex or `2` for Jellyfin |
| **Plex claim token** | (Plex only) Paste your claim token, or press Enter to skip |
| **Mount directory** | Press Enter to accept default (`/mnt/torbox-media`) or type a custom path |
| **User/Group IDs** | Press Enter to accept auto-detected PUID/PGID, or enter custom values |
| **Timezone** | Press Enter to accept auto-detected timezone, or enter a custom one |
| **Hardware acceleration** | Auto-detected; prompted only if multiple GPUs are present or none detected |
| **AIOStreams / Usenet** | Optional; choose `both`, `direct`, or `arr`, then enter provider and optional Newznab details |
| **Start services?** | Press Enter or `Y` to start immediately (recommended) |

> **Auto-detected values:** Mount directory (`/mnt/torbox-media`), user/group IDs, timezone, and hardware acceleration are auto-detected. Override via environment variables: `TORBOX_MOUNT_DIR`, `TORBOX_HW_ACCEL`, `TORBOX_INDEXER_URL`.

Then the script automatically:

1. Checks and installs dependencies (Docker, FUSE, jq, openssl)
2. Creates the full directory structure
3. Generates Decypharr config with your TorBox API key
4. Pre-seeds API keys into Radarr, Sonarr, Prowlarr, and Bazarr config files
5. Generates the `.env` file and Docker Compose
6. Creates the `manage.sh` management script
7. Sets up FUSE mount propagation
8. Installs a systemd service for automatic startup on boot
9. Starts all Docker containers
10. Waits for services to initialize, then auto-configures via API:
   - Download clients, root folders, media management, naming conventions, quality profiles, and service interconnections
   - Seerr connected to Radarr, Sonarr, and Plex/Jellyfin
   - Plex libraries (Movies + TV Shows) if claim token was provided
   - Default public indexer (1337x) in Prowlarr
   - Bazarr connected to Sonarr and Radarr; subtitle providers and language profiles remain user-selected
   - AIOStreams provider credentials, persistent secret, and optional FUSE/SABnzbd integration when enabled

> **First run takes 5–15 minutes** (mostly downloading Docker images). Subsequent starts take seconds.
>
> **Re-running the script** is safe - it detects existing installations, preserves your API keys to avoid breaking integrations, and lets you keep your existing TorBox API key or enter a new one.

---

## What the Script Configures Automatically

The setup script pre-seeds and auto-configures as much as possible so you don't have to. Here's exactly what's handled for you:

### Pre-Seeded (via config.xml, before containers start)

| Setting | Value | Why |
|---------|-------|-----|
| API keys | Random 32-char hex keys for Radarr, Sonarr, Prowlarr, and Bazarr | Enables API auto-configuration on first launch |
| Authentication | `Enabled` | Requires login from first boot (auto-configured via API with pre-seeded credentials) |
| Admin credentials | Auto-generated username/password for Radarr, Sonarr, Prowlarr | Stored in `.env`, seeded into *arr SQLite databases via API after containers start |
| Decypharr credentials | Auto-generated username/password for Decypharr web UI | Injected into `config.json` during setup |
| Decypharr config | TorBox API key, WebDAV mount, rclone mount, symlink paths | Connects to your TorBox account and enables rclone FUSE mounting |
| Systemd service | `torbox-media-server.service` | Auto-starts mount propagation and containers on boot |

### Auto-Configured via API (after containers start)

| Service | What's configured |
|---------|-------------------|
| **Radarr** | Download client (Decypharr), root folder, media management settings, naming convention, quality profile upgrades, Plex notifications |
| **Sonarr** | Download client (Decypharr), root folder, media management settings, naming convention, quality profile upgrades, Plex/Jellyfin notifications |
| **Prowlarr** | Connected to Radarr + Sonarr, default indexer (1337x) added, Byparr configured as FlareSolverr proxy |
| **Bazarr** | Connected to Sonarr and Radarr using the shared `/data` paths; provider credentials and language profiles are configured by you |
| **Seerr** | Connected to Radarr, Sonarr, and your media server (Plex or Jellyfin) |
| **AIOStreams** | Optional Usenet provider, authentication, SABnzbd API settings, and *arr mount integration when selected |
| **Plex** | Libraries for Movies and TV Shows created (if claim token was provided) |
| **Radarr/Sonarr/Prowlarr** | Admin authentication (Forms auth with auto-generated credentials) configured via API |

> **Requires jq for API configuration.** If jq isn't available, the script skips the JSON-based auto-configuration steps. Run `bash setup.sh` again after installing jq to complete configuration.

---

## Post-Install Walkthrough

After setup, follow these steps to verify everything is working:

### Step 1: Open Your Services (~1 minute)

Once setup completes, open these URLs in your browser:

| Service | URL | Purpose |
|---------|-----|---------| 
| Seerr | http://localhost:5055 | Main request interface |
| Radarr | http://localhost:7878 | Movie manager |
| Sonarr | http://localhost:8989 | TV show manager |
| Prowlarr | http://localhost:9696 | Indexer manager |
| NZBHydra2 | http://localhost:5076 | Optional Usenet indexer aggregator (when enabled) |
| Bazarr | http://localhost:6767 | Subtitle manager |
| Decypharr | http://localhost:8282 | TorBox bridge status |
| Plex | http://localhost:32400/web | Media server (if chosen) |
| Jellyfin | http://localhost:8096 | Media server (if chosen) |

### Step 2: Verify Services Are Running (~1 minute)

Check that all containers are healthy:
```bash
cd torbox-media-server/
./manage.sh status
```

All services should show as `running (healthy)`. If any show `starting`, wait another minute and check again.

### Step 3: Complete Seerr Setup (~3 minutes)

Seerr requires a brief one-time wizard:

1. Open **Seerr** (http://localhost:5055)
2. Click **Get Started**
3. Sign in with your **Plex account** (if using Plex) - or create a local admin account (if using Jellyfin)
4. On the **Media Server** step:
   - **Plex:** Click **Sync Libraries**, select Movies and TV Shows, click **Continue**
   - **Jellyfin:** Enter `http://jellyfin:8096`, your admin credentials, sync libraries, continue
5. On the **Services** step:
   - Radarr should already be listed - click **Test**, then **Save**
   - Sonarr should already be listed - click **Test**, then **Save**
6. Click **Finish Setup**

> **If Radarr/Sonarr aren't connected:** Re-run `bash setup.sh` - it detects existing installations and re-configures. Or add them manually:
> - **Radarr:** Hostname `radarr`, Port `7878`, API key from `./manage.sh keys`, Root Folder `/data/media/movies`
> - **Sonarr:** Hostname `sonarr`, Port `8989`, API key from `./manage.sh keys`, Root Folder `/data/media/tv`

**✅ What success looks like:** Seerr's main page shows a search bar and "Discover" section with trending movies and shows.

### Step 4: Configure Bazarr subtitle providers (~5 minutes)

Open **Bazarr** at `http://localhost:6767` (or replace `localhost` with the
server's LAN IP). The installer has already connected Bazarr to:

| Service | Bazarr address | Media path |
|---------|----------------|------------|
| Sonarr | `http://sonarr:8989` | `/data/media/tv` |
| Radarr | `http://radarr:7878` | `/data/media/movies` |

Finish the Bazarr setup by enabling at least one subtitle provider and creating
language profiles under **Settings → Languages**. Provider accounts and API
credentials cannot be generated by the installer. Enable **Use Sonarr** and
**Use Radarr**, then run a wanted search for an imported title. Bazarr writes
`.srt`, `.ass` or other subtitle sidecars next to the media file, so Plex,
Jellyfin and Silo can read them using the existing library paths.

If you use Silo's built-in subtitle search as well, choose one workflow for
automatic downloads to avoid duplicate sidecars. Bazarr can still be used as
the automatic background downloader.

### Step 5: Test the Full Flow (~2 minutes)

Everything is set up! Let's make sure it all works end-to-end.

1. Open **Seerr** (http://localhost:5055) - or go directly to **Radarr** (http://localhost:7878)
2. Search for a **popular movie** (e.g., "Inception", "The Dark Knight", "Interstellar")
   - Popular movies are almost always already cached on TorBox, so they'll be available instantly
3. Click **Request** (in Seerr) or **Add Movie** (in Radarr)
4. Watch the progress:
   - In **Radarr** → Activity → Queue: you should see the movie being processed
   - Radarr searches Prowlarr → finds a torrent → sends it to Decypharr
   - Decypharr sends the hash to TorBox → TorBox has it cached → available immediately
   - Decypharr creates a symlink → Radarr imports it
5. Within **seconds to minutes**, the movie should appear in:
   - **Radarr** → Movies (with a green checkmark)
   - **Plex/Jellyfin** → Movies library
6. Press **play** in Plex/Jellyfin - it should stream smoothly!

🎉 **Congratulations!** Your personal streaming server is fully operational.

---

## Management

After setup, use the management script to control your services:

```bash
cd torbox-media-server/

./manage.sh start     # Start all services (re-applies mount propagation)
./manage.sh stop      # Stop all services
./manage.sh restart   # Restart all services (re-applies mount propagation)
./manage.sh status    # Check service status
./manage.sh logs      # View all logs (follow mode)
./manage.sh logs radarr  # View specific service logs
./manage.sh logs bazarr  # View subtitle service logs
./manage.sh logs listseerr  # View list automation logs (when enabled)
./manage.sh logs suggestarr  # View recommendation automation logs (when enabled)
./manage.sh pull      # Pull latest stable images without restarting
./manage.sh update    # Pull latest stable images and restart
./manage.sh recyclarr-sync # Apply Trash Guides profiles and custom formats
./manage.sh down      # Stop and remove containers
./manage.sh urls      # Show all service URLs
./manage.sh keys      # Show API keys (use with care)
./manage.sh keys --show-secrets  # Show API keys unmasked
./manage.sh reset-auth  # Re-push .env admin credentials to Radarr/Sonarr/Prowlarr
./manage.sh discovery-once --dry-run # Preview one Silo recommendation batch
./manage.sh discovery-status          # Show limits, state, and timer status
./manage.sh discovery-logs            # Show scheduler logs
./manage.sh enable    # Enable auto-start on boot
./manage.sh disable   # Disable auto-start on boot
./manage.sh backup    # Backup configuration and credentials
./manage.sh restore   # Restore configuration from a backup
./manage.sh health    # Run health checks on all services
./manage.sh shell svc # Open a shell inside a container (e.g. radarr)
./manage.sh version   # Show version
./manage.sh help      # Show all available commands
```

`logs` accepts an optional service name, `shell` requires a service name, `restore` accepts an optional backup directory name, and `keys` accepts the optional `--show-secrets` flag. The generated script uses safe defaults, so `./manage.sh keys` works without a second argument.

With the optional [Silo add-on](docs/SILO.md), `logs silo`, `shell silo`, `urls`
and image pulls include Silo alongside your original media server. `backup`
briefly stops Silo to copy its PostgreSQL data, then resumes it. The old
automatic `restore` is blocked on Silo installs; use the documented cold restore
procedure instead. `update` still operates on the whole stack; rerun
`add-silo.sh` to apply only Silo changes. Keep `COMPOSE_FILE` and
`COMPOSE_PROFILES` in the installed `.env`, and omit a single-file `-f` when
running Compose manually so the add-on fragments are included.

The source checkout also provides two repair helpers that are intentionally separate from the generated management script:

```bash
bash diagnose-connections.sh       # Read-only API, proxy and endpoint checks
bash diagnose-connections.sh --repair
bash repair-plex.sh                 # Test and repair Radarr/Sonarr Plex notifications
```

> **Auto-start on boot:** The setup script installs a systemd service (`torbox-media-server`) that automatically handles mount propagation and starts all containers when your computer boots. You don't need to do anything - just turn on your computer and everything will be running.

## File Structure

```
torbox-media-server/
├── docker-compose.yml               # Version-controlled Docker Compose
├── docker-compose.aiostreams.yml    # Optional AIOStreams service overlay
├── docker-compose.aiostreams-fuse.yml # Optional Usenet FUSE/mount overlay
├── docker-compose.override.yml      # Auto-generated HW acceleration (if needed)
├── .env                             # API keys, user IDs, timezone, mount paths
├── .setup_complete                  # Marker file (created on successful setup)
├── manage.sh                        # Management script (start/stop/logs/etc.)
├── configs/
│   ├── decypharr/config.json        # Decypharr config (TorBox API key, WebDAV)
│   ├── prowlarr/config.xml          # Pre-seeded API key & auth settings
│   ├── radarr/config.xml            # Pre-seeded API key & auth settings
│   ├── sonarr/config.xml            # Pre-seeded API key & auth settings
│   ├── bazarr/config.yaml           # Pre-seeded API key and *arr connections
│   ├── recyclarr/recyclarr.yml      # Trash Guides synchronization config
│   ├── seerr/
│   └── plex/ or jellyfin/
└── data/
    ├── media/
    │   ├── movies/                   # Radarr root folder (symlinks to cloud files)
    │   └── tv/                       # Sonarr root folder (symlinks to cloud files)
    └── downloads/
        ├── radarr/                   # Radarr download staging
        └── sonarr/                   # Sonarr download staging
```

The project root also contains:
- `setup.sh` - Linux installation and configuration script
- `uninstall.sh` - Linux clean removal script (stop containers, remove configs, systemd service)
- `setup.ps1` - Windows installation and configuration script
- `uninstall.ps1` - Windows clean removal script (stop containers, remove configs)

---

## Accessing From Other Devices

Every published service is available on the host LAN by default. Use the server's IP address with the port map above, for example `http://YOUR-SERVER-IP:5055` for Seerr or `http://YOUR-SERVER-IP:32400/web` for Plex.

### Option 1: Edit Port Bindings (Simple)

The provided Compose file already uses LAN-accessible bindings. If you later want to restrict a service to the server itself, change its binding to `127.0.0.1:PORT:PORT`:

```yaml
# LAN-accessible:
ports:
  - "5055:5055"

# Localhost-only:
ports:
  - "127.0.0.1:5055:5055"
```

Then restart: `./manage.sh restart`

After changing a binding, restart the stack with `./manage.sh restart`.

### Option 2: Reverse Proxy (Advanced)

For remote access outside your home network, use a reverse proxy like [Caddy](https://caddyserver.com/), [Nginx Proxy Manager](https://nginxproxymanager.com/), or [Traefik](https://traefik.io/). This provides HTTPS, custom domain names, and proper security for internet-facing services.

---

## Security Notes

- **Ports are bound to the host LAN** by default so the stack works like a normal Docker deployment; use a firewall or change bindings to `127.0.0.1` when local-only access is preferred
- **Authentication is set to `Forms` with `Enabled`** automatically during setup. Secure admin credentials are auto-generated for Radarr, Sonarr, and Prowlarr, ensuring they are protected by default if you choose to expose them to your LAN
- **The `.env` file** contains your TorBox API key, admin credentials, and *arr API keys - it's `chmod 600` (owner-read only). Don't commit it to version control
- **Only Decypharr** gets `SYS_ADMIN` capability and FUSE access - other containers only read files via symlinks
- **Bazarr** shares `/data` and `/mnt/remote` with the *arrs so subtitle sidecars are written beside the imported media
- **Decypharr config directory is mounted to `/app`** - the entire config directory is bind-mounted (not just config.json) because Decypharr needs to `chown` config.json, logs, and cache on startup; a file-level bind mount causes `chown` "Operation not permitted" errors
- **Published images follow latest stable tags** - `manage.sh update` pulls upstream security fixes. Set an image override in `.env` when you need to hold a release or roll back after a major upgrade.

> ⚠️ **Never expose Radarr, Sonarr, Prowlarr, or Decypharr admin UIs to the public internet** without authentication and a reverse proxy with HTTPS. Seerr is designed for this purpose and has its own authentication system.

---

## Updating

To pull the latest stable image tags and restart all services:

```bash
cd torbox-media-server/
./manage.sh update
```

This pulls the current upstream stable tags and restarts all containers. Your configuration and data are preserved.

> **Important:** `manage.sh` is generated inside the install directory. If the repository has newer commands or Compose defaults, `manage.sh update` cannot see them until you refresh the installed deployment files.

> **Rollback:** Set the relevant image variable in the installed `.env` to a release tag or digest, then run `./manage.sh update`. The local Decypharr wrapper uses `DECYPHARR_IMAGE` as its base image.

---

## Uninstalling

### Linux

Run the uninstall script from the project root:

```bash
chmod +x uninstall.sh
./uninstall.sh
```

### Windows

Run the uninstall script from the project root (using an Administrator PowerShell):

```powershell
.\uninstall.ps1
```

The script will:
1. Optionally create a backup of your configuration before anything is removed
2. Stop and remove all Docker containers and the network
3. Remove the systemd auto-start service
4. Unmount and remove the mount point
5. Remove the installation directory (configs, data, docker-compose, .env)
6. Optionally remove Docker images to free ~5–8 GB of disk space

You'll be asked to confirm before anything is removed. Your TorBox account and cloud-stored media are not affected.

> **Note:** This does not uninstall Docker itself. To reclaim all Docker disk space (including unrelated images), run `docker system prune -a`.

---

## Environment Variables

The following environment variables can be set before running `bash setup.sh --yes` for unattended installs, or used to override defaults in interactive mode:

| Variable | Default | Description |
|----------|---------|-------------|
| `TORBOX_API_KEY` | *(required)* | Your TorBox API key from [torbox.app/settings](https://torbox.app/settings) |
| `TORBOX_MEDIA_SERVER` | `plex` | Media server choice: `plex`, `jellyfin`, or `silo` |
| `TORBOX_ENABLE_SILO` | `false` | Add Silo alongside the selected Plex/Jellyfin server |
| `TORBOX_SILO_GPU` | `dri` | Silo acceleration mode: `dri` for Intel/AMD `/dev/dri`, or `none` for CPU-only |
| `TORBOX_SILO_ADMIN_USER` | `admin` | First Silo administrator username; preserved after creation |
| `TORBOX_SILO_ADMIN_EMAIL` | `admin@torbox.local` | First Silo administrator email; use a dotted domain |
| `TORBOX_SILO_ADMIN_PASS` | *(generated)* | First Silo administrator password; saved in the private installed `.env` |
| `SILO_DISCOVERY_ENABLED` | `false` | Enables the optional Silo watch-history discovery timer |
| `SILO_DISCOVERY_USER/PASS` | *(empty)* | Silo/Jellyfin-compatible account used to read watched movies; stored only in the installed `.env` |
| `SILO_DISCOVERY_BATCH_SIZE` | `8` | Maximum movies added per hourly run |
| `SILO_DISCOVERY_DAILY_LIMIT` | `192` | Maximum movies added per local calendar day |
| `SILO_DISCOVERY_LOOKBACK` | `20` | Number of recently watched movies used as recommendation seeds |
| `SILO_DISCOVERY_QUALITY_PROFILE` | `Any` | Radarr quality profile name; set to your 4K/UHD profile if desired |
| `SILO_DISCOVERY_ROOT_FOLDER` | `/data/media/movies` | Radarr root folder used for discovered movies |
| `TORBOX_PLEX_CLAIM` | *(empty)* | Plex claim token from [plex.tv/claim](https://www.plex.tv/claim/) |
| `TORBOX_MOUNT_DIR` | `/mnt/torbox-media` | Custom mount directory for rclone FUSE mount |
| `TORBOX_HW_ACCEL` | *(auto-detected)* | Hardware acceleration: `none`, `intel`, `amd`, or `nvidia` |
| `TORBOX_INDEXER_URL` | `https://1337x.to` | Custom Prowlarr default indexer URL |
| `TORBOX_ENABLE_AIOSTREAMS` | `false` | Enable the optional AIOStreams container and Usenet integration |
| `TORBOX_ENABLE_NZBHYDRA` | `false` | Enable the optional NZBHydra2 indexer aggregator |
| `TORBOX_NZBHYDRA_PORT` | `5076` | Host port for the NZBHydra2 web UI |
| `TORBOX_ENABLE_SUGGESTARR` | `false` | Enable SuggestArr recommendation automation |
| `TORBOX_SUGGESTARR_PORT` | `5000` | Host port for the SuggestArr web UI |
| `SUGGESTARR_IMAGE` | `ciuse99/suggestarr:latest` | SuggestArr image override |
| `TORBOX_ENABLE_LISTSEERR` | `false` | Enable Listseerr list-to-Seerr automation |
| `TORBOX_LISTSEERR_PORT` | `3001` | Host port for the Listseerr web UI |
| `LISTSEERR_IMAGE` | `ghcr.io/guillevc/listseerr:latest` | Listseerr image override |
| `LISTSEERR_ENCRYPTION_KEY` | *(generated)* | 64-character key preserved in the installed `.env` |
| `TORBOX_AIOSTREAMS_USENET_MODE` | `both` when enabled | `both`, `direct`, or `arr` |
| `TORBOX_AIOSTREAMS_PORT` | `3000` | Host port for the AIOStreams dashboard/API |
| `TORBOX_AIOSTREAMS_BASE_URL` | Detected LAN IP and port 3000 (localhost fallback) | URL placed in generated AIOStreams links; set a stable LAN hostname or HTTPS URL when needed |
| `TORBOX_AIOSTREAMS_CACHE_BYTES` | `0` | AIOStreams segment cache size in bytes; `0` keeps media bytes off local disk |
| `TORBOX_USENET_HOST` | `news.newshosting.com` | NNTP provider hostname |
| `TORBOX_USENET_PORT` | `563` | NNTP provider port; port 119 selects non-TLS mode |
| `TORBOX_USENET_TLS` | `true` | NNTP TLS toggle |
| `TORBOX_USENET_USER/PASS` | *(empty)* | Provider credentials; kept only in the installed `.env` |
| `TORBOX_USENET_CONNECTIONS` | `20` | Maximum provider connections |
| `TORBOX_NEWZNAB_URL/API_KEY` | *(empty)* | Optional Newznab/AltHub details saved for AIOStreams dashboard setup |
| `TORBOX_AIOSTREAMS_MOUNT_DIR` | `/mnt/aiostreams` | FUSE path used by *arr/media containers in `arr`/`both` mode |
| `TORBOX_DECYPHARR_USENET_ENABLED` | `false` | Add Decypharr's native SABnzbd client to Radarr/Sonarr |
| `TORBOX_DECYPHARR_USENET_PROVIDERS` | *(empty)* | JSON array of Decypharr NNTP providers; supports `priority` and `backup` |
| `TORBOX_DECYPHARR_USENET_PRIORITY` | `0` | Arr download-client priority; lower values are preferred |
| `TORBOX_DECYPHARR_USENET_DISK_PATH` | *(empty)* | Decypharr Usenet media path; empty keeps media off local disk |
| `TORBOX_INSTALL_DIR` | `<repo>/torbox-media-server` | Custom install directory (used by CasaOS installer) |
| `TORBOX_CASAOS` | `false` | Set `true` when installing on CasaOS |
| `SYNC_AUTH_ONLY` | `false` | Set `true` to only re-sync admin credentials to running *arrs (no full setup) |

`BAZARR_API_KEY` is generated and preserved automatically in the installed
`.env`; it is not an installer input. Use `./manage.sh keys` to view it. Bazarr
provider credentials and language profiles are configured in Bazarr's web UI.

---

## Troubleshooting

### Mount not visible in Plex/Jellyfin

The setup script installs a systemd service that handles mount propagation automatically on boot. If it's not working:

1. Check that the systemd service is enabled and running:
   ```bash
   sudo systemctl status torbox-media-server
   ```
2. If it failed, restart it:
   ```bash
   sudo systemctl restart torbox-media-server
   ```
3. Or manually re-apply mount propagation:
   ```bash
   sudo mount --bind /mnt/torbox-media /mnt/torbox-media
   sudo mount --make-shared /mnt/torbox-media
   cd torbox-media-server/
   ./manage.sh restart
   ```

### Radarr/Sonarr says "download client not configured"

This means the API auto-configuration didn't run (e.g., you chose not to start services during setup, or a service wasn't ready in time). You can:

1. **Re-run the setup script** - it detects existing installations, preserves your API keys, and reconfigures
2. **Configure manually** in the service's web UI:

| Field | Value |
|-------|-------|
| Client | qBittorrent |
| Host | `decypharr` |
| Port | `8282` |
| Username | `http://radarr:7878` (for Radarr) or `http://sonarr:8989` (for Sonarr) |
| Password | The service's API key (Settings → General → API Key) |
| Category | `radarr` or `sonarr` |
| Root Folder | `/data/media/movies` (for Radarr) or `/data/media/tv` (for Sonarr) |

### Media management / naming not configured

If jq wasn't available during setup, advanced configuration (naming conventions, media management, quality profiles) is skipped. You can:

1. Install jq and re-run `bash setup.sh`
2. Configure manually:
   - **Media Management** → Disable "Use Hardlinks instead of Copy" (**critical** for debrid setups!)
   - **Media Management** → Enable "Import Extra Files" with extensions: `srt,sub,idx,ass,ssa,nfo`
   - **Naming** → Enable renaming with your preferred format
   - **Profiles** → Check "Upgrades Allowed" on your quality profiles

### First request takes a long time

TorBox works best with popular content that's already cached. If you request something niche:
- TorBox may need to actually download the torrent, which can take minutes to hours depending on seeders
- Check the progress in Radarr/Sonarr → Activity → Queue
- Check your TorBox dashboard at [torbox.app](https://torbox.app) to see download progress

For popular movies and TV shows, content is usually available within seconds.

### TorBox rate limit errors (429)

TorBox's [API documentation](https://api-docs.torbox.app) lists a general limit of **300 requests/minute**. Creating **uncached torrents** has a separate **60/hour** limit; cached torrent creation allows 300/minute. This installer uses Decypharr's upstream default of `rate_limit: "250/minute"`. It does not bypass the uncached-creation limit.

- Wait for the provider's limit to reset before retrying failed requests
- Avoid requesting multiple full seasons simultaneously
- Older installs used `"55/hour"` for **all** API calls, causing roughly 65 seconds of waiting per call, slow initial sync and possible Radarr/Sonarr submission timeouts. Use the connection repair below to migrate that exact legacy value. Custom rate limits are preserved.

### Check or repair service connections (Linux)

From your source checkout, run:

```bash
cd /path/to/torbox-media-center
git pull --ff-only
bash diagnose-connections.sh
```

The diagnostic checks live Radarr/Sonarr/Prowlarr API authentication, compares stored keys without displaying them, checks Prowlarr's global proxy, and tests Sonarr/Radarr **from Seerr's network**. Complete Seerr's setup wizard first. It also checks Decypharr's web endpoint; this is not an end-to-end download test.

To refresh Seerr's stale keys or add missing default Sonarr/Radarr connections and migrate the legacy TorBox rate limit:

```bash
bash diagnose-connections.sh --repair
cd torbox-media-server
docker compose restart decypharr
```

The repair uses a key accepted by each live *arr API, authenticates to Seerr with its saved API key, and tests connections before saving. Existing profiles, folders, hostnames and other options are preserved. API settings backups are stored privately under the install directory; the Decypharr JSON is backed up beside the original before migration. No torrents are submitted, keys rotated or containers restarted by the diagnostic itself. A nonzero exit means checks still need attention; successful individual repairs may already have been saved. For a custom install, set `TORBOX_INSTALL_DIR=/path/to/install` when running the diagnostic.

If Prowlarr reports proxy errors involving port **8191**, disable **Settings → General → Proxy**. Add Byparr under **Indexers → Indexer Proxies → FlareSolverr**, using `http://byparr:8191`. Byparr is not an HTTP/SOCKS proxy. The diagnostic reports this mistake without changing your proxy settings.

### Byparr not solving Cloudflare challenges

Some sites have advanced protections that no automated solver can bypass. Try:
- Using indexers that don't require Cloudflare bypass
- Checking if Byparr needs an update: `./manage.sh update`

### Bazarr is running but no subtitles are downloaded

Open `http://YOUR-SERVER-IP:6767` and check **Settings → Sonarr** and
**Settings → Radarr**. They should use the Docker names `sonarr` and `radarr`,
ports `8989` and `7878`, and the API keys shown by `./manage.sh keys`.
The installer applies those connections automatically, so a failure usually
means the container was started before the *arrs were ready; rerun
`./manage.sh update` or restart Bazarr after the *arrs are healthy.

Then configure at least one subtitle provider and a language profile under
**Settings → Languages**. Bazarr cannot download anything until both are
enabled. Verify that the movie or episode is imported under `/data/media` and
that Bazarr can write a sidecar beside it. The service log is available with
`./manage.sh logs bazarr`.

### Services not accessible from other devices

All published ports are LAN-accessible by default. If a service is unreachable, check the host firewall and the port binding in `docker-compose.yml`. See [Accessing From Other Devices](#accessing-from-other-devices) above.

### AIOStreams or Usenet is not working

Check whether the optional service was enabled and whether its Compose profile
is present:

```bash
cd torbox-media-server
./manage.sh status
./manage.sh logs aiostreams
./manage.sh urls
```

The dashboard is normally `http://SERVER-IP:3000`. Login credentials are shown
with `./manage.sh keys --show-secrets`. In **AIOStreams → Usenet → Providers**,
verify the NNTP hostname, TLS port, username, password, and connection limit.
For Newshosting, the usual secure endpoint is `news.newshosting.com` on port
`563`.

For `arr` or `both` mode, all relevant containers must see the same
`/mnt/aiostreams` path. Check that `/dev/fuse` exists on the Linux host and that
the installed Compose files include `docker-compose.aiostreams-fuse.yml`.
Radarr and Sonarr should contain an **AIOStreams Usenet** SABnzbd client using
host `aiostreams`, port `3000`, URL Base `/api/v1/sabnzbd`, and the
`username:password` value from `AIOSTREAMS_AUTH` as the API key.

Newznab/AltHub is configured in **AIOStreams → Addons → Newznab**. The installer
stores the URL and API key locally for reference, but the addon profile itself
is stored in AIOStreams' database and cannot be safely injected through the
bootstrap environment.

For native Decypharr Usenet, check:

```bash
docker compose exec decypharr jq '.usenet' /app/config.json
./manage.sh logs decypharr
```

Radarr and Sonarr should contain a **Decypharr Usenet** SABnzbd client using
host `decypharr`, port `8282`, URL Base `/sabnzbd`, and the Arr host/API
key credentials generated by setup. If you want TorBox torrents preferred,
set `DECYPHARR_USENET_PRIORITY=2` in the installed `.env` and run
`./manage.sh update`; this changes the Arr client priority only. Usenet
provider priority and `backup` flags control NNTP failover inside Decypharr.

### NZBHydra2 is enabled but Prowlarr cannot query it

Open `http://SERVER-IP:5076` (or the custom `TORBOX_NZBHYDRA_PORT`) and finish
NZBHydra2's first-run setup. Add at least one working Usenet indexer there,
then add it to Prowlarr under **Settings → Indexers → Add → Newznab**. From
inside the Docker network, use host `nzbhydra` and port `5076`, not the server's
LAN IP. Test it in Prowlarr, then use **Settings → Apps → Sync Apps Indexers**
if needed.

### "Seerr can't connect to Radarr/Sonarr"

Make sure you're using **container names** (`radarr`, `sonarr`) as the hostname in Seerr, NOT `localhost`. All services communicate using Docker's internal network where each container is reachable by its service name.

### "Seerr can't find/connect to Plex"

Plex and Seerr are on the same Docker bridge network. Use the internal container URL:
```
http://plex:32400
```
If this doesn't work, check that both containers are running (`./manage.sh status`) and on the same network (`docker network inspect torbox-media-server_media-network`).

### Plex only sees new media after a manual scan

Changes inside a remote FUSE mount may not generate the local filesystem events Plex watches. Radarr and Sonarr should notify Plex **after importing** each completed movie or episode. Completion in TorBox alone does not mean the import has finished.

Older installs could skip Plex notifications if Plex was not yet claimed during setup, or keep an existing connection with a stale token or disabled library updates. After claiming Plex, repair the connections from your source checkout:

```bash
cd /path/to/torbox-media-center
git pull --ff-only
bash repair-plex.sh
```

This tests both *arr → Plex connections before saving, creates missing connections, and refreshes existing connections targeting `plex`. It enables import, upgrade and rename events plus **Update Library**, and backs up the original notification settings privately under the install directory. Custom Plex hosts are reported for manual review. No container restart or TorBox configuration change is needed. Scan the library manually once for items that were imported before the repair.

For manual configuration, open **Settings → Connect → Plex Media Server** in both Radarr and Sonarr. Set host `plex`, port `32400`, enable **On Import** (called **On Download** in some versions), **On Upgrade**, and **Update Library**, authenticate with Plex, then **Test** and **Save**. Both applications and Plex share the same `/data` paths, so new connections do not need remote path mappings.

In Plex **Settings → Library**, enable **Scan my library automatically** and choose a periodic scan interval. This matters for TorBox’s remote FUSE mount because remote changes may not produce local filesystem events. Import notifications request a scan; scanning and metadata matching still take time. A successful **Test** verifies the connection, while a new completed import verifies the actual scan trigger.

### How do I find my API keys?

`./manage.sh keys` shows masked values. Use `./manage.sh keys --show-secrets`
to view the full keys and admin credentials locally.

If an older installed script reports `$2: unbound variable`, refresh it from
the updated source checkout (no container restart is needed):

```bash
cd /path/to/torbox-media-center
git pull --ff-only
TORBOX_INSTALL_DIR=/path/to/torbox-media-center/torbox-media-server bash setup.sh --refresh-management
```

Use the management script:
```bash
cd torbox-media-server/
./manage.sh keys
```

Or view a specific service's API key in its web UI: Settings → General → API Key.

### Services take a long time to start

On the first run, Docker pulls all container images (~5–8 GB total) which can take several minutes depending on your internet speed. Subsequent starts are fast (~10 seconds). The setup script waits up to 90 seconds per service for initialization.

### Prowlarr shows "Applications unavailable"

This usually means Radarr or Sonarr hasn't finished starting yet. Wait a minute and refresh. If the problem persists:
1. Go to **Settings → Apps**
2. Click the problematic app (Radarr or Sonarr)
3. Click **Test** - if it fails, verify the URL and API key are correct
4. The internal URLs should be `http://radarr:7878` and `http://sonarr:8989`

### CasaOS: install seemed to work but nothing runs

1. **Check containers are actually up:**
   ```bash
   cd /DATA/AppData/torbox-media-server && ./manage.sh status
   docker ps
   ```
2. **If `manage.sh` is missing**, setup never finished - pull the latest files and re-run with your API key:
   ```bash
   cd /DATA/AppData/torbox-media-server-src
   git pull
   TORBOX_INSTALL_DIR=/DATA/AppData/torbox-media-server TORBOX_CASAOS=true TORBOX_API_KEY=*** bash setup-fixed.sh --yes
   ```
3. **Open services by IP, not localhost** - from another device use `http://YOUR-CASAOS-IP:5055` (Seerr), not `localhost`.
4. **View logs** if a container keeps restarting:
   ```bash
   cd /DATA/AppData/torbox-media-server && ./manage.sh logs decypharr
   ```
5. **`.env` parse error with `\x1b`** - older setup wrote log lines into `.env`. Fix in place:
   ```bash
   grep -v $'\x1b' /DATA/AppData/torbox-media-server/.env > /tmp/torbox.env && mv /tmp/torbox.env /DATA/AppData/torbox-media-server/.env
   cd /DATA/AppData/torbox-media-server && ./manage.sh restart
   ```
   Or re-run the CasaOS curl installer (it auto-repairs `.env` now):
   ```bash
   curl -fsSL https://raw.githubusercontent.com/Screenmax1234/torbox-media-center/main/install-casaos.sh | TORBOX_API_KEY=*** bash
   ```
6. **Radarr/Sonarr unhealthy on first start** - common on slower CasaOS boxes (DB migration can take several minutes):
   ```bash
   sudo chown -R 1000:1000 /DATA/AppData/torbox-media-server/configs /DATA/AppData/torbox-media-server/data
   sudo mkdir -p /DATA/Media/torbox-media
   sudo mount --bind /DATA/Media/torbox-media /DATA/Media/torbox-media 2>/dev/null || true
   sudo mount --make-shared /DATA/Media/torbox-media
   docker logs radarr --tail 50
   docker logs sonarr --tail 50
   cd /DATA/AppData/torbox-media-server-src && git pull
   cp docker-compose.yml /DATA/AppData/torbox-media-server/
   cd /DATA/AppData/torbox-media-server && sudo ./manage.sh restart
   ```
   Wait 3–5 minutes on first boot before checking `docker ps` again.
7. **Radarr/Sonarr password from `.env` does not work** - passwords are written to `.env` at install time but only applied to the apps when auto-config runs. If containers were unhealthy during setup, sync them:
   ```bash
   cd /DATA/AppData/torbox-media-server-src && git pull
   TORBOX_INSTALL_DIR=/DATA/AppData/torbox-media-server SYNC_AUTH_ONLY=true bash setup.sh
   ```
   Or after updating `manage.sh`: `cd /DATA/AppData/torbox-media-server && ./manage.sh reset-auth`

---

## Design Decisions

- **Seerr** instead of Overseerr - Overseerr was archived in 2024; Seerr is the merged successor supporting Plex, Jellyfin, and Emby
- **Byparr** instead of FlareSolverr - FlareSolverr is currently non-functional (Cloudflare detects it); Byparr is a drop-in replacement using the same API
- **FUSE/SYS_ADMIN are opt-in** - Decypharr always owns the TorBox mount; AIOStreams receives its own FUSE capability only in `arr`/`both` Usenet mode, while Plex/Jellyfin/Radarr/Sonarr receive read-only propagated mounts
- **Plex on bridge networking** - Plex runs on the same Docker bridge network as all other services, allowing Seerr to connect via container name (`http://plex:32400`). Host networking was avoided because many Linux firewalls (UFW, firewalld) block traffic from Docker bridge containers to the host, causing Seerr ↔ Plex connectivity failures
- **Plex notifications on Radarr/Sonarr** - requests a Plex library scan when content is imported, upgraded, renamed or deleted, avoiding reliance on file watching through the remote mount. Scanning and metadata matching can still take time
- **LAN-accessible port bindings** - make the stack behave like a normal Docker deployment; use firewall rules and reverse proxy authentication before allowing internet access
- **Mount propagation** - uses `rshared` on Decypharr (the mount source) and `rslave` on media servers (consumers); a systemd service (`torbox-media-server`) handles this automatically on boot, and `manage.sh` re-applies it as a safety net
- **Hardlinks disabled** - debrid setups use symlinks from Decypharr's WebDAV mount, not local files; hardlinks would fail
- **Systemd auto-start** - a `torbox-media-server.service` unit handles mount propagation and container startup on boot, so users never have to manually start services after a reboot
- **Auto-configured Auth** - the setup script pre-seeds `Forms` auth with `DisabledForLocalAddresses` on first boot (so users can reach the UI even if auto-config fails), then uses the API key to programmatically set admin credentials. `SYNC_AUTH_ONLY=true bash setup.sh` and `manage.sh reset-auth` provide manual credential sync
- **Pre-seeded API keys** - generated during setup and injected into config.xml before containers start, enabling fully automated API-based configuration
- **jq for JSON manipulation** - used to modify *arr config via API; auto-installed as a dependency
- **Quality profile upgrades enabled** - without this, Radarr/Sonarr won't replace a 720p version with a 1080p one; most users want automatic upgrades
- **Latest stable image tags with rollback overrides** - the normal path follows upstream security releases; set image variables in `.env` to release tags or digests when a reproducible rollback is needed
- **Decypharr config directory mounted to `/app`** - the entire `configs/decypharr/` directory is bind-mounted to `/app` (not just `config.json`) because Decypharr attempts to `chown` the `/app` directory contents on startup; a file-level bind mount causes "Operation not permitted" errors and crash-loops
- **Decypharr credentials pre-seeded** - generated during setup and injected into config.json, eliminating manual credential creation
- **AIOStreams is an optional Compose overlay** - direct-streaming users receive only the AIOStreams service; `arr`/`both` users additionally receive `/dev/fuse`, `SYS_ADMIN`, shared mount propagation and the same Usenet mount path in every consumer container
- **Usenet remains zero-media-storage** - AIOStreams exposes verified releases as symlinks and streams their bytes on demand. Its SQLite database, NZB metadata and bounded caches still use local disk, but the media files are not copied into the library

---

## Glossary

New to this? Here's what the key terms mean:

| Term | Meaning |
|------|---------|
| **Debrid** | A cloud downloading service (like TorBox) that downloads torrents for you in the cloud. You stream the files instead of downloading them locally. |
| **Indexer** | A torrent search site (like 1337x). Prowlarr manages your indexers and searches them when Radarr/Sonarr need content. |
| **Quality Profile** | A set of rules for what video quality to accept (e.g., "only 1080p or higher"). Used by Radarr/Sonarr when choosing which torrent to grab. |
| **Root Folder** | The base directory where Radarr/Sonarr store media (e.g., `/movies` or `/tv`). Each movie/show gets its own subfolder. |
| **Symlink** | A "shortcut" file that points to another file. Decypharr creates symlinks that point to TorBox's cloud-mounted files, so Plex/Jellyfin can find them. |
| **Hardlink** | A direct reference to file data on the same filesystem. Doesn't work with cloud mounts, which is why the setup disables them. |
| **WebDAV** | A protocol for accessing remote files over the internet, like a network drive. TorBox exposes your downloaded files via WebDAV. |
| **FUSE** | "Filesystem in Userspace" - lets rclone mount TorBox's WebDAV as if it were a local drive. |
| **Mount Propagation** | A Linux kernel feature that lets one container's mounted drives be visible to other containers. Needed so Plex/Jellyfin can see Decypharr's WebDAV mount. |
| **rclone** | A tool that mounts cloud storage (like TorBox's WebDAV) as a local filesystem. Built into Decypharr. |
| **Claim Token** | A one-time code from Plex that links a new Plex server to your Plex account. Expires after 4 minutes. |
| **API Key** | A secret password that services use to talk to each other. The setup script generates these automatically. |
| ***arr suite** | Collective name for the automation apps built around the Servarr project: Radarr, Sonarr, Prowlarr, etc. |
| **Usenet provider** | A service such as Newshosting that supplies NNTP access to Usenet articles. |
| **Newznab indexer** | A searchable Usenet catalog that returns NZB results, such as an AltHub-compatible endpoint. |
| **AIOStreams** | Optional self-hosted streaming service with built-in NNTP playback and a SABnzbd-compatible API. |

---

## Contributing

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on submitting issues, bug reports, and pull requests.

---

## License

MIT - see [LICENSE](LICENSE) for details.
