#!/bin/bash
# Downloads every pinned stack source and checks it against the SHA-256 in
# stack/versions.env. Prints each digest, so it also shows what to pin after a
# version bump. Runs on macOS and Linux.
#   scripts/verify-stack-sources.sh            check all sources
#   scripts/verify-stack-sources.sh php icu    check only these
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../stack/versions.env
source "$ROOT/stack/versions.env"
# shellcheck source=../stack/sources.sh
source "$ROOT/stack/sources.sh"

CACHE="${CAMP_CACHE_DIR:-$ROOT/build/cache}"
mkdir -p "$CACHE"
ids=("$@")
[[ ${#ids[@]} -gt 0 ]] || ids=("${CAMP_SOURCE_IDS[@]}")

failed=0
for id in "${ids[@]}"; do
  camp_source "$id"
  cached="$CACHE/$SOURCE_FILE"
  if [[ ! -f "$cached" ]]; then
    curl -fsSL --retry 5 --retry-delay 2 -o "$cached.partial" "$SOURCE_URL"
    mv "$cached.partial" "$cached"
  fi
  printf '%s  %s\n' "$(camp_sha256 "$cached")" "$SOURCE_FILE"
  if ! camp_verify_source "$cached" "$SOURCE_SHA256" "$SOURCE_FILE"; then
    rm -f "$cached"
    failed=1
  fi
done
exit "$failed"
