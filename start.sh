#!/bin/sh
# my-iptv-channel: play the sources in playlist.txt one after another
# as one 24/7 HLS channel.
#
# Each source is encoded by its own FFmpeg run. When a source finishes
# (or fails), it is removed from the rotation and the next source
# plays; after the last one the rotation starts again. A schedule
# anchor (SCHEDULE_EPOCH) decides which source should be on air at any
# wall-clock time, so if the encoder or the whole container restarts,
# playback resumes at the scheduled source and offset instead of going
# back to the first source. Nginx serves the result at
# /live/master.m3u8.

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
# Start streaming from this source number in playlist.txt (1 = first).
SOURCE_START=${SOURCE_START:-20}
# Schedule anchor: the Unix time at which the first source in the
# rotation starts. The programme position is derived from the wall
# clock, so a restart resumes where the schedule says instead of
# replaying the first source. The default is 2026-12-24 11:45
# Asia/Dhaka. Changing this shifts the whole programme.
SCHEDULE_EPOCH=${SCHEDULE_EPOCH:-1798091100}
# Longest a source with unknown duration (e.g. a live stream) may hold
# the channel before the next source takes over, in seconds.
SOURCE_MAX_DURATION=${SOURCE_MAX_DURATION:-3600}
# Kill and skip a source when no new HLS segment has been produced
# for this many seconds.
STALL_TIMEOUT=${STALL_TIMEOUT:-45}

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
            # The flag tells the playback loop to resume the same
            # source at the current offset instead of skipping it.
            if [ -s /tmp/ffmpeg.pid ]; then
                : > /tmp/headline-changed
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

# --- source list and schedule -------------------------------------------------
# Sources play one after another, each in its own FFmpeg run. Before a
# rotation starts, every source is probed and only the ones that answer
# are kept, so a dead link is skipped and the next link plays instead of
# the channel getting stuck on it. The probe also records each source's
# duration, which the schedule below uses.
SOURCE_LIST=/tmp/sources.tsv
build_source_list() {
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
            continue
        fi
        printf '%s' "$src" > "$probe_dir/$total.src"
        (
            probe_out=$(ffprobe -v error -rw_timeout 8000000 \
                -show_entries stream=codec_type \
                -show_entries format=duration \
                -of csv=p=0 "$src" 2>/dev/null)
            if printf '%s\n' "$probe_out" | grep -qx video; then
                dur=$(printf '%s\n' "$probe_out" |
                    grep -E '^[0-9]+(\.[0-9]+)?$' | head -n 1)
                dur=${dur%%.*}
                [ -n "$dur" ] || dur=0
                if printf '%s\n' "$probe_out" | grep -qx audio; then
                    aud=1
                else
                    aud=0
                fi
                printf '%s %s' "$dur" "$aud" > "$probe_dir/$total.ok"
            fi
        ) &
        running=$((running + 1))
        if [ "$running" -ge 20 ]; then
            wait
            running=0
        fi
    done < "$PLAYLIST"
    wait

    : > "$SOURCE_LIST.tmp"
    alive=0
    n=$SOURCE_START
    while [ "$n" -le "$total" ]; do
        if [ -e "$probe_dir/$n.ok" ]; then
            read -r dur aud < "$probe_dir/$n.ok"
            printf '%s\t%s\t%s\t%s\n' "$n" "$dur" "$aud" \
                "$(cat "$probe_dir/$n.src")" >> "$SOURCE_LIST.tmp"
            alive=$((alive + 1))
        elif [ -e "$probe_dir/$n.src" ]; then
            log "source $n not responding, skipping"
        fi
        n=$((n + 1))
    done
    if [ "$alive" -gt 0 ]; then
        mv "$SOURCE_LIST.tmp" "$SOURCE_LIST"
        log "sources ready: $alive of $total"
    else
        # Nothing answered; try the full list anyway and retry later.
        : > "$SOURCE_LIST.tmp"
        n=$SOURCE_START
        while [ "$n" -le "$total" ]; do
            if [ -e "$probe_dir/$n.src" ]; then
                printf '%s\t0\t0\t%s\n' "$n" \
                    "$(cat "$probe_dir/$n.src")" >> "$SOURCE_LIST.tmp"
            fi
            n=$((n + 1))
        done
        mv "$SOURCE_LIST.tmp" "$SOURCE_LIST"
        log "no source answered the check, trying the full list"
    fi
    rm -rf "$probe_dir"
}

count_sources() {
    wc -l < "$SOURCE_LIST" | tr -d ' '
}

# Which source should be on air now, and at what offset? The rotation
# is a fixed timeline anchored at SCHEDULE_EPOCH, so after any restart
# playback resumes at the scheduled place instead of the first source.
# Prints "<rotation index> <offset seconds>".
schedule_position() {
    python3 - "$SOURCE_LIST" "$SCHEDULE_EPOCH" "$SOURCE_MAX_DURATION" <<'PY'
import sys, time

path, epoch, max_duration = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
durations = []
try:
    with open(path) as handle:
        for line in handle:
            fields = line.rstrip("\n").split("\t")
            if len(fields) >= 2:
                duration = int(fields[1])
                durations.append(duration if duration > 0 else max_duration)
except OSError:
    pass
if not durations:
    print("1 0")
    raise SystemExit
now = int(time.time())
if now <= epoch:
    print("1 0")
    raise SystemExit
position = (now - epoch) % sum(durations)
for index, duration in enumerate(durations, start=1):
    if position < duration:
        print(index, position)
        break
    position -= duration
PY
}

# If a source dies mid-play and segments stop, kill the encoder; the
# playback loop then removes that source and moves to the next one.
watchdog() {
    last_segment=$(date +%s)
    while kill -0 "$1" 2>/dev/null; do
        sleep 5
        newest=$(ls -t "$LIVE_DIR"/stream_*.ts 2>/dev/null | head -n 1)
        if [ -n "$newest" ]; then
            mtime=$(stat -c %Y "$newest" 2>/dev/null || echo 0)
            if [ "$mtime" -gt "$last_segment" ]; then
                last_segment=$mtime
            fi
        fi
        if [ $(( $(date +%s) - last_segment )) -gt "$STALL_TIMEOUT" ]; then
            log "no new segment for ${STALL_TIMEOUT}s, skipping the stuck source"
            kill "$1" 2>/dev/null
            return
        fi
    done
}

# Build the overlay filter graph. Input 0 is the source; CLOCK_IDX and
# NEXT_IDX (the next free input number) are set by the caller, and
# TICKER_IDX is set here when the ticker strip is used.
build_filter() {
    # Keep the source aspect ratio: scale to fit, then pad to the frame.
    FILTER="[0:v]scale=$WIDTH:$HEIGHT:force_original_aspect_ratio=decrease,pad=$WIDTH:$HEIGHT:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=$FPS[base]"
    CURRENT=base
    if [ -n "$CLOCK_IDX" ]; then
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
        TICKER_IDX=$NEXT_IDX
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
}

# --- playback -----------------------------------------------------------------
# Start with a clean playlist so players never see segments from a
# previous container run. Between sources the playlist is appended to,
# so segment numbering and the media sequence keep advancing and
# players ride through the transition.
rm -f "$LIVE_DIR/master.m3u8" "$LIVE_DIR/stream.m3u8" \
    "$LIVE_DIR"/stream_*.m3u8 "$LIVE_DIR"/stream_*.ts /tmp/headline-changed
resolve_logo
build_source_list
SOURCE_COUNT=$(count_sources)
set -- $(schedule_position)
INDEX=$1
OFFSET=$2
log "programme position: rotation entry $INDEX at ${OFFSET}s"
QUICK_FAILURES=0

while true; do
    if [ "$SOURCE_COUNT" -eq 0 ] || [ "$INDEX" -gt "$SOURCE_COUNT" ]; then
        log "rotation complete, checking sources again"
        build_source_list
        SOURCE_COUNT=$(count_sources)
        INDEX=1
        OFFSET=0
        if [ "$SOURCE_COUNT" -eq 0 ]; then
            sleep 30
            continue
        fi
    fi

    line=$(sed -n "${INDEX}p" "$SOURCE_LIST")
    SRC_NUM=$(printf '%s' "$line" | cut -f1)
    DURATION=$(printf '%s' "$line" | cut -f2)
    HAS_AUDIO=$(printf '%s' "$line" | cut -f3)
    SRC=$(printf '%s' "$line" | cut -f4-)
    if [ "$DURATION" -gt 0 ]; then
        REMAINING=$((DURATION - OFFSET))
    else
        REMAINING=$SOURCE_MAX_DURATION
    fi
    if [ "$REMAINING" -lt 5 ]; then
        log "source $SRC_NUM already finished, removing it from the rotation"
        INDEX=$((INDEX + 1))
        OFFSET=0
        continue
    fi

    # Input layout: 0 = source, then silent audio if the source has
    # none, then the time logo, then the ticker strip.
    NEXT_IDX=1
    SILENT_IDX=""
    AUDIO_MAP="0:a"
    if [ "$HAS_AUDIO" != "1" ]; then
        SILENT_IDX=$NEXT_IDX
        NEXT_IDX=$((NEXT_IDX + 1))
        AUDIO_MAP="$SILENT_IDX:a"
    fi
    CLOCK_IDX=""
    if [ "$SHOW_CLOCK" = "1" ] && [ -n "$CLOCK_LOGO_FILE" ] &&
       [ -n "$CLOCK_FONT" ]; then
        CLOCK_IDX=$NEXT_IDX
        NEXT_IDX=$((NEXT_IDX + 1))
    fi
    build_filter

    log "playing source $SRC_NUM from ${OFFSET}s (${REMAINING}s left)"
    set -- -nostdin -hide_banner -loglevel info \
        -re -rw_timeout 15000000
    case "$SRC" in
        http://*|https://*)
            set -- "$@" -reconnect 1 -reconnect_streamed 1 \
                -reconnect_delay_max 5
            ;;
    esac
    set -- "$@" -ss "$OFFSET" -i "$SRC"
    if [ -n "$SILENT_IDX" ]; then
        set -- "$@" -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100
    fi
    if [ -n "$CLOCK_IDX" ]; then
        set -- "$@" -loop 1 -framerate 1 -i "$CLOCK_LOGO_FILE"
    fi
    if [ -n "$TICKER_IDX" ]; then
        set -- "$@" -loop 1 -framerate 1 -i /tmp/ticker-strip.png
    fi
    # The time cap stops a source with wrong duration metadata (or a
    # live stream) from holding the channel past its turn.
    set -- "$@" -filter_complex "$FILTER" -t $((REMAINING + 10))
    if [ "$ABR" = "1" ]; then
        # One encode per rendition, keyframes aligned across all of them so
        # players can switch resolution cleanly at segment boundaries.
        # Viewers join at the live edge - the playlist only holds the last
        # few segments, never the start of the programme.
        set -- "$@" \
            -map "[v0]" -map "$AUDIO_MAP" -map "[v1]" -map "$AUDIO_MAP" \
            -map "[v2]" -map "$AUDIO_MAP" \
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
            -hls_flags delete_segments+independent_segments+append_list+omit_endlist \
            -hls_segment_filename "$LIVE_DIR/stream_%v_%05d.ts" \
            -master_pl_name master.m3u8 \
            -var_stream_map "v:0,a:0,name:1080p v:1,a:1,name:720p v:2,a:2,name:360p" \
            "$LIVE_DIR/stream_%v.m3u8"
    else
        set -- "$@" \
            -map "[v_full]" -map "$AUDIO_MAP" \
            -c:v libx264 -preset ultrafast -tune zerolatency \
            -b:v "$VIDEO_BITRATE" -maxrate "$VIDEO_BITRATE" -bufsize "$BUFSIZE" \
            -g "$GOP" -keyint_min "$GOP" -sc_threshold 0 \
            -threads "$THREADS" \
            -c:a aac -b:a "$AUDIO_BITRATE" -ar 44100 -ac 2 \
            -avoid_negative_ts make_zero \
            -f hls -hls_time 4 -hls_list_size 6 \
            -hls_flags delete_segments+independent_segments+append_list+omit_endlist \
            -hls_segment_filename "$LIVE_DIR/stream_%05d.ts" \
            "$LIVE_DIR/master.m3u8"
    fi

    STARTED=$(date +%s)
    ffmpeg "$@" &
    FFMPEG_PID=$!
    printf '%s' "$FFMPEG_PID" > /tmp/ffmpeg.pid
    watchdog "$FFMPEG_PID" &
    WATCHDOG_PID=$!
    wait "$FFMPEG_PID"
    STATUS=$?
    kill "$WATCHDOG_PID" 2>/dev/null
    ELAPSED=$(( $(date +%s) - STARTED ))
    FFMPEG_PID=""
    find "$LIVE_DIR" -name 'stream_*.ts' -mmin +2 -delete 2>/dev/null

    if [ -e /tmp/headline-changed ]; then
        rm -f /tmp/headline-changed
        OFFSET=$((OFFSET + ELAPSED))
        log "headline updated, resuming source $SRC_NUM at ${OFFSET}s"
        continue
    fi

    # Finished or failed, this source leaves the rotation and the
    # next one plays. It returns when the rotation comes around again.
    if [ "$ELAPSED" -ge $((REMAINING - 20)) ]; then
        log "source $SRC_NUM finished, removing it from the rotation"
        QUICK_FAILURES=0
    else
        log "source $SRC_NUM stopped after ${ELAPSED}s (status $STATUS), removing it from the rotation"
        if [ "$ELAPSED" -lt 10 ]; then
            QUICK_FAILURES=$((QUICK_FAILURES + 1))
        else
            QUICK_FAILURES=0
        fi
    fi
    INDEX=$((INDEX + 1))
    OFFSET=0

    if [ "$QUICK_FAILURES" -ge 5 ]; then
        log "several sources failed in a row, waiting and re-checking"
        sleep "$RESTART_DELAY"
        sleep 30
        build_source_list
        SOURCE_COUNT=$(count_sources)
        set -- $(schedule_position)
        INDEX=$1
        OFFSET=$2
        QUICK_FAILURES=0
    fi
    sleep 1
done
