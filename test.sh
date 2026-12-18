#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
engine=(WordBoundaries.swift SpeechCue.swift Captions.swift LocalSpeech.swift AudioCard.swift HLS.swift VODResolver.swift Engine.swift)
swiftc "$@" -swift-version 5 "${engine[@]}" ClipSettings.swift AudioPreview.swift ClipPreview.swift hls-tests.swift -o "$work/hls-tests"
for format in mpegts fmp4; do
  mkdir "$work/$format"
  ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=320x240:rate=30 -f lavfi -i sine=frequency=440 \
    -vf "drawbox=y=160:w=iw:h=80:color=black:t=fill" -af "volume=0:enable='lt(t,5.25)'" \
    -t 8 -c:v libx264 -g 60 -sc_threshold 0 -c:a aac -hls_time 2 -hls_segment_type "$format" "$work/$format/media.m3u8"
  "$work/hls-tests" "$work/$format" > "$work/clips"
  { read -r clip; read -r captioned; } < "$work/clips"
  # The bottom center is black except while the selected speech is visible.
  ffmpeg -nostdin -v error -i "$captioned" -vf "select='eq(n,12)+eq(n,40)',crop=iw/2:ih/5:iw/4:ih-oh,signalstats,metadata=print:key=lavfi.signalstats.YMAX:file=-" \
    -an -f null - | awk -F= '/YMAX/ {v[++n]=$2} END {exit !(n==2 && v[1]>120 && v[2]<50)}'
  ffprobe -v error -select_streams a -show_entries stream=codec_name -of csv=p=0 "$clip" | grep -qx aac
  ffprobe -v error -select_streams v -show_entries stream=duration -of csv=p=0 "$clip" | awk '{exit !($1 >= 2.46 && $1 <= 2.54)}'
done
swiftc "$@" -swift-version 5 "${engine[@]}" ProfileStore.swift tests.swift -o "$work/tests"
swiftc "$@" -swift-version 5 "${engine[@]}" ProfileStore.swift profile-tests.swift -o "$work/profile-tests"
"$work/profile-tests"
swiftc "$@" -swift-version 5 "${engine[@]}" ProfileStore.swift EncodeModel.swift queue-tests.swift -o "$work/queue-tests"
"$work/queue-tests"
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=320x240:rate=30 -f lavfi -i sine=frequency=440 -t 8 -c:v libx264 -c:a aac "$work/with audio.mov"
ffmpeg -nostdin -v error -f lavfi -i testsrc=size=321x241:rate=15 -t 1 -c:v ffv1 "$work/silent odd.mkv"
ffmpeg -nostdin -v error -f lavfi -i testsrc2=size=640x720:rate=30 -t 2 -c:v libx264 "$work/portrait.mov"
"$work/tests" "$work/with audio.mov" "$work/silent odd.mkv" "$work/portrait.mov"

swiftc "$@" -swift-version 5 "${engine[@]}" audio-tests.swift -o "$work/audio-tests"
ffmpeg -v error -f lavfi -i sine=duration=3 -c:a flac "$work/track.flac"
ffmpeg -v error -f lavfi -i color=red:s=300x100 -frames:v 1 "$work/banner.png"
ffmpeg -v error -f lavfi -i color=blue:s=100x100 -frames:v 1 "$work/photo.png"
ffmpeg -v error -f lavfi -i sine=duration=0.25 -c:a flac "$work/short.flac"
ffmpeg -v error -f lavfi -i "aevalsrc=0.15*sin(2*PI*440*t)*if(between(t\\,0.64\\,0.98)\\,0.01\\,1):s=16000:d=1.5" "$work/word-edges.wav"
"$work/audio-tests" "$work/track.flac" "$work/banner.png" "$work/photo.png" "$work/exports" "$work/silent odd.mkv" "$work/short.flac" "$work/word-edges.wav" > "$work/paths"
{ read -r banner; read -r plain; read -r cover; read -r captions; read -r separated; read -r together; read -r wrapped; } < "$work/paths"
for file in "$banner" "$plain" "$cover" "$captions"; do
  ffprobe -v error -show_entries stream=codec_name,width,height,pix_fmt -of csv=p=0 "$file" | grep -q 'h264,1280,720,yuv420p'
  ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$file" | grep -qx aac
  ffprobe -v error -show_entries format=duration -of csv=p=0 "$file" | awk '{exit !($1 >= 2.99 && $1 <= 3.2)}'
done
# The banner uses the X profile, the other two keep the Standard profile.
ffprobe -v error -select_streams v:0 -show_entries stream=profile,sample_aspect_ratio,avg_frame_rate -of csv=p=0 "$banner" | grep -qx 'High,1:1,30/1'
ffprobe -v error -select_streams a:0 -show_entries stream=profile,sample_rate,channels -of csv=p=0 "$banner" | grep -qx 'LC,48000,2'
ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of csv=p=0 "$plain" | grep -qx '24/1'
pixel() {
  ffmpeg -v error -ss "$2" -i "$1" -vf "format=rgb24,crop=1:1:$3:$4" -frames:v 1 -f rawvideo - | od -An -tu1
}
# Captions are pixels, not a switchable subtitle stream. The underlying test
# banner is solid red here; look for both the white and waiting gray glyphs.
ffmpeg -v error -ss 0.8 -i "$captions" -vf 'crop=500:60:390:340,format=gray' -frames:v 1 -f rawvideo - |
  od -An -v -tu1 | awk '{for (i=1;i<=NF;i++) {white+=($i>225); gray+=($i>=150 && $i<=185)}} END {exit !(white>40 && gray>150)}'
# Between spoken groups even dim glyphs must have disappeared (red banner only).
ffmpeg -v error -ss 1.85 -i "$captions" -vf 'crop=500:60:390:340,format=gray' -frames:v 1 -f rawvideo - |
  od -An -v -tu1 | awk '{for (i=1;i<=NF;i++) {pixels++; bright+=($i>100)}} END {exit !(pixels==30000 && bright==0)}'
# Short pages leave this inter-word break clear. A three-second page spans it.
for file in "$separated" "$together"; do
  ffmpeg -v error -ss 0.86 -i "$file" -vf 'crop=480:60:400:632,format=gray' -frames:v 1 -f rawvideo - |
    od -An -v -tu1 | awk -v clear="$([ "$file" = "$separated" ] && echo yes || echo no)" \
      '{for(i=1;i<=NF;i++) {n++; bright+=($i>100)}} END {exit !(n==28800 && (clear=="yes" ? bright==0 : bright>100))}'
done
test -z "$(ffprobe -v error -select_streams s -show_entries stream=index -of csv=p=0 "$captions")"
# The 3 s page is a single event. Verify there are rendered glyphs on
# two distinct rows inside the 720p frame, not a cropped single line.
for top in 605 651; do
  ffmpeg -v error -ss 1 -i "$wrapped" -vf "crop=1160:30:60:$top,format=gray" -frames:v 1 -f rawvideo - |
    od -An -v -tu1 | awk '{for(i=1;i<=NF;i++) bright+=($i>100)} END {exit !(bright>150)}'
done
pixel "$banner" 0 60 60 | awk '{exit !($1 > 200 && $3 < 30)}'      # banner
pixel "$banner" 0 152 462 | awk '{exit !($3 > 200 && $1 < 30)}'   # avatar
pixel "$banner" 0 720 636 | awk '{exit !($1 < 100)}'               # unplayed track
pixel "$banner" 2 720 636 | awk '{exit !($1 > 220)}'               # advancing fill
pixel "$plain" 2 720 636 | awk '{exit !($1 < 10 && $2 < 10 && $3 < 10)}'
pixel "$cover" 0 350 360 | awk '{exit !($3 > 200 && $1 < 30)}'
echo "PASS audio card layouts, streams, duration, playback bar, and cleanup"
swiftc "$@" -swift-version 5 "${engine[@]}" AudioPreview.swift preview-tests.swift -o "$work/preview-tests"
"$work/preview-tests" "$work/track.flac"
