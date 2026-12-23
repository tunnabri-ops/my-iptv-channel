#!/bin/sh
# my-iptv-channel: loop the sources in playlist.txt into one 24/7 HLS channel.
#
# FFmpeg re-encodes the sources (channel logo + static news banner
# overlaid) and Nginx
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
# Encoder threads. 2 matches a 2-CPU instance; raise it on bigger
# servers, or set 0 to let FFmpeg decide (it may overshoot in containers).
THREADS=${THREADS:-2}
# News ticker at the bottom of the screen: a red label fixed on the left
# and a headline scrolling right to left, like a TV news channel.
# BANNER_TEXT is still honoured as an alias for HEADLINE_TEXT.
NEWS_LABEL=${NEWS_LABEL:-ZIBO TV}
HEADLINE_TEXT=${HEADLINE_TEXT:-${BANNER_TEXT:-Welcome to ZIBO TV | Zibo Play BD-তে আপনার টিভি চ্যানেল যুক্ত করতে, চ্যানেল ফিড ও পার্টনারশিপের জন্য যোগাযোগ করুন। Helpline: 01824124255 | www.ziboplay.co}}
# Optional live headlines from an RSS news feed, refreshed in the
# background and scrolled in the ticker. Empty (the default) scrolls the
# static HEADLINE_TEXT; set it to an RSS URL, e.g.
# https://www.risingbd.com/rss/rss.xml, for live news headlines.
HEADLINE_FEED_URL=${HEADLINE_FEED_URL-}
HEADLINE_REFRESH=${HEADLINE_REFRESH:-600}
HEADLINE_COUNT=${HEADLINE_COUNT:-10}
# The bundled logo.png is used by default. Set LOGO_URL to fetch a different
# logo at startup, or mount your own logo.png / logo.jpg into the app
# directory to override both.
LOGO_URL=${LOGO_URL:-}
LOGO_FILE=${LOGO_FILE:-}
RESTART_DELAY=${RESTART_DELAY:-3}
# On-screen clock timezone (needs the tzdata package in the image).
TZ=${TZ:-Asia/Dhaka}
export TZ
SHOW_CLOCK=${SHOW_CLOCK:-1}
# Adaptive bitrate ladder (1080p/720p/360p) so players can switch
# resolution up or down with the viewer's network. Set ABR=0 for a single
# rendition at WIDTHxHEIGHT.
ABR=${ABR:-1}

FFMPEG_PID=""
FEED_PID=""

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

find_bengali_font() {
    find /usr/share/fonts \( -iname 'NotoSansBengali-Bold.ttf' \
        -o -iname 'NotoSerifBengali-Bold.ttf' \
        -o -iname '*Bengali*Bold.ttf' \) 2>/dev/null | head -n 1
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
            return 200 "my-iptv-channel is running\nStream: /live/master.m3u8\n";
        }

        location = /health {
            access_log off;
            default_type text/plain;
            return 200 "OK\n";
        }

        # Old single-rendition link keeps working. Served internally
        # rather than redirected: behind a TLS-terminating proxy an
        # absolute redirect would point at http://host:PORT, which
        # players cannot reach.
        location = /live/stream.m3u8 {
            rewrite ^ /live/master.m3u8 last;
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

# --- headline feed ------------------------------------------------------------
# Pull the newest item titles out of an RSS feed and join them into one
# ticker line. A failed fetch keeps whatever headline is already showing.
fetch_headlines() {
    titles=$(curl -fsSL -m 15 -A "Mozilla/5.0 (compatible; my-iptv-channel)" "$HEADLINE_FEED_URL" 2>/tmp/feed-error.log |
        tr '\n' ' ' |
        sed 's/<item>/\n<item>/g' |
        grep '<item>' |
        head -n "$HEADLINE_COUNT" |
        sed -e 's/.*<title><!\[CDATA\[//' -e 's/\]\]><\/title>.*//' \
            -e 's/.*<title>//' -e 's/<\/title>.*//' \
            -e 's/&amp;/\&/g' -e 's/&quot;/"/g' -e "s/&#39;/'/g" \
            -e 's/&lt;/</g' -e 's/&gt;/>/g' \
            -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' |
        grep -v '^$' |
        sed 's/$/  •  /' |
        tr -d '\n')
    if [ -n "$titles" ]; then
        if [ "$titles" != "$(cat /tmp/headline.txt 2>/dev/null)" ]; then
            printf '%s' "$titles" > /tmp/headline.txt.tmp &&
                mv /tmp/headline.txt.tmp /tmp/headline.txt
            # Restart the encoder so the ticker strip is re-rendered.
            if [ -s /tmp/ffmpeg.pid ]; then
                kill "$(cat /tmp/ffmpeg.pid)" 2>/dev/null
            fi
        fi
        log "headline feed updated ($HEADLINE_COUNT stories)"
    else
        log "headline feed fetch failed, keeping current headline: $(head -c 200 /tmp/feed-error.log 2>/dev/null)"
    fi
}

headline_feed_loop() {
    while true; do
        fetch_headlines
        sleep "$HEADLINE_REFRESH"
    done
}

# --- shutdown ---------------------------------------------------------------
shutdown() {
    log "shutting down"
    if [ -n "$FFMPEG_PID" ]; then
        kill "$FFMPEG_PID" 2>/dev/null
    fi
    if [ -n "$FEED_PID" ]; then
        kill "$FEED_PID" 2>/dev/null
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
printf '%s' "$NEWS_LABEL" > /tmp/news-label.txt
printf '%s' "$HEADLINE_TEXT" > /tmp/headline.txt
if [ -n "$HEADLINE_FEED_URL" ]; then
    headline_feed_loop &
    FEED_PID=$!
fi
FONT_FILE=$(find_font)
# Prefer a Bengali font for the headline; fall back to the banner font.
# Bundled merged Latin+Bengali font: the stock Bengali font has no Latin
# glyphs, so mixed headlines would render as boxes.
HEADLINE_FONT=""
[ -s "$APP_DIR/headline-font.ttf" ] && HEADLINE_FONT="$APP_DIR/headline-font.ttf"
[ -z "$HEADLINE_FONT" ] && HEADLINE_FONT=$(find_bengali_font)
[ -z "$HEADLINE_FONT" ] && HEADLINE_FONT=$FONT_FILE
if [ -z "$FONT_FILE" ]; then
    log "banner font not found, streaming without a banner"
fi

write_nginx_conf
if ! "$NGINX_BIN" -c "$NGINX_CONF" -t; then
    log "nginx configuration test failed"
    exit 1
fi
"$NGINX_BIN" -c "$NGINX_CONF"
log "serving http://0.0.0.0:$PORT/live/master.m3u8 (${WIDTH}x${HEIGHT} top rendition, ABR=$ABR)"

GOP=$((FPS * 4))
LOGO_WIDTH=$((WIDTH / 8))
LOGO_MARGIN=$((WIDTH / 128))
[ "$LOGO_MARGIN" -lt 5 ] && LOGO_MARGIN=5
BANNER_HEIGHT=$((HEIGHT / 13))
BANNER_FONTSIZE=$((HEIGHT / 25))
BANNER_TEXT_Y=$((HEIGHT - BANNER_HEIGHT + (BANNER_HEIGHT - BANNER_FONTSIZE) / 2))
NEWS_LABEL_WIDTH=$((WIDTH / 7))
# News-style time logo, bottom-right above the ticker - the channel's
# only logo: Bengali-digit clock over the ZIBO PLAY logo and a world-map
# strip (clock-logo.png). clock-font.ttf maps the ASCII digits strftime
# produces onto Bengali digit glyphs.
CLOCK_W=$((WIDTH * 5 / 32))
CLOCK_H=$((CLOCK_W * 232 / 300))
CLOCK_X=$((WIDTH - CLOCK_W - LOGO_MARGIN))
CLOCK_Y=$((HEIGHT - BANNER_HEIGHT - CLOCK_H - LOGO_MARGIN))
CLOCK_FONTSIZE=$((HEIGHT / 27))
CLOCK_TIME_Y=$((CLOCK_Y + HEIGHT / 135))
CLOCK_LOGO_FILE=""
[ -s "$APP_DIR/clock-logo.png" ] && CLOCK_LOGO_FILE="$APP_DIR/clock-logo.png"
CLOCK_FONT="$FONT_FILE"
[ -s "$APP_DIR/clock-font.ttf" ] && CLOCK_FONT="$APP_DIR/clock-font.ttf"
HEADLINE_SPEED=${HEADLINE_SPEED:-$((WIDTH / 12))}

# Sources play one after another. Before each run, probe every source
# and keep only the ones that answer, so a dead link is skipped and the
# next link plays instead of the channel getting stuck on it.
ACTIVE_PLAYLIST=/tmp/playlist-active.txt
# Start streaming from this source number in playlist.txt (1 = first).
SOURCE_START=${SOURCE_START:-20}
build_active_playlist() {
    # Probe in parallel batches so a long playlist does not keep the
    # channel down for minutes at every restart.
    probe_dir=/tmp/source-probe
    rm -rf "$probe_dir"
    mkdir -p "$probe_dir"
    total=0
    running=0
    while IFS= read -r line || [ -n "$line" ]; do
        src=$(printf '%s' "$line" | sed -n "s/^file[[:space:]]*'\(.*\)'.*/\1/p")
        [ -z "$src" ] && continue
        total=$((total + 1))
        if [ "$total" -lt "$SOURCE_START" ]; then
            log "skipping source $total (starting from source $SOURCE_START)"
            continue
        fi
        printf '%s' "$src" > "$probe_dir/$total.src"
        (
            if ffprobe -v error -rw_timeout 8000000 \
                   -show_entries stream=codec_type -of csv=p=0 "$src" 2>/dev/null |
                   grep -q video; then
                : > "$probe_dir/$total.ok"
            fi
        ) &
        running=$((running + 1))
        if [ "$running" -ge 20 ]; then
            wait
            running=0
        fi
    done < "$PLAYLIST"
    wait

    : > "$ACTIVE_PLAYLIST.tmp"
    alive=0
    n=$SOURCE_START
    while [ "$n" -le "$total" ]; do
        if [ -e "$probe_dir/$n.ok" ]; then
            printf "file '%s'\n" "$(cat "$probe_dir/$n.src")" >> "$ACTIVE_PLAYLIST.tmp"
            alive=$((alive + 1))
        elif [ -e "$probe_dir/$n.src" ]; then
            log "source $n not responding, skipping"
        fi
        n=$((n + 1))
    done
    rm -rf "$probe_dir"
    if [ "$alive" -gt 0 ]; then
        mv "$ACTIVE_PLAYLIST.tmp" "$ACTIVE_PLAYLIST"
        log "sources ready: $alive of $total"
    else
        # Nothing answered; try the full list anyway and retry next run.
        rm -f "$ACTIVE_PLAYLIST.tmp"
        cp "$PLAYLIST" "$ACTIVE_PLAYLIST"
        log "no source answered the check, trying the full list"
    fi
}

# If a source dies mid-play and segments stop, restart the encoder;
# the source check above then skips the dead link.
watchdog() {
    while kill -0 "$1" 2>/dev/null; do
        sleep 10
        newest=$(ls -t "$LIVE_DIR"/stream_*.ts 2>/dev/null | head -n 1)
        if [ -n "$newest" ]; then
            age=$(( $(date +%s) - $(stat -c %Y "$newest" 2>/dev/null || echo 0) ))
            if [ "$age" -gt 45 ]; then
                log "no new segment for ${age}s, restarting to skip the stuck source"
                kill "$1" 2>/dev/null
                return
            fi
        fi
    done
}

while true; do
    # Start each run with a clean playlist so players never see segments
    # from a previous run.
    rm -f "$LIVE_DIR/master.m3u8" "$LIVE_DIR/stream.m3u8" "$LIVE_DIR"/stream_*.m3u8 "$LIVE_DIR"/stream_*.ts

    resolve_logo
    build_active_playlist

    # Keep the source aspect ratio: scale to fit, then pad to the frame.
    FILTER="[0:v]scale=$WIDTH:$HEIGHT:force_original_aspect_ratio=decrease,pad=$WIDTH:$HEIGHT:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS[base]"
    CURRENT=base
    CLOCK_IDX=""
    if [ "$SHOW_CLOCK" = "1" ] && [ -n "$CLOCK_LOGO_FILE" ] && [ -n "$CLOCK_FONT" ]; then
        CLOCK_IDX=1
        FILTER="$FILTER;[$CLOCK_IDX:v]scale=$CLOCK_W:-1,format=rgba[clock_logo];[$CURRENT][clock_logo]overlay=$CLOCK_X:$CLOCK_Y,drawtext=fontfile=$CLOCK_FONT:text='%I\\:%M\\:%S':expansion=strftime:fontcolor=0x222222:fontsize=$CLOCK_FONTSIZE:x=$CLOCK_X+($CLOCK_W-text_w)/2:y=$CLOCK_TIME_Y[with_clock]"
        CURRENT=with_clock
    fi
    # Render the headline as an image strip: drawtext cannot shape
    # Bengali conjuncts, Pillow/libraqm can. Fall back to drawtext if
    # rendering is unavailable.
    TICKER_IDX=""
    TICKER_W=""
    if [ -n "$FONT_FILE" ] && [ -s /tmp/headline.txt ] &&
       [ -s "$APP_DIR/make_ticker.py" ] && [ -n "$HEADLINE_FONT" ]; then
        TICKER_W=$(python3 "$APP_DIR/make_ticker.py" /tmp/headline.txt \
            "$HEADLINE_FONT" "$BANNER_FONTSIZE" "$BANNER_HEIGHT" \
            /tmp/ticker-strip.png 2>/dev/null)
        case "$TICKER_W" in ''|*[!0-9]*) TICKER_W="" ;; esac
        # Pre-rendered strip for the default headline, used when this
        # image's Pillow has no libraqm to shape Bengali text.
        if [ -z "$TICKER_W" ] && [ -s "$APP_DIR/ticker-strip.png" ] &&
           [ "$(cat /tmp/headline.txt)" = "$HEADLINE_TEXT" ] &&
           [ "$WIDTH" = "1920" ] && [ "$HEIGHT" = "1080" ]; then
            cp "$APP_DIR/ticker-strip.png" /tmp/ticker-strip.png
            TICKER_W=3748
        fi
    fi
    if [ -n "$TICKER_W" ]; then
        if [ -n "$CLOCK_IDX" ]; then TICKER_IDX=2; else TICKER_IDX=1; fi
        TICKER_Y=$((HEIGHT - BANNER_HEIGHT))
        # Two copies of the strip chase each other for a seamless loop;
        # the label box is drawn last so text slides under it.
        FILTER="$FILTER;[$TICKER_IDX:v]format=rgba,split=2[tick_a][tick_b]"
        FILTER="$FILTER;[$CURRENT]drawbox=y=ih-$BANNER_HEIGHT:color=black@0.78:width=iw:height=$BANNER_HEIGHT:t=fill[banner_bg]"
        FILTER="$FILTER;[banner_bg][tick_a]overlay=x='$WIDTH-mod(t*$HEADLINE_SPEED\\,$TICKER_W)':y=$TICKER_Y:eval=frame[tick_1]"
        FILTER="$FILTER;[tick_1][tick_b]overlay=x='$WIDTH-mod(t*$HEADLINE_SPEED\\,$TICKER_W)+$TICKER_W':y=$TICKER_Y:eval=frame,drawbox=y=ih-$BANNER_HEIGHT:color=0xC8102E@1:width=$NEWS_LABEL_WIDTH:height=$BANNER_HEIGHT:t=fill,drawtext=fontfile=$FONT_FILE:textfile=/tmp/news-label.txt:expansion=none:fontcolor=white:fontsize=$BANNER_FONTSIZE:x=($NEWS_LABEL_WIDTH-text_w)/2:y=$BANNER_TEXT_Y,format=yuv420p[v_full]"
    elif [ -n "$FONT_FILE" ] && [ -n "$HEADLINE_TEXT" ]; then
        FILTER="$FILTER;[$CURRENT]drawbox=y=ih-$BANNER_HEIGHT:color=black@0.78:width=iw:height=$BANNER_HEIGHT:t=fill,drawtext=fontfile=$HEADLINE_FONT:textfile=/tmp/headline.txt:reload=1:expansion=none:fontcolor=white:fontsize=$BANNER_FONTSIZE:x=$WIDTH-mod(t*$HEADLINE_SPEED\\,$WIDTH-$NEWS_LABEL_WIDTH+text_w):y=$BANNER_TEXT_Y,drawbox=y=ih-$BANNER_HEIGHT:color=0xC8102E@1:width=$NEWS_LABEL_WIDTH:height=$BANNER_HEIGHT:t=fill,drawtext=fontfile=$FONT_FILE:textfile=/tmp/news-label.txt:expansion=none:fontcolor=white:fontsize=$BANNER_FONTSIZE:x=($NEWS_LABEL_WIDTH-text_w)/2:y=$BANNER_TEXT_Y,format=yuv420p[v_full]"
    else
        FILTER="$FILTER;[$CURRENT]format=yuv420p[v_full]"
    fi

    if [ "$ABR" = "1" ]; then
        W720=$((WIDTH * 2 / 3 / 2 * 2));  H720=$((HEIGHT * 2 / 3 / 2 * 2))
        W360=$((WIDTH / 3 / 2 * 2));      H360=$((HEIGHT / 3 / 2 * 2))
        FILTER="$FILTER;[v_full]split=3[v0_in][v1_in][v2_in]"
        FILTER="$FILTER;[v0_in]scale=$WIDTH:$HEIGHT[v0];[v1_in]scale=$W720:$H720[v1]"
        FILTER="$FILTER;[v2_in]scale=$W360:$H360[v2]"
    fi

    set -- -nostdin -hide_banner -loglevel info \
        -re -f concat -safe 0 \
        -protocol_whitelist file,http,https,tcp,tls \
        -stream_loop -1 -i "$ACTIVE_PLAYLIST"
    if [ -n "$CLOCK_IDX" ]; then
        set -- "$@" -loop 1 -framerate 1 -i "$CLOCK_LOGO_FILE"
    fi
    if [ -n "$TICKER_IDX" ]; then
        set -- "$@" -loop 1 -framerate 1 -i /tmp/ticker-strip.png
    fi
    set -- "$@" -filter_complex "$FILTER"
    if [ "$ABR" = "1" ]; then
        # One encode per rendition, keyframes aligned across all of them so
        # players can switch resolution cleanly at segment boundaries.
        # Viewers join at the live edge - the playlist only holds the last
        # few segments, never the start of the programme.
        set -- "$@" \
            -map "[v0]" -map "0:a?" -map "[v1]" -map "0:a?" \
            -map "[v2]" -map "0:a?" \
            -c:v libx264 -preset ultrafast -tune zerolatency \
            -b:v:0 "$VIDEO_BITRATE" -maxrate:v:0 "$VIDEO_BITRATE" -bufsize:v:0 "$BUFSIZE" \
            -b:v:1 1500k -maxrate:v:1 1500k -bufsize:v:1 3000k \
            -b:v:2 450k -maxrate:v:2 450k -bufsize:v:2 900k \
            -g "$GOP" -keyint_min "$GOP" -sc_threshold 0 \
            -threads "$THREADS" \
            -c:a aac -b:a:0 "$AUDIO_BITRATE" -b:a:1 96k -b:a:2 64k \
            -ar 44100 -ac 2 \
            -avoid_negative_ts make_zero \
            -f hls -hls_time 4 -hls_list_size 6 \
            -hls_flags delete_segments+independent_segments \
            -hls_segment_filename "$LIVE_DIR/stream_%v_%05d.ts" \
            -master_pl_name master.m3u8 \
            -var_stream_map "v:0,a:0,name:1080p v:1,a:1,name:720p v:2,a:2,name:360p" \
            "$LIVE_DIR/stream_%v.m3u8"
    else
        set -- "$@" \
            -map "[v_full]" -map "0:a?" \
            -c:v libx264 -preset ultrafast -tune zerolatency \
            -b:v "$VIDEO_BITRATE" -maxrate "$VIDEO_BITRATE" -bufsize "$BUFSIZE" \
            -g "$GOP" -keyint_min "$GOP" -sc_threshold 0 \
            -threads "$THREADS" \
            -c:a aac -b:a "$AUDIO_BITRATE" -ar 44100 -ac 2 \
            -avoid_negative_ts make_zero \
            -f hls -hls_time 4 -hls_list_size 6 \
            -hls_flags delete_segments+independent_segments \
            -hls_segment_filename "$LIVE_DIR/stream_%05d.ts" \
            "$LIVE_DIR/master.m3u8"
    fi

    ffmpeg "$@" &
    FFMPEG_PID=$!
    printf '%s' "$FFMPEG_PID" > /tmp/ffmpeg.pid
    watchdog "$FFMPEG_PID" &
    WATCHDOG_PID=$!
    wait "$FFMPEG_PID"
    kill "$WATCHDOG_PID" 2>/dev/null
    STATUS=$?
    FFMPEG_PID=""

    log "ffmpeg exited (status $STATUS), restarting in ${RESTART_DELAY}s"
    sleep "$RESTART_DELAY" &
    wait $!
done
