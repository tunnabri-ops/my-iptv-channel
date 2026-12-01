# my-iptv-channel

my-iptv-channel is a small Docker setup that turns a list of video sources into a personal 24/7 TV channel. `start.sh` loops the sources in `playlist.txt` through FFmpeg, overlays a logo and a scrolling welcome banner, and outputs a live HLS stream served by Nginx on port 8080 (see the `Dockerfile`, based on Alpine with FFmpeg and Nginx). The current `playlist.txt` contains a single source stream.
