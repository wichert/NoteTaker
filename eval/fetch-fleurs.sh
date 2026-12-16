#!/bin/sh
# Downloads a FLEURS test set into eval/data/fleurs-<language>:
#   eval/fetch-fleurs.sh          Dutch (nl_nl, 364 utterances, ~360 MB) → eval/data/fleurs-nl
#   eval/fetch-fleurs.sh en_us    English (en_us; the number of utterances and the size are
#                                 noted in eval/README.md once it has been run) → eval/data/fleurs-en
# Source: https://huggingface.co/datasets/google/fleurs (CC-BY-4.0).
set -eu
LANG_CODE=${1:-nl_nl}
DEST="$(cd "$(dirname "$0")" && pwd)/data/fleurs-${LANG_CODE%%_*}"
BASE="https://huggingface.co/datasets/google/fleurs/resolve/main/data/$LANG_CODE"
mkdir -p "$DEST"
curl -fL -o "$DEST/test.tsv" "$BASE/test.tsv"
curl -fL -o "$DEST/test.tar.gz" "$BASE/audio/test.tar.gz"
tar -xzf "$DEST/test.tar.gz" -C "$DEST"
echo "FLEURS $LANG_CODE test set in $DEST: $(wc -l < "$DEST/test.tsv" | tr -d ' ') utterances"
