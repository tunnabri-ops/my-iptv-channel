FROM alpine:3.23

LABEL org.opencontainers.image.title="my-iptv-channel" \
      org.opencontainers.image.description="Turn a list of video sources into a personal 24/7 TV channel (HLS)"

# FFmpeg does the streaming, Nginx serves it, DejaVu + Noto Bengali
# render the news banner text.
RUN apk add --no-cache \
        ffmpeg \
        nginx \
        font-dejavu \
        font-noto-bengali \
        fontconfig \
        freetype \
        wget \
        curl \
        python3 \
        py3-pip \
        ca-certificates \
        tzdata

# The Pillow wheel bundles libraqm for Bengali text shaping; Alpine's
# py3-pillow package is built without it.
RUN pip install --no-cache-dir --break-system-packages pillow

WORKDIR /app

COPY start.sh playlist.txt logo.png clock-logo.png clock-font.ttf headline-font.ttf make_ticker.py ticker-strip.png ./
RUN chmod +x /app/start.sh && mkdir -p /app/live

ENV TZ=Asia/Dhaka \
    PORT=8080 \
    WIDTH=1920 \
    HEIGHT=1080 \
    FPS=30 \
    VIDEO_BITRATE=2500k \
    AUDIO_BITRATE=128k \
    BUFSIZE=5000k \
    THREADS=2

EXPOSE 8080

# Healthy only when Nginx answers AND a stream playlist actually exists.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD wget -q -O /dev/null "http://127.0.0.1:${PORT}/health" && test -s /app/live/master.m3u8

CMD ["/app/start.sh"]
