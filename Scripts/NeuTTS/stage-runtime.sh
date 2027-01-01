#!/bin/bash
# Make a private build checkout. Do not patch the source checkout or the model pack.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
source_repo=$(cd "$1" && pwd)
target=$2
pin=dfd1c3c88297c190f69ca6b7f7b3431373a211fa
if [[ -e "$target" || -L "$target" || $(git -C "$source_repo" rev-parse HEAD) != "$pin" ]]; then
    echo "Expected the pinned NeuTTS checkout and a new build directory." >&2
    exit 1
fi
git clone --quiet --no-checkout --no-hardlinks --no-tags -- "$source_repo" "$target"
git -C "$target" checkout --quiet --detach "$pin"
git -C "$target" apply "$here/reference-end.patch"
cp "$here/Bighelp-NeuTTS.txt" "$target/runtime/licenses/"
