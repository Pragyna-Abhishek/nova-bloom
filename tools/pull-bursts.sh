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
LIST_ATTEMPTS=4      # devicectl listings sometimes come back incomplete; retry and take the union
LIST_PAUSE=2         # seconds between listing attempts
COPY_ATTEMPTS=2      # a burst copy is retried once if its frames do not match the manifest
DEVICE="${NOVA_DEVICE:-$(xcrun devicectl list devices 2>/dev/null | grep iPhone | grep physical | grep -E "available|connected" | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' | head -1)}"
[[ -n "$DEVICE" ]] || { echo "No paired iPhone available"; exit 1; }
mkdir -p "$DEST/captures" "$DEST/calibration"

copy() {  # copy <path in container> <local path>
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$1" --destination "$2" >/dev/null 2>&1
}
list_bursts() {  # "<UUID> <date> <time>" per burst directory, one listing attempt
  xcrun devicectl device info files --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --subdirectory Documents/captures 2>/dev/null |
    grep -E '^[0-9A-F-]{36} +.*Directory' | awk '{print $1, $(NF-1), $NF}' || true
}
list_bursts_union() {  # union of several listing attempts, one line per UUID, oldest first
  local tmp i best=0 n union
  tmp="$(mktemp)"
  for (( i = 1; i <= LIST_ATTEMPTS; i++ )); do
    list_bursts > "$tmp.$i" || true
    n=$(awk 'NF' "$tmp.$i" | wc -l | tr -d ' ')
    (( n > best )) && best=$n
    cat "$tmp.$i" >> "$tmp"
    rm -f "$tmp.$i"
    (( i < LIST_ATTEMPTS )) && sleep "$LIST_PAUSE"
  done
  awk 'NF && !seen[$1]++' "$tmp" | sort -k2,3 > "$tmp.union"
  union=$(wc -l < "$tmp.union" | tr -d ' ')
  if (( union > best )); then
    echo "note: listing was incomplete on some attempts (largest single listing $best, union $union)" >&2
  fi
  cat "$tmp.union"
  rm -f "$tmp" "$tmp.union"
}
burst_status() {  # burst_status <local dir>: prints "<frames on disk> of <manifest frames>"; 0 only if complete
  local dir="$1" expected=""
  [[ -f "$dir/manifest.json" ]] || { echo "no manifest.json"; return 1; }
  expected="$(/usr/bin/plutil -extract frames raw -o - "$dir/manifest.json" 2>/dev/null || true)"
  # A frame is complete with its raw plane: .cfa (old layout) or .dng + .lsb (current layout). A burst whose
  # raw frames were deleted on the phone after processing (raw_removed.json) counts the sidecars instead.
  local n=0 j b removed=0
  [[ -f "$dir/raw_removed.json" ]] && removed=1
  for j in "$dir"/frame_*.json(N); do
    b="${j%.json}"
    if (( removed )) || [[ -f "$b.cfa" || ( -f "$b.lsb" && -f "$b.dng" ) ]]; then n=$(( n + 1 )); fi
  done
  echo "$n of ${expected:-?} frames$( (( removed )) && echo ' (raw frames deleted on device)')"
  [[ "$expected" == <-> ]] && (( n == expected ))
}
pull_burst() {  # pull_burst <UUID>: copy, verify against the manifest, retry once if incomplete
  local id="$1" dir="$DEST/captures/$1" stage="$DEST/captures/$1.partial" attempt why=""
  for (( attempt = 1; attempt <= COPY_ATTEMPTS; attempt++ )); do
    if (( attempt > 1 )); then echo "  $id incomplete ($why), retrying"; fi
    rm -rf "$stage"
    copy "Documents/captures/$id" "$stage" || true
    if why="$(burst_status "$stage")"; then
      rm -rf "$dir"; mv "$stage" "$dir"   # only replace the local copy once the new one is complete
      return 0
    fi
  done
  rm -rf "$stage"
  echo "warning: $id still incomplete after $COPY_ATTEMPTS attempts: $why (local copy left unchanged)" >&2
}

copy Documents/calibration/noise.json "$DEST/calibration/noise.json" || true

case "${1:-latest}" in
  latest) ids=("$(list_bursts_union | tail -1 | cut -d' ' -f1)") ;;
  all)    ids=("${(@f)$(list_bursts_union | cut -d' ' -f1)}") ;;
  *)      ids=("$1") ;;
esac

for id in "${ids[@]}"; do
  [[ -n "$id" ]] || continue
  if [[ "${1:-latest}" == all ]] && burst_status "$DEST/captures/$id" >/dev/null 2>&1; then continue; fi
  echo "pulling $id"
  pull_burst "$id"
done
echo "done: $DEST/captures"
