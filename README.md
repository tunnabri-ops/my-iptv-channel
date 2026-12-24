# my-iptv-channel

Turn a list of video sources into your own personal 24/7 TV channel.

FFmpeg plays the sources in `playlist.txt` one after another, overlays
a scrolling headline ticker and a news-style time logo at the bottom
right (Bengali-digit clock over the channel logo), and re-encodes
everything into one live HLS stream. Nginx serves the stream, so any
IPTV player, VLC, or web player that supports HLS can play it.

The default output is 1080p (1920x1080 at 30 fps, 2500k video, 128k audio).
Re-encoding 1080p in real time needs a decent CPU - 2 cores is a comfortable
minimum. On a smaller server, lower `WIDTH`, `HEIGHT` and `VIDEO_BITRATE`
(see Configuration).

## Quick start

With Docker Compose:

```bash
git clone https://github.com/tunnabri-ops/my-iptv-channel.git
cd my-iptv-channel
docker compose up -d --build
```

Or with plain Docker:

```bash
docker build -t my-iptv-channel .
docker run -d --name my-iptv-channel --restart unless-stopped \
  -p 8080:8080 my-iptv-channel
```

Then play the channel:

```
http://YOUR-SERVER:8080/live/master.m3u8
```

For example, in VLC: **Media → Open Network Stream**, paste the URL above.
From a terminal:

```bash
ffplay http://localhost:8080/live/master.m3u8
```

Check that the server is up:

```bash
curl http://localhost:8080/health
# OK
```

## Playlist

`playlist.txt` uses FFmpeg's concat format, one source per line. Sources can
be direct video files or stream URLs. They play in order, one after
another: when a source finishes it leaves the rotation and the next
source plays, and after the last source the rotation starts again:

```
file 'https://example.com/movie-1.mp4'
file 'https://example.com/movie-2.mp4'
file 'https://example.com/live-stream.m3u8'
```

With Docker Compose the playlist is mounted from the host, so edit
`playlist.txt` and restart the container (`docker compose restart`) to apply
changes - no rebuild needed.

Only add sources you have the right to stream.

## Configuration

Everything is configured with environment variables:

| Variable        | Default  | Description                                  |
| --------------- | -------- | -------------------------------------------- |
| `PORT`          | `8080`   | Port Nginx listens on                        |
| `WIDTH`         | `1920`   | Output width in pixels                       |
| `HEIGHT`        | `1080`   | Output height in pixels                      |
| `FPS`           | `30`     | Output frame rate                            |
| `VIDEO_BITRATE` | `2500k`  | Video bitrate                                |
| `AUDIO_BITRATE` | `128k`   | Audio bitrate                                |
| `NEWS_LABEL`    | `ZIBO TV` | Red label on the left of the news banner   |
| `HEADLINE_TEXT` | see below | Static headline, shown until the feed loads |
| `HEADLINE_FEED_URL` | (empty) | RSS feed URL for live ticker headlines; empty = static text |
| `HEADLINE_REFRESH` | `600` | Seconds between headline feed fetches |
| `HEADLINE_COUNT` | `10` | Stories joined into the ticker line |
| `THREADS`       | `2`      | Encoder threads; raise on bigger servers     |
| `TZ`            | `Asia/Dhaka` | Timezone for the on-screen clock          |
| `SHOW_CLOCK`    | `1`      | Set to `0` to hide the time-logo overlay     |
| `SOURCE_START`  | `20`     | Start from this source number in playlist.txt |
| `SCHEDULE_EPOCH` | `1798091100` | Unix time the rotation starts; restarts resume at the scheduled source and offset |
| `SOURCE_MAX_DURATION` | `3600` | Longest an unknown-duration source may play, in seconds |
| `STALL_TIMEOUT` | `45`     | Skip a source after this many seconds without a new segment |
| `ABR`           | `1`      | Adaptive ladder 1080p/720p/360p; `0` = single rendition |
| `LOGO_URL`      | see below | Logo image URL; set to empty for no logo    |

Sources keep their original aspect ratio - they are scaled to fit the output
frame and padded, never stretched.

Example with a smaller picture (for a weak server) and a custom banner:

```bash
docker run -d --name my-iptv-channel --restart unless-stopped \
  -p 8080:8080 \
  -e WIDTH=1280 -e HEIGHT=720 -e VIDEO_BITRATE=1500k -e BUFSIZE=3000k \
  -e HEADLINE_TEXT="Welcome to ZIBO TV" \
  my-iptv-channel
```

The logo and banner scale automatically with the output size. The
headline scrolls right to left like a TV news ticker, sliding under the
fixed ZIBO TV label.

### Logo

The channel's only on-screen logo is the time logo at the bottom right,
above the ticker. To use a different logo file, in order of priority:

1. Mount your own file over it: `-v ./my-logo.png:/app/logo.png:ro`
2. Replace `logo.png` in the repository and rebuild.
3. Point `LOGO_URL` at an image URL (used only when no logo file exists).

If the logo cannot be downloaded or is not a valid image, the channel still
starts - it just runs without the overlay.

## Deploying on Render or a similar platform

The app listens on the `PORT` environment variable, so it works as-is on
platforms that assign a port (Render, Railway, Fly.io). Point the platform
health check at `/health`.

Run exactly **one instance** and keep autoscaling off: the HLS segments live
on the instance's local disk, so multiple instances would each encode their
own stream and players would get inconsistent playlists.

## Adaptive quality and live join

The stream is published as an adaptive (ABR) HLS ladder - 1080p, 720p
and 360p in one `master.m3u8`. Players pick the rendition that fits the
viewer's network and switch up or down automatically when conditions change,
instead of buffering. Keyframes are aligned across renditions so switching
is clean.

It is a live channel, not a video file: the playlist only holds the last few
segments, so anyone who opens the stream joins at the live point, never from
the beginning. The old `/live/stream.m3u8` link serves the same master
playlist, so existing links keep working.

## Reliability

- **One after another:** each source plays in its own FFmpeg run. When
  it finishes - or fails, or stalls for `STALL_TIMEOUT` seconds - it is
  removed from the rotation and the next source plays. Sources are
  never deleted from `playlist.txt`; a finished source returns when
  the rotation comes around again.
- **Dead sources are skipped:** before a rotation starts, every link
  is probed (in parallel) and links that do not answer are left out,
  so the next working link plays.
- **Restarts resume the programme:** the rotation is a fixed timeline
  anchored at `SCHEDULE_EPOCH`. If the encoder or the container
  restarts, playback resumes at the source and offset the schedule
  calls for, instead of going back to the first source.
- **Seamless transitions:** the HLS playlist is appended to between
  sources, so segment numbering keeps advancing and players ride
  through the change of programme.
- **No stale playlists:** HLS playlists and segments are served with
  `Cache-Control: no-cache`, so players never stall on a cached playlist.
- **Health check:** the image ships a Docker `HEALTHCHECK` that verifies
  Nginx answers and a stream playlist exists.

## How it works

```
playlist.txt ──► probe sources, build the rotation schedule
                      │
                      ▼
              FFmpeg per source (scale/pad, time logo + ticker, x264/AAC)
                      │
                      ▼
              /app/live/master.m3u8 + rendition playlists + .ts segments
                      │
                      ▼
              Nginx on port 8080 ──► players
```

- `Dockerfile` - Alpine image with FFmpeg and Nginx.
- `start.sh` - generates the Nginx config, probes the sources, and
  plays them one after another on the schedule.
- `playlist.txt` - the sources to play in rotation.
- `docker-compose.yml` - one-command deployment with the playlist mounted
  from the host.

## License

[MIT](LICENSE)
