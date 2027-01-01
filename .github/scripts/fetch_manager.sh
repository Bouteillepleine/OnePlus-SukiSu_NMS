#!/usr/bin/env bash
set -euo pipefail

for v in UPSTREAM DRIVER_VER KSU_REF OUT_DIR GH_TOKEN GITHUB_ENV; do
  [ -n "${!v:-}" ] || { echo "::error::fetch_manager: $v is not set"; exit 1; }
done
KSU_SHA="${KSU_SHA:-}"

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGNER="$SCRIPTS_DIR/apk_signer_digest.py"
[ -f "$SIGNER" ] || { echo "::error::fetch_manager: $SIGNER is missing"; exit 1; }
# shellcheck source=sukisu_manager_lib.sh
. "$SCRIPTS_DIR/sukisu_manager_lib.sh"

mkdir -p "$OUT_DIR"
dl="$(mktemp -d)"
reasons=()
build="" normal_path="" source_md=""

# Upstream ships no spoofed manager, so only the plain one is looked for.
# The kernels are arm64, so of a per-ABI split build only arm64-v8a is of any
# use here. The CI artifacts ship one un-split APK
# (SukiSU_Nova_v3.0.1_35204-release.apk); the manager-ci release splits per ABI,
# and the Nova rename put a brand word in front of the version
# (SukiSU_Nova_v3.0.0_30000-arm64-v8a-release.apk), so that word is optional
# here -- both namings are in flight at once. Anchoring both '_'-delimited
# fields either side of it is what keeps x86_64 out: its own '_' makes the tail
# of SukiSU_Nova_v3.0.0_30000-x86_64-release.apk read as a build number.
apk_re='^SukiSU(_[A-Za-z]+)?_[^_]*_[0-9]+(-arm64-v8a)?-release'

build_of() {
  sed -nE 's/.*_([0-9]+)(-arm64-v8a)?-release\.apk$/\1/p' <<< "$1"
}

# Newest build among $1, preferring an exact $DRIVER_VER hit. The build number
# is read off the name rather than sorted on a field, because an ABI segment can
# itself hold a '_' (x86_64). A miss returns empty rather than failing, which
# pipefail would turn into an abort.
pick() {
  local hits
  hits="$(grep -E -- "${apk_re}\.apk\$" <<< "$1" || true)"
  [ -n "$hits" ] || return 0
  awk -v want="$DRIVER_VER" '
    { b=$0; sub(/.*_/,"",b); sub(/-.*/,"",b)
      if (b+0 >= best+0) { best=b+0; last=$0 }
      if (b+0 == want+0) exact=$0 }
    END { print (exact != "" ? exact : last) }' <<< "$hits"
}

# Upstream's own Forgejo. kernel/Kbuild already reads LOCAL_COUNT from this host,
# so it is where the driver version itself comes from; GitHub is a mirror of it.
GITEA_REPO="$FORGEJO_REPO"
GITEA_API="$FORGEJO_API"

# Upstream's Gitea CI publishes every manager-ci build as a rolling Codeberg
# release; the manager-ci release on the Gitea itself carries no assets and links
# there. Rolling means only the newest main build is on it. cnb.cool, the
# previous home, now answers 403.
CODEBERG_HOST="${CODEBERG_HOST:-https://codeberg.org}"
CODEBERG_SLUG="${CODEBERG_SLUG:-zako_nya/SukiSU}"
CODEBERG_REPO="$CODEBERG_HOST/$CODEBERG_SLUG"
CODEBERG_API="$CODEBERG_HOST/api/v1/repos/$CODEBERG_SLUG"

# ARCHIVE_TAG (sukisu_manager_lib.sh): mirror-manager.yml fills it daily, and
# from_forgejo_run below adds what it fetches. The main builder's is public and read too.
ARCHIVE_SRC=Bouteillepleine/OPlus-Kernels_SUSFS_NMS

# Highest build in $1 that is at or below the driver. Never above it: a manager
# ahead of its driver is the same uapi mismatch from the other side.
best_at_or_below() {
  build_of "$1" | awk -v want="$DRIVER_VER" \
    '$0+0 <= want+0 && $0+0 > best+0 { best=$0 } END { if (best) print best }'
}

# Just the names in $1 whose build is exactly $2.
names_at() {
  local n
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    [ "$(build_of "$n")" = "$2" ] && printf '%s\n' "$n"
  done <<< "$1"
}

# Asset names of tag $2 on host $1.
host_names() {
  case "$1" in
    gitea)  curl -fsSL -m 60 --retry 2 --retry-delay 3 "$GITEA_API/releases/tags/$2" 2>/dev/null \
              | jq -r '.assets[]?.name' 2>/dev/null || true ;;
    github) gh release view "$2" -R "$UPSTREAM" --json assets -q '.assets[].name' 2>/dev/null || true ;;
    codeberg) curl -fsSL -m 60 --retry 2 --retry-delay 3 "$CODEBERG_API/releases/tags/$2" 2>/dev/null \
              | jq -r '.assets[]?.name' 2>/dev/null || true ;;
    archive) [ -z "${GITHUB_REPOSITORY:-}" ] || archive_names
             archive_names "$ARCHIVE_SRC" ;;
  esac
}

# Download asset $3 of tag $2 from host $1 into $dl, over what a broken download left there.
host_fetch() {
  case "$1" in
    gitea)  curl -fsSL -m 300 --retry 3 --retry-delay 5 --retry-connrefused \
              -o "$dl/$3" "$GITEA_REPO/releases/download/$2/$3" ;;
    github) gh release download "$2" -R "$UPSTREAM" --pattern "$3" --dir "$dl" --clobber ;;
    # Codeberg downloads can stop short (a cancelled HTTP/2 stream, or a 200 that
    # closes a few KB early) or stall, none of which curl retries by default.
    codeberg) curl -fsSL --http1.1 -m 300 --speed-limit 4096 --speed-time 60 \
              --retry 4 --retry-delay 10 --retry-all-errors \
              -o "$dl/$3" "$CODEBERG_REPO/releases/download/$2/$3" ;;
    archive) gh release download "$2" -R "$GITHUB_REPOSITORY" --pattern "$3" --dir "$dl" --clobber \
               || gh release download "$2" -R "$ARCHIVE_SRC" --pattern "$3" --dir "$dl" --clobber ;;
  esac
}

# Every APK that leaves this script must carry the certificate the kernel checks
# in manager/apk_sign.c. That gate, not the host it came from, is what makes a
# non-GitHub source safe to take: an APK without it could not act as the manager.
verify_signed() {
  if ! python3 -I "$SIGNER" "$1" "$SIGNER_SHA" >/dev/null; then
    echo "  x $(basename "$1") is not signed by the official manager certificate"
    return 1
  fi
  echo "  ok $(basename "$1")"
}

# Release assets. A $KSU_REF release family is served by its own assets. Failing
# that, candidates are ranked by how close their build sits to the driver and
# never by which host they live on. GitHub's manager-ci stopped being refreshed
# on 2026-11-15 when upstream moved CI mirroring to cnb.cool: it held 30000 while
# the stable release held 35000 and upstream's Gitea held the exact 35034, so
# ranking by source shipped the worst of the three. The Gitea release has since
# gone empty too, and on 2026-11-30 the CI moved from cnb.cool to Codeberg, which
# is ranked alongside them, as is our own archive of past Codeberg builds.
from_release() {
  local family t names n tag b host cand fetched=0

  family="$(grep -E "$family_re" <<< "$tags" || true)"
  if [ -n "$family" ]; then
    tag=""
    for t in $family; do
      n="$(pick "$(host_names github "$t")")"
      if [ -n "$n" ]; then tag="$t"; break; fi
    done
    [ -n "$tag" ] || { echo "  no release in the $KSU_REF family has a manager APK"; return 1; }
    host=github
  else
    # One line per candidate: "<build>\t<host>\t<tag>", best build first.
    cand="$( { for host in codeberg gitea github; do
                 b="$(best_at_or_below "$(host_names "$host" manager-ci)")"
                 [ -z "$b" ] || printf '%s\t%s\tmanager-ci\n' "$b" "$host"
               done
               b="$(best_at_or_below "$(host_names archive "$ARCHIVE_TAG")")"
               [ -z "$b" ] || printf '%s\tarchive\t%s\n' "$b" "$ARCHIVE_TAG"
               t="$(head -n1 <<< "$tags")" b=""
               [ -z "$t" ] || b="$(best_at_or_below "$(host_names github "$t")")"
               [ -z "$b" ] || printf '%s\tgithub\t%s\n' "$b" "$t"
             } | sort -t"$(printf '\t')" -k1,1nr )"
    [ -n "$cand" ] || { echo "  no manager at or below driver $DRIVER_VER"; return 1; }

    tag="" n=""
    while IFS="$(printf '\t')" read -r b host t; do
      [ -n "${b:-}" ] || continue
      echo "  candidate: $t on $host, build $b"
      names="$(names_at "$(host_names "$host" "$t")" "$b")"
      n="$(pick "$names")"
      [ -n "$n" ] || { echo "    no arm64 plain APK"; continue; }
      # A host that lists the APK but cannot deliver it passes to the next candidate.
      if ! { host_fetch "$host" "$t" "$n" && verify_signed "$dl/$n"; } </dev/null; then
        echo "    could not download a verified $n from $host"
        n=""
        continue
      fi
      fetched=1
      tag="$t"
      if [ "$b" = "$DRIVER_VER" ]; then
        reasons+=("$no_own, so this is the \`$t\` build that matches driver $DRIVER_VER")
      else
        reasons+=("$no_own, so this is \`$t\` build $b -- the newest upstream manager at or below driver $DRIVER_VER")
      fi
      break
    done <<< "$cand"
    [ -n "$tag" ] || { echo "  no candidate carried an arm64 manager"; return 1; }
  fi

  if [ "$fetched" != 1 ]; then
    host_fetch "$host" "$tag" "$n" || return 1
    verify_signed "$dl/$n" || return 1
  fi
  normal_path="$dl/$n"
  build="$(build_of "$n")"

  case "$host" in
    gitea) source_md="the upstream prerelease [$tag]($GITEA_REPO/releases/tag/$tag) on upstream's own Gitea -- GitHub's mirror of it is stale" ;;
    codeberg) source_md="upstream's CI build on [Codeberg]($CODEBERG_REPO/releases/tag/$tag), where upstream publishes the newest \`$tag\` build" ;;
    archive) source_md="upstream's CI build, kept in our archive since Forgejo drops CI artifacts after 7 days and Codeberg holds only the newest build" ;;
    *)     source_md="the upstream release [$tag](https://github.com/$UPSTREAM/releases/tag/$tag)" ;;
  esac
}

# The exact build of the driver, from the archive.
from_archive() {
  local n
  n="$(names_at "$(host_names archive "$ARCHIVE_TAG")" "$DRIVER_VER")"
  n="$(pick "$n")"
  [ -n "$n" ] || { echo "  the archive has no build $DRIVER_VER"; return 1; }
  host_fetch archive "$ARCHIVE_TAG" "$n" && verify_signed "$dl/$n" || return 1
  normal_path="$dl/$n" build="$DRIVER_VER"
  source_md="upstream's CI build $DRIVER_VER, kept in our archive"
}

# The manager upstream's Forgejo CI built from the very commit the kernels came
# from. It is kept for 7 days only, so it also goes into the archive.
from_forgejo_run() {
  local run idx n b
  [ -n "$KSU_SHA" ] || { echo "  no kernel commit to look up"; return 1; }
  read -r run idx <<< "$(fj_run_of "$KSU_SHA")" || true
  [ -n "${run:-}" ] || { echo "  no successful ci.yml run for ${KSU_SHA:0:8} on upstream's Forgejo"; return 1; }
  echo "  ci.yml run $idx built ${KSU_SHA:0:8}"
  fj_manager_into "$run" "$dl/fj" || return 1
  n="$(pick "$(cd "$dl/fj" && ls -1)")"
  [ -n "$n" ] || { echo "  run $idx carries no arm64 manager APK"; return 1; }
  b="$(build_of "$n")"
  [ "$b" = "$DRIVER_VER" ] || { echo "  x $n is build $b, driver is $DRIVER_VER"; return 1; }
  verify_signed "$dl/fj/$n" || return 1
  archive_keep "$dl/fj/$n" "$KSU_SHA" || echo "::warning::could not keep $n in $ARCHIVE_TAG"
  normal_path="$dl/fj/$n" build="$b"
  source_md="upstream's [CI build]($FORGEJO_REPO/actions/runs/$idx) of \`${KSU_SHA:0:8}\`"
}

# Upstream's releases. When GitHub does not answer, the other hosts are still asked.
tags="" no_own="\`$KSU_REF\` has no release of its own"
for try in 1 2 3; do
  tags="$(gh release list -R "$UPSTREAM" -L 50 --json tagName,isPrerelease,isDraft \
    -q '.[] | select((.isPrerelease or .isDraft) | not) | .tagName')" && break
  [ "$try" = 3 ] || sleep $((try * 5))
done
[ -n "$tags" ] || { echo "::warning::could not read the releases of $UPSTREAM"; no_own="the releases of $UPSTREAM could not be read"; }
family_re="^$(printf '%s' "$KSU_REF" | sed 's/[.]/\\./g')(-r[0-9]+)?$"

# A tag build is served by its own release assets. A branch build takes the
# driver's exact build first and only then the nearest one below it.
sources="from_release"
if ! grep -qE "$family_re" <<< "$tags"; then
  sources="from_archive from_forgejo_run from_release"
fi

for source in $sources; do
  echo "::group::$source"
  if "$source" && [ -n "$normal_path" ]; then
    echo "::endgroup::"
    break
  fi
  build="" normal_path="" source_md=""
  echo "::endgroup::"
done

if [ -z "$normal_path" ]; then
  echo "::warning::nothing in $UPSTREAM pairs a manager APK with kernel ref $KSU_REF (driver build $DRIVER_VER); not attaching a manager"
  exit 0
fi

cp "$normal_path" "$OUT_DIR/SukiSU_${build}_normal.apk"
if [ "$build" -ne "$DRIVER_VER" ]; then
  reasons+=("the kernels report $DRIVER_VER")
  echo "::warning::no SukiSU manager build $DRIVER_VER is available; attaching $build, the nearest one below it"
fi
note=""
if [ "${#reasons[@]}" -gt 0 ]; then
  note=" ($(IFS=';'; printf '%s' "${reasons[*]}" | sed 's/;/; /g'))"
fi

{
  echo "MGR_BUILD=$build"
  echo "MGR_SOURCE=$source_md"
  echo "MGR_NORMAL=SukiSU_${build}_normal.apk"
  echo "MGR_NOTE=$note"
} >> "$GITHUB_ENV"

echo "attached SukiSU manager $build from $source_md"
ls -la "$OUT_DIR"
