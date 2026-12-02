# EasyFetch Backend

A small Express server that downloads videos from YouTube, X (Twitter), and Instagram using [yt-dlp](https://github.com/yt-dlp/yt-dlp). It serves HTTPS on port 443 and redirects HTTP on port 80 directly, without a reverse proxy.

## Requirements

- Node.js 22+ (used as yt-dlp's JavaScript runtime; see below)
- `dotenv` (installed via `npm install`)
- `yt-dlp` executable (included in this repository as `./yt-dlp`)
- `ffmpeg` on `PATH` (yt-dlp needs it to merge separate video/audio streams)

## Setup

```bash
npm install
```

Always run from the repo root: `DOWNLOAD_DIR` and the default `YTDL_EXECUTABLE` are resolved relative to the current working directory.

`.env` is loaded automatically at startup by `dotenv` (`import "dotenv/config"` is the first import in `routes.js`). Values already set in the shell take precedence over the file.

### VPS quick setup

`setup.sh` performs the full production setup in one pass: installs `ffmpeg` and npm dependencies, writes missing `.env` variables, copies certificates from Let's Encrypt, grants Node access to ports 80/443 (via `setcap`, falling back to `authbind`), stops nginx/apache if running, opens ufw ports if active, installs and starts a systemd service, and adds a Certbot renewal hook. It is safe to re-run and never overwrites `.env`, certs, or `cookie.txt`.

```bash
git clone <this-repo> ~/EasyFetch-Backend
cd ~/EasyFetch-Backend
bash setup.sh
```

Certificates must already be in `certs/` (`fullchain.pem` + `privkey.pem`) or exist under `/etc/letsencrypt/live/$DOMAIN/`. To have the script obtain them with Certbot's standalone mode instead, run `OBTAIN_CERT=1 DOMAIN=backend.transends.space bash setup.sh` (DNS must already point at the VPS and port 80 must be free).

Afterwards, place a freshly exported `cookie.txt` in the repo root if YouTube downloads are needed, and open TCP 80/443 in the cloud security group.

## Development (plain HTTP)

With no `TLS_KEY`/`TLS_CERT` set, the server behaves like a normal local dev server (`http://127.0.0.1:8000` by default). The committed `.env` enables production TLS, so for local development set both values to empty (or remove them):

```env
TLS_KEY=
TLS_CERT=
```

Then run:

```bash
npm start
```

## Production (HTTPS :443 + HTTP :80)

Set **both** `TLS_KEY` and `TLS_CERT` to switch into production mode. The app then:

- serves the API and `/downloads/<file>` over HTTPS on `HTTPS_PORT` (default `443`)
- redirects every HTTP request on `HTTP_PORT` (default `80`) to `https://<host>/<path>` with a 301
- binds to `0.0.0.0` unless `HOST` is set explicitly
- ignores `PORT` (use `HTTPS_PORT` / `HTTP_PORT` to override)

```env
TLS_KEY=./certs/privkey.pem
TLS_CERT=./certs/fullchain.pem
PUBLIC_HOST=backend.transends.space
```

Use `fullchain.pem`, not `cert.pem`. `PUBLIC_HOST` is optional; when set, the HTTP→HTTPS redirect always uses that canonical hostname instead of the request's `Host` header.

### 1. Make the certificate readable by the app user

Let's Encrypt stores `privkey.pem` as `0600 root` behind a `0700` archive directory, so the app user usually cannot read it in place. Copy it into a directory the app user owns after issuance/renewal:

```bash
sudo install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/backend/certs
sudo install -m 600 -o ubuntu -g ubuntu \
  /etc/letsencrypt/live/backend.transends.space/fullchain.pem \
  /etc/letsencrypt/live/backend.transends.space/privkey.pem \
  /home/ubuntu/backend/certs/
```

`certs/` is git-ignored.

### 2. Allow binding to ports 80 and 443 as a non-root user

```bash
sudo setcap 'cap_net_bind_service=+ep' "$(readlink -f "$(which node)")"
```

Note: upgrading Node replaces the binary and clears this capability. If you use systemd, prefer `AmbientCapabilities=CAP_NET_BIND_SERVICE` in the `[Service]` section instead.

### 3. Start it

```bash
npm start
```

With systemd, use `ExecStart=/usr/bin/npm start` (or `/usr/bin/node routes.js`) with `WorkingDirectory=/home/ubuntu/backend` — `dotenv` loads `.env` either way, so no `EnvironmentFile` is needed. Open ports 80 and 443 in your firewall / security group.

### 4. Certificate renewal

Node loads the certificate once at startup; the process reloads it in place on `SIGHUP`, so active downloads are not interrupted. Add a Certbot deploy hook:

```bash
sudo tee /etc/letsencrypt/renewal-hooks/deploy/easyfetch.sh <<'EOF'
#!/bin/sh
install -m 600 -o ubuntu -g ubuntu \
  /etc/letsencrypt/live/backend.transends.space/fullchain.pem \
  /etc/letsencrypt/live/backend.transends.space/privkey.pem \
  /home/ubuntu/backend/certs/
pkill -HUP -f 'node.*routes.js'
EOF
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/easyfetch.sh
```

If the app runs under systemd, a simple `systemctl restart easyfetch` in that hook works too.

## Usage

```bash
curl -X POST https://backend.transends.space/yt \
  -H "Content-Type: application/json" \
  -d '{"url":"https://www.youtube.com/watch?v=dQw4w9WgXcQ"}'
```

Response:

```json
{ "message": "success", "fileName": "dQw4w9WgXcQ-<uuid>.mp4" }
```

The returned file is then available at `https://backend.transends.space/downloads/<fileName>` (byte-range requests are supported, so browsers can seek in the video).

### Endpoints

| Method | Path     | Description                |
| ------ | -------- | -------------------------- |
| POST   | `/yt`    | Download a YouTube video   |
| POST   | `/x`     | Download an X/Twitter post |
| POST   | `/insta` | Download an Instagram post |
| GET    | `/downloads/<file>` | Stream a downloaded file |

All POST endpoints accept a JSON body of `{ "url": "<video-url>" }`.

Downloaded files are written to the `videos/` directory.

## Notes

- At most 3 downloads run concurrently; additional requests wait in a queue.
- Downloads are limited to 1080p and merged into MP4.
- yt-dlp 2026.x needs an external JavaScript runtime to solve YouTube's JS
  challenges; without one YouTube downloads fail with
  `Sign in to confirm you're not a bot`. Only `deno` is enabled by default, so
  this server enables `node` via `--js-runtimes node` (override with
  `YTDL_JS_RUNTIME`). Install `deno` instead and set `YTDL_JS_RUNTIME=deno` if
  you prefer the recommended runtime.
- The `videos/`, `certs/`, and `.env` entries are git-ignored.
