#!/bin/sh
# Downloads the Dutch FLEURS test set (364 utterances, ~360 MB) into eval/data/fleurs-nl.
# Source: https://huggingface.co/datasets/google/fleurs (CC-BY-4.0).
set -eu
DEST="$(cd "$(dirname "$0")" && pwd)/data/fleurs-nl"
BASE="https://huggingface.co/datasets/google/fleurs/resolve/main/data/nl_nl"
mkdir -p "$DEST"
curl -fL -o "$DEST/test.tsv" "$BASE/test.tsv"
curl -fL -o "$DEST/test.tar.gz" "$BASE/audio/test.tar.gz"
tar -xzf "$DEST/test.tar.gz" -C "$DEST"
echo "FLEURS nl test set in $DEST"
