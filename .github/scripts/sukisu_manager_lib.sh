# shellcheck shell=bash
# Sourced by fetch_manager.sh and mirror_manager.sh.
# shellcheck disable=SC2034  # the sourcing scripts use these

FORGEJO_HOST="${FORGEJO_HOST:-https://git.nya.shirkneko.top:20003}"
FORGEJO_SLUG="${FORGEJO_SLUG:-shirkneko/SukiSU}"
FORGEJO_REPO="$FORGEJO_HOST/$FORGEJO_SLUG"
FORGEJO_API="$FORGEJO_HOST/api/v1/repos/$FORGEJO_SLUG"
ARCHIVE_TAG=manager-archive
# The certificate the kernel checks in manager/apk_sign.c.
SIGNER_SHA="${SIGNER_SHA:-947ae944f3de4ed4c21a7e4f7953ecf351bfa2b36239da37a34111ad29993eef}"

# "<run id> <run number>" of the newest successful ci.yml run of commit $1.
fj_run_of() {
  curl -fsSL -m 60 --retry 2 --retry-delay 3 "$FORGEJO_API/actions/runs?head_sha=$1" 2>/dev/null \
    | jq -r '[.workflow_runs[]? | select(.workflow_id == "ci.yml" and .status == "success")][0]
             | select(.) | "\(.id) \(.index_in_repo)"' 2>/dev/null || true
}

# "<run id> <run number> <commit>" of the newest successful ci.yml run on main.
fj_latest_run() {
  curl -fsSL -m 60 --retry 2 --retry-delay 3 "$FORGEJO_API/actions/runs?workflow_id=ci.yml&limit=20" 2>/dev/null \
    | jq -r '[.workflow_runs[]? | select(.status == "success" and .prettyref == "main")][0]
             | select(.) | "\(.id) \(.index_in_repo) \(.commit_sha)"' 2>/dev/null || true
}

# Unpack the sukisu-manager artifact of run $1 into directory $2. Forgejo keeps
# artifacts for 7 days only.
fj_manager_into() {
  local url
  # The id comes from the server and becomes part of a path and a URL.
  [[ "$1" =~ ^[0-9]+$ ]] || { echo "::warning::upstream's CI sent a run id that is not a number"; return 1; }
  url="$(curl -fsSL -m 60 --retry 2 --retry-delay 3 "$FORGEJO_API/actions/runs/$1/artifacts" 2>/dev/null \
         | jq -r '[(if type == "array" then .[] else .artifacts[]? end)
                   | select(.name == "sukisu-manager" and (.expired | not))][0].archive_download_url // empty' \
           2>/dev/null || true)"
  [ -n "$url" ] || { echo "  run $1 has no unexpired sukisu-manager artifact"; return 1; }
  rm -rf "$2"; mkdir -p "$2"
  curl -fsSL -m 300 --retry 3 --retry-delay 5 --retry-connrefused -o "$2.zip" "$url" || return 1
  unzip -oqq "$2.zip" -d "$2" || return 1
  rm -f "$2.zip"
}

# "<asset id>\t<name>\t<label>" per file archived in repo $1, default this one.
# gh prints the error body on stdout, so a repo we cannot read must not pass as an id.
archive_rows() {
  local rid repo="${1:-$GITHUB_REPOSITORY}"
  rid="$(gh api "repos/$repo/releases?per_page=100" --paginate \
         --jq ".[] | select(.tag_name == \"$ARCHIVE_TAG\") | .id" 2>/dev/null | head -n1 || true)"
  [[ "$rid" =~ ^[0-9]+$ ]] || return 0
  gh api "repos/$repo/releases/$rid/assets?per_page=100" --paginate \
    --jq '.[] | [.id, .name, (.label // "")] | @tsv' 2>/dev/null || true
}

archive_names() {
  archive_rows "$@" | cut -f2
}

# A draft, so it does not show up among the releases.
archive_ensure() {
  gh release view "$ARCHIVE_TAG" -R "$GITHUB_REPOSITORY" >/dev/null 2>&1 \
    || gh release create "$ARCHIVE_TAG" -R "$GITHUB_REPOSITORY" --draft --title "SukiSU manager archive" \
         --notes "Upstream SukiSU manager builds, kept for fetch_manager.sh: Forgejo drops its CI artifacts after 7 days and Codeberg holds only the newest build." \
         >/dev/null
}

build_in_name() {
  sed -nE 's/.*_([0-9]+)(-arm64-v8a)?-release\.apk$/\1/p' <<< "$1"
}

# Upload $1 to the archive, labelled with commit $2. A build already there is
# not uploaded again under its other name (un-split CI APK, split release APK);
# it only gets the commit label if it has none.
archive_keep() {
  local b id name label arg="$1"
  [ -n "${GITHUB_REPOSITORY:-}" ] || return 0
  archive_ensure || return 1
  b="$(build_in_name "$(basename "$1")")"
  while IFS=$'\t' read -r id name label; do
    { [ -n "${id:-}" ] && [ "$(build_in_name "$name")" = "$b" ]; } || continue
    if [ -n "${2:-}" ] && [ -z "$label" ]; then
      gh api -X PATCH "repos/$GITHUB_REPOSITORY/releases/assets/$id" -f name="$name" -f label="commit $2" >/dev/null || return 1
      echo "  labelled $name with ${2:0:8}"
    fi
    return 0
  done < <(archive_rows)
  [ -z "${2:-}" ] || arg="$1#commit $2"
  gh release upload "$ARCHIVE_TAG" -R "$GITHUB_REPOSITORY" "$arg" >/dev/null \
    && echo "  archived $(basename "$1")${2:+ for ${2:0:8}}"
}
