#!/bin/zsh
# Copies the app's Documents/captures (and calibration) from the phone into devdata/, over USB or
# Wi-Fi (the phone must be paired with this Mac). Development only.
#
#   tools/pull-bursts.sh            # newest burst
#   tools/pull-bursts.sh all        # every burst not already pulled
#   tools/pull-bursts.sh <UUID>     # one burst
set -euo pipefail
ROOT="${0:A:h:h}"
DEST="$ROOT/devdata"
BUNDLE="com.abhititty.Nova-Bloom"
DEVICE="${NOVA_DEVICE:-$(xcrun devicectl list devices 2>/dev/null | grep iPhone | grep physical | grep -E "available|connected" | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' | head -1)}"
[[ -n "$DEVICE" ]] || { echo "No paired iPhone available"; exit 1; }
mkdir -p "$DEST/captures" "$DEST/calibration"

copy() {  # copy <path in container> <local path>
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$1" --destination "$2" >/dev/null 2>&1
}
list_bursts() {  # "<UUID> <date> <time>" per burst directory, oldest first
  xcrun devicectl device info files --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --subdirectory Documents/captures 2>/dev/null |
    grep -E '^[0-9A-F-]{36} +.*Directory' | awk '{print $1, $(NF-1), $NF}' | sort -k2,3
}

copy Documents/calibration/noise.json "$DEST/calibration/noise.json" || true

case "${1:-latest}" in
  latest) ids=("$(list_bursts | tail -1 | cut -d' ' -f1)") ;;
  all)    ids=("${(@f)$(list_bursts | cut -d' ' -f1)}") ;;
  *)      ids=("$1") ;;
esac

for id in "${ids[@]}"; do
  [[ -n "$id" ]] || continue
  if [[ "${1:-latest}" == all && -f "$DEST/captures/$id/manifest.json" ]]; then continue; fi
  echo "pulling $id"
  copy "Documents/captures/$id" "$DEST/captures/$id"
done
echo "done: $DEST/captures"
