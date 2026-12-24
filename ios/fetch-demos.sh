#!/bin/bash
# Puts the demo songs (pre-split) in ios/Demos. They are not in git. They come from the "demos-v1" release, a draft
# that only the repository's owner and these workflows can open, in parts because the uploads are limited to 10 MB.
# The draft is deleted between releases. Without it a test build goes ahead with no demo songs, but
#   fetch-demos.sh required
# fails instead: an App Store build without them would leave testers with demo songs that have no audio.
set -euo pipefail
cd "$(dirname "$0")"
SHA=c6e25c5ebb5ac686df322fd8d9b11a00c8a0d5317d587f1815ce8259c699321e
rm -rf demo-parts Demos
got=""
for try in 1 2 3; do
  if gh release download demos-v1 --repo "$GITHUB_REPOSITORY" --pattern 'demos.zip.*' --dir demo-parts --clobber; then got=1; break; fi
  sleep 10
done
if [ -z "$got" ]; then
  if [ "${1:-}" = required ]; then echo "::error::The demo songs (draft release demos-v1) are missing. Upload them again first."; exit 1; fi
  echo "::warning::No demo songs (draft release demos-v1), so this build has none."
  mkdir Demos   # the project lists this folder, so the build stops if it is not there
  exit 0
fi
cat demo-parts/demos.zip.* > demos.zip
echo "$SHA  demos.zip" | shasum -a 256 -c -
unzip -q -o demos.zip -d Demos
rm -rf demo-parts demos.zip
ls -la Demos
