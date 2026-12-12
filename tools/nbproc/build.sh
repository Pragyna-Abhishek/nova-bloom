#!/bin/zsh
# Builds tools/nbproc/.build/nbproc and nova.metallib from the app's processing sources.
set -euo pipefail
ROOT="${0:A:h:h:h}"
APP="$ROOT/Nova Bloom"
BP="$APP/BurstProcessing"
OUT="$ROOT/tools/nbproc/.build"
mkdir -p "$OUT"

sources=(
  "${NBPROC_MAIN:-$ROOT/tools/nbproc/main.swift}" "$ROOT/tools/nbproc/Shims.swift"
  "$APP/CaptureDiagnostics.swift" "$APP/CaptureReadiness.swift" "$APP/NoiseCalibration.swift" "$APP"/NightExposurePlanner.swift(N)
  "$BP"/*.swift(N) "$BP"/Alignment/*.swift(N) "$BP"/Metal/*.swift(N) "$BP"/Render/*.swift(N) "$BP"/Denoiser/*.swift(N) "$BP"/DNG/*.swift(N) "$BP"/Dev/*.swift(N)
)
# App-only files (Core Data, SwiftUI, legacy Core Image finishing).
exclude=(BurstProcessor.swift BurstProcessor+Bayer.swift BurstProcessingController.swift
         ProcessingSettingsView.swift RawFinishingPipeline.swift)
filtered=()
for f in "${sources[@]}"; do
  (( ${exclude[(Ie)${f:t}]} )) || filtered+=("$f")
done

# NBPROC_MAIN / NBPROC_NAME build another tool from the same sources (tools/denoiser/build_eval.sh).
NAME="${NBPROC_NAME:-nbproc}"
rm -f "$OUT/$NAME"  # a failed compile must not leave a stale binary behind
xcrun -sdk macosx swiftc -O -module-name "$NAME" -target arm64-apple-macos15.0 \
  "${filtered[@]}" -o "$OUT/$NAME" 2>&1 | grep -v "^warning\|: warning:" || true
[[ -x "$OUT/$NAME" ]] || { echo "swiftc failed"; exit 1; }

metals=("$BP"/Metal/*.metal(N) "$BP"/Render/*.metal(N) "$BP"/Denoiser/*.metal(N) "$BP"/Dev/*.metal(N))
airs=()
for m in "${metals[@]}"; do
  xcrun -sdk macosx metal -c "$m" -o "$OUT/${m:t:r}.air"
  airs+=("$OUT/${m:t:r}.air")
done
xcrun -sdk macosx metallib "${airs[@]}" -o "$OUT/nova.metallib"
echo "built $OUT/$NAME and $OUT/nova.metallib"
