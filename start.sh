#!/bin/sh
# my-iptv-channel: loop the sources in playlist.txt into one 24/7 HLS channel.
#
# FFmpeg re-encodes the sources (logo + scrolling banner overlaid) and Nginx
# serves the result at /live/stream.m3u8. If FFmpeg exits for any reason -
# a dropped source, a network hiccup - it is restarted automatically, so the
# channel comes back on its own instead of the container dying.

APP_DIR=${APP_DIR:-/app}
LIVE_DIR=${LIVE_DIR:-$APP_DIR/live}
PLAYLIST=${PLAYLIST:-$APP_DIR/playlist.txt}
NGINX_BIN=${NGINX_BIN:-nginx}
NGINX_CONF=${NGINX_CONF:-/etc/nginx/nginx.conf}

PORT=${PORT:-8080}
WIDTH=${WIDTH:-1920}
HEIGHT=${HEIGHT:-1080}
FPS=${FPS:-30}
VIDEO_BITRATE=${VIDEO_BITRATE:-2500k}
AUDIO_BITRATE=${AUDIO_BITRATE:-128k}
BUFSIZE=${BUFSIZE:-5000k}
# 0 = let FFmpeg use all available CPU cores.
THREADS=${THREADS:-0}
BANNER_TEXT=${BANNER_TEXT:-Welcome to my tv channel, max tv 24/7, any req just now added your req tnx ji }
# Set LOGO_URL to an empty value to run without a logo, or mount your own
# logo.png / logo.jpg into the app directory.
LOGO_URL=${LOGO_URL-https://image.winudf.com/v2/image1/Y29tLm1heHR2Lm1heHR2aXB0dmJveF9zY3JlZW5fN18xNTUzNDQzMTczXzA0NQ/screen-7.jpg?fakeurl=1&type=.jpg}
LOGO_FILE=${LOGO_FILE:-}
RESTART_DELAY=${RESTART_DELAY:-3}

FFMPEG_PID=""

log() {
    echo "[my-iptv-channel] $*"
}

# --- logo -------------------------------------------------------------------
# A missing or broken logo must never stop the channel: if no usable logo is
# found, the stream simply runs without the overlay.
logo_is_valid() {
    [ -n "$1" ] && [ -s "$1" ] &&
        ffprobe -v error -select_streams v:0 \
            -show_entries stream=codec_type -of csv=p=0 "$1" 2>/dev/null |
            grep -q video
}

resolve_logo() {
    if logo_is_valid "$LOGO_FILE"; then
        return 0
    fi
    LOGO_FILE=""

    for candidate in "$APP_DIR/logo.png" "$APP_DIR/logo.jpg" "$APP_DIR/logo.jpeg"; do
        if logo_is_valid "$candidate"; then
            LOGO_FILE=$candidate
            log "using logo file: $LOGO_FILE"
            return 0
        fi
    done

    if [ -n "$LOGO_URL" ]; then
        if wget -q -T 10 -O /tmp/logo.download "$LOGO_URL" &&
            logo_is_valid /tmp/logo.download; then
            mv /tmp/logo.download /tmp/logo.img
            LOGO_FILE=/tmp/logo.img
            log "logo downloaded from LOGO_URL"
            return 0
        fi
        log "logo download failed, streaming without a logo"
    fi
    return 0
}

# --- banner font ------------------------------------------------------------
find_font() {
    for candidate in \
        /usr/share/fonts/dejavu/DejaVuSans-Bold.ttf \
        /usr/share/fonts/ttf-dejavu/DejaVuSans-Bold.ttf \
        /usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf; do
        if [ -f "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    find /usr/share/fonts -name 'DejaVuSans-Bold.ttf' 2>/dev/null | head -n 1
}

# --- nginx ------------------------------------------------------------------
write_nginx_conf() {
    cat > "$NGINX_CONF" <<EOF
pid /tmp/nginx.pid;
error_log /dev/stderr warn;

events {
    worker_connections 256;
}

http {
    access_log /dev/stdout;
    sendfile on;
    default_type application/octet-stream;

    types {
        application/vnd.apple.mpegurl m3u8;
        video/mp2t                    ts;
        text/plain                    txt;
    }

    server {
        listen $PORT;

        location = / {
            default_type text/plain;
            return 200 "my-iptv-channel is running\nStream: /live/stream.m3u8\n";
        }

        location = /health {
            access_log off;
            default_type text/plain;
            return 200 "OK\n";
        }

        location /live/ {
            root $APP_DIR;
            # Playlists and segments must never be cached, otherwise
            # players keep serving a stale playlist and stall.
            add_header Cache-Control "no-cache, no-store, must-revalidate" always;
            add_header Access-Control-Allow-Origin "*" always;
            add_header Access-Control-Allow-Methods "GET, HEAD, OPTIONS" always;
        }
    }
}
EOF
}

# --- shutdown ---------------------------------------------------------------
shutdown() {
    log "shutting down"
    if [ -n "$FFMPEG_PID" ]; then
        kill "$FFMPEG_PID" 2>/dev/null
    fi
    "$NGINX_BIN" -c "$NGINX_CONF" -s quit 2>/dev/null
    exit 0
}
trap shutdown INT TERM

# --- main -------------------------------------------------------------------
if [ ! -s "$PLAYLIST" ]; then
    log "playlist not found or empty: $PLAYLIST"
    exit 1
fi

mkdir -p "$LIVE_DIR"
printf '%s' "$BANNER_TEXT" > /tmp/banner.txt
FONT_FILE=$(find_font)
if [ -z "$FONT_FILE" ]; then
    log "banner font not found, streaming without a banner"
fi

write_nginx_conf
if ! "$NGINX_BIN" -c "$NGINX_CONF" -t; then
    log "nginx configuration test failed"
    exit 1
fi
"$NGINX_BIN" -c "$NGINX_CONF"
log "serving http://0.0.0.0:$PORT/live/stream.m3u8 (${WIDTH}x${HEIGHT}, video $VIDEO_BITRATE, audio $AUDIO_BITRATE)"

GOP=$((FPS * 4))
LOGO_WIDTH=$((WIDTH / 12))
LOGO_MARGIN=$((WIDTH / 128))
[ "$LOGO_MARGIN" -lt 5 ] && LOGO_MARGIN=5
BANNER_HEIGHT=$((HEIGHT / 13))
BANNER_FONTSIZE=$((HEIGHT / 25))
BANNER_TEXT_Y=$((HEIGHT - BANNER_HEIGHT + (BANNER_HEIGHT - BANNER_FONTSIZE) / 2))
BANNER_SPEED=$((WIDTH / 9))

while true; do
    # Start each run with a clean playlist so players never see segments
    # from a previous run.
    rm -f "$LIVE_DIR/stream.m3u8" "$LIVE_DIR"/stream_*.ts

    resolve_logo

    # Keep the source aspect ratio: scale to fit, then pad to the frame.
    FILTER="[0:v]scale=$WIDTH:$HEIGHT:force_original_aspect_ratio=decrease,pad=$WIDTH:$HEIGHT:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS[base]"
    CURRENT=base
    if [ -n "$LOGO_FILE" ]; then
        FILTER="$FILTER;[1:v]scale=$LOGO_WIDTH:-1[logo];[$CURRENT][logo]overlay=W-w-$LOGO_MARGIN:$LOGO_MARGIN[with_logo]"
        CURRENT=with_logo
    fi
    if [ -n "$FONT_FILE" ] && [ -n "$BANNER_TEXT" ]; then
        FILTER="$FILTER;[$CURRENT]drawbox=y=ih-$BANNER_HEIGHT:color=black@0.6:width=iw:height=$BANNER_HEIGHT:t=fill,drawtext=fontfile=$FONT_FILE:textfile=/tmp/banner.txt:expansion=none:fontcolor=yellow:fontsize=$BANNER_FONTSIZE:x=w-mod(t*$BANNER_SPEED\\,w+text_w):y=$BANNER_TEXT_Y,format=yuv420p[v_out]"
    else
        FILTER="$FILTER;[$CURRENT]format=yuv420p[v_out]"
    fi

    set -- -nostdin -hide_banner -loglevel info \
        -re -f concat -safe 0 \
        -protocol_whitelist file,http,https,tcp,tls \
        -stream_loop -1 -i "$PLAYLIST"
    if [ -n "$LOGO_FILE" ]; then
        set -- "$@" -loop 1 -framerate 1 -i "$LOGO_FILE"
    fi
    set -- "$@" \
        -filter_complex "$FILTER" \
        -map "[v_out]" -map "0:a?" \
        -c:v libx264 -preset ultrafast -tune zerolatency \
        -b:v "$VIDEO_BITRATE" -maxrate "$VIDEO_BITRATE" -bufsize "$BUFSIZE" \
        -g "$GOP" -keyint_min "$GOP" -sc_threshold 0 \
        -threads "$THREADS" \
        -c:a aac -b:a "$AUDIO_BITRATE" -ar 44100 -ac 2 \
        -avoid_negative_ts make_zero \
        -f hls -hls_time 4 -hls_list_size 5 \
        -hls_flags delete_segments+independent_segments \
        -hls_segment_filename "$LIVE_DIR/stream_%05d.ts" \
        "$LIVE_DIR/stream.m3u8"

    ffmpeg "$@" &
    FFMPEG_PID=$!
    wait "$FFMPEG_PID"
    STATUS=$?
    FFMPEG_PID=""

    log "ffmpeg exited (status $STATUS), restarting in ${RESTART_DELAY}s"
    sleep "$RESTART_DELAY" &
    wait $!
done
