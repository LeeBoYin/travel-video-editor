#!/bin/sh
# Legal-range neutral ramps. Each x is one code, with a white plateau at the end.
set -eu
dir=$(mktemp -d "${TMPDIR:-/tmp}/travel-0c.XXXXXX")
cd "$dir"
for range in tv pc; do
  node -e '
    const b = Buffer.alloc(256*128*1.5,128)
    for(let i=0;i<256*128;i++) b[i]=process.argv[1]==="tv"?Math.min(235,16+i%256):i%256
    process.stdout.write(b)
  ' "$range" | ffmpeg -v error -f rawvideo -video_size 256x128 -pixel_format yuv420p -color_range "$range" -colorspace bt709 -color_trc bt709 -color_primaries bt709 -i - \
    -frames:v 1 -c:v libx265 -x265-params lossless=1:log-level=error:colorprim=1:transfer=1:colormatrix=1 -tag:v hvc1 -color_range "$range" -colorspace bt709 \
    -color_primaries bt709 -color_trc bt709 "709-$range.mp4"
done
ffmpeg -v error -f lavfi -i "nullsrc=s=1024x128,format=yuv420p10le,geq=lum='min(940,X+64)':cb=512:cr=512" \
  -frames:v 1 -c:v libx265 -x265-params lossless=1:log-level=error:colorprim=9:transfer=18:colormatrix=9 \
  -tag:v hvc1 -color_range tv -colorspace bt2020nc -color_trc arib-std-b67 -color_primaries bt2020 hlg.mp4
ffmpeg -v error -f lavfi -i "nullsrc=s=1024x128,format=yuv420p10le,geq=lum='min(940,X+64)':cb=512:cr=512" \
  -frames:v 1 -c:v libx265 -x265-params lossless=1:log-level=error:colorprim=1:transfer=1:colormatrix=1 \
  -tag:v hvc1 -color_range tv -colorspace bt709 -color_trc bt709 -color_primaries bt709 sdr10.mp4
printf '%s\n' "$dir"
