#!/bin/sh
# A bright disc moves 16 pixels per sample above a dark subtitle area.
set -eu
out=$1
if [ "$1" = --metal ]; then
    [ "$(uname -s)" = Darwin ] || { echo "Metal requires macOS" >&2; exit 1; }
    mkdir -p .blood
    out=.blood/sea.mp4
fi
ffmpeg -nostdin -loglevel error -y -f lavfi -i 'color=c=0x152B43:size=320x180:rate=10' \
    -vf "geq=lum='if(lte((X-96-16*N)^2+(Y-69)^2,529),220,if(lt(Y,106),70+Y,40))':cb='if(lte((2*X-96-16*N)^2+(2*Y-69)^2,529),98,if(lt(Y,53),132,148))':cr='if(lte((2*X-96-16*N)^2+(2*Y-69)^2,529),143,if(lt(Y,53),146,112))'" \
    -frames:v 9 -pix_fmt yuv420p -c:v libx264 -profile:v baseline -crf 12 \
    -color_range tv -colorspace smpte170m -movflags +faststart "$out"

if [ "$1" = --metal ]; then
    ffmpeg -nostdin -loglevel error -y -i "$out" -pix_fmt bgra -f rawvideo .blood/sea.bgra
    VEHICOULE_VIDEO=1 blood run --dev
fi
