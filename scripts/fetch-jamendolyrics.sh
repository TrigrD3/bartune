#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "usage: $0 <dir> [English|German|Spanish|French ...]" >&2
    exit 2
fi
DIR="$1"
shift
REVISION="de188c963fd4539bc769b3feb83582e5a9595e36"
BASE="https://huggingface.co/datasets/jamendolyrics/jamendolyrics/resolve/$REVISION"

mkdir -p "$DIR"/{lines,words,wav,mp3}
curl -sfL "$BASE/JamendoLyrics.csv" -o "$DIR/JamendoLyrics.csv"

STEMS=$(python3 -I - "$DIR/JamendoLyrics.csv" "$@" <<'EOF'
import csv, sys
codes = {"English": "en", "German": "de", "Spanish": "es", "French": "fr"}
languages = set(sys.argv[2:])
for row in csv.DictReader(open(sys.argv[1], encoding="utf-8")):
    if not languages or row["Language"] in languages:
        print(row["Filepath"].removesuffix(".mp3"), codes[row["Language"]])
EOF
)

count=0
while read -r stem code; do
    [[ -z "$stem" ]] && continue
    count=$((count + 1))
    encoded=$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$stem")
    if [[ -f "$DIR/wav/$stem.wav" ]]; then
        echo "[$count] $stem (already fetched)"
        continue
    fi
    echo "[$count] $stem"
    curl -sfL "$BASE/annotations/lines/$encoded.csv" -o "$DIR/lines/$stem.csv"
    curl -sfL "$BASE/annotations/words/$encoded.csv" -o "$DIR/words/$stem.csv"
    curl -sfL "$BASE/subsets/$code/mp3/$encoded.mp3" -o "$DIR/mp3/$stem.mp3"
    afconvert -f WAVE -d LEF32@16000 -c 2 "$DIR/mp3/$stem.mp3" "$DIR/wav/$stem.wav"
    rm "$DIR/mp3/$stem.mp3"
done <<< "$STEMS"
echo "Fetched $count songs into $DIR"
