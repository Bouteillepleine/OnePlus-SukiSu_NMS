#!/usr/bin/env bash
# Copy SukiSU manager builds into this repo's manager-archive before upstream
# drops them: the Forgejo CI build of the pinned commit and of the newest main
# commit (artifacts last 7 days), and Codeberg's rolling manager-ci build.
set -euo pipefail
: "${GH_TOKEN:?}" "${GITHUB_REPOSITORY:?}"
KEEP="${KEEP:-30}"
CODEBERG="${CODEBERG:-https://codeberg.org/zako_nya/SukiSU}"
CODEBERG_API="${CODEBERG_API:-https://codeberg.org/api/v1/repos/zako_nya/SukiSU}"

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=sukisu_manager_lib.sh
. "$SCRIPTS_DIR/sukisu_manager_lib.sh"
apk_re='^SukiSU(_[A-Za-z]+)?_[^_]*_[0-9]+(-arm64-v8a)?-release\.apk$'
dl="$(mktemp -d)"
archive_ensure

keep_verified() {
  if python3 -I "$SCRIPTS_DIR/apk_signer_digest.py" "$1" "$SIGNER_SHA" >/dev/null; then
    archive_keep "$1" "${2:-}"
  else
    echo "::warning::$(basename "$1") is not signed by the official manager certificate; not archived"
  fi
}

pinned="$(jq -r '.ksu.sha // empty' "$SCRIPTS_DIR/../pins.json")"
runs=""
if [ -n "$pinned" ]; then
  r="$(fj_run_of "$pinned")"
  if [ -n "$r" ]; then runs+="$r $pinned"$'\n'; else echo "no successful ci.yml run for the pinned ${pinned:0:8}"; fi
fi
r="$(fj_latest_run)"
if [ -n "$r" ]; then runs+="$r"$'\n'; else echo "::warning::cannot list upstream's Forgejo CI runs"; fi

seen=" "
while read -r id idx sha; do
  [ -n "${id:-}" ] || continue
  # Both come from upstream's server.
  [[ "$id" =~ ^[0-9]+$ && "${sha:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "::warning::skipping a CI run with a malformed id or commit"; continue; }
  [[ "$seen" == *" $id "* ]] && continue
  seen+="$id "
  echo "ci.yml run $idx (${sha:0:8})"
  fj_manager_into "$id" "$dl/run$id" || continue
  for f in "$dl/run$id"/*.apk; do
    { [ -f "$f" ] && grep -qE -- "$apk_re" <<< "$(basename "$f")"; } || continue
    keep_verified "$f" "$sha"
  done
done <<< "$runs"

have_build() {
  local builds
  builds="$(archive_names | while read -r a; do build_in_name "$a"; done)"
  grep -qxF -- "$1" <<< "$builds"
}

echo "Codeberg manager-ci"
for n in $(curl -fsSL -m 60 --retry 3 "$CODEBERG_API/releases/tags/manager-ci" 2>/dev/null \
           | jq -r '.assets[]?.name' 2>/dev/null | grep -E -- "$apk_re" || true); do
  if have_build "$(build_in_name "$n")"; then
    echo "  have $(build_in_name "$n")"
    continue
  fi
  curl -fsSL --http1.1 -m 300 --speed-limit 4096 --speed-time 60 --retry 4 --retry-delay 10 --retry-all-errors \
    -o "$dl/$n" "$CODEBERG/releases/download/manager-ci/$n" || { echo "::warning::could not download $n from Codeberg"; continue; }
  keep_verified "$dl/$n"
done

# Keep the newest $KEEP builds, and always the pinned commit's.
archive_rows | while IFS=$'\t' read -r aid name label; do
  printf '%s\t%s\t%s\t%s\n' "$(build_in_name "$name")" "$aid" "$name" "$label"
done | sort -t$'\t' -k1,1nr | awk -F'\t' -v k="$KEEP" -v pin="commit $pinned" \
  '!($1 in s) { s[$1]; c++ } c > k && $4 != pin { print $2 "\t" $3 }' |
while IFS=$'\t' read -r aid name; do
  gh api -X DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$aid" >/dev/null && echo "pruned $name"
done
echo "archive: $(archive_names | wc -l) file(s)"
