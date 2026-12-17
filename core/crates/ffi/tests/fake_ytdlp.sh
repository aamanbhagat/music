#!/bin/sh
dest=""; url=""; mode="download"
while [ $# -gt 0 ]; do
  case "$1" in
    --version) echo "2099.01.01"; exit 0 ;;
    --paths) dest="$2"; shift ;;
    --flat-playlist) mode="playlist" ;;
    --skip-download) mode="thumbnail" ;;
    --) url="$2"; shift ;;
  esac
  shift
done
id="${url##*=}"
if [ "$mode" = "playlist" ]; then
  printf '{"id":"%s","title":"Evening Set","entries":[{"id":"aaaaaaaaaaa","title":"One"},{"id":"bbbbbbbbbbb","title":"Two"},{"id":"ccccccccccc","title":"Three"}]}\n' "$id"
  exit 0
fi
if [ "$id" = "zzzzzzzzzzz" ]; then
  echo "ERROR: [youtube] zzzzzzzzzzz: Video unavailable" >&2; exit 1
fi
# The start of a JPEG file, standing in for the video's picture.
printf '\377\330\377\340JFIF-%s' "$id" > "$dest/$id.jpg"
if [ "$mode" = "thumbnail" ]; then exit 0; fi
echo "CADENCE_PROGRESS 500 2000 NA"
echo "CADENCE_PROGRESS 2000 2000 NA"
printf 'audio-%s' "$id" > "$dest/$id.m4a"
printf '{"id":"%s","title":"The Lanterns - Song %s (Official Video)","channel":"LanternsVEVO","duration":180,"acodec":"mp4a.40.2","abr":128,"asr":44100}' "$id" "$id" > "$dest/$id.info.json"
echo "CADENCE_FILE $dest/$id.m4a"
