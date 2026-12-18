#!/bin/sh
# Generate disposable fixtures outside the repository. No camera files are read.
set -eu
dir=$(mktemp -d "${TMPDIR:-/tmp}/travel-0b.XXXXXX")
cd "$dir"
ffmpeg -loglevel error -f lavfi -i testsrc2=size=320x180:rate=30:duration=2 \
  -f lavfi -i sine=frequency=440:duration=2 -c:v libx264 -c:a aac -ac 2 -ar 48000 \
  -metadata com.apple.quicktime.location.ISO6709=+25.1234+121.5678/ \
  -metadata com.apple.quicktime.creationdate=2020-01-01T10:00:00+0800 -movflags use_metadata_tags base.mp4
ffmpeg -loglevel error -i base.mp4 -c:v copy -c:a pcm_s24le pcm.mov
ffmpeg -loglevel error -i base.mp4 -an -vf "select='not(eq(mod(n,5),2))'" -fps_mode vfr -c:v libx264 vfr.mp4
ffmpeg -loglevel error -i base.mp4 -an \
  -vf 'format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc' \
  -c:v libx265 -x265-params log-level=error:colorprim=9:transfer=18:colormatrix=9 -tag:v hvc1 hlg.mp4
ffmpeg -loglevel error -display_rotation 90 -i base.mp4 -map 0:v -c copy rotated.mov
mkdir pairs
for name in DJI_a.MP4 DJI_a.LRF VID_a.mp4 LRV_a.lrv; do cp base.mp4 "pairs/$name"; done
head -c 20 base.mp4 > pairs/broken.mov
ffprobe -v error -show_entries stream=color_primaries,color_transfer,color_space,pix_fmt hlg.mp4
printf '%s\n' "$dir"
