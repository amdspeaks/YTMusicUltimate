#!/usr/bin/env bash
set -euo pipefail
make clean all DEBUG=0 FINALPACKAGE=1 LIVECONTAINER=1
lib=.theos/obj/YTMusicUltimate.dylib
file "$lib" | grep -i arm64
mkdir YTMUltimate
cp "$lib" YTMUltimate/
cp -R "layout/Library/Application Support/YTMusicUltimate.bundle" YTMUltimate/
python3 tests/check_livecontainer.py YTMUltimate
zip -qr YTMUltimate.zip YTMUltimate
