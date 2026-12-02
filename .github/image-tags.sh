#!/usr/bin/env bash
# Prints the image tags (one per line, without the repository) for a git ref.
# Used by .github/workflows/build.yml; needs the full git history with tags.
#
#   image-tags.sh <ref> <event>
#
# Push events:   main       -> main, sha-<short>
#                v1.2.3     -> 1.2.3, sha-<short>, plus 1.2 if it is the newest
#                              1.2.x and latest if it is the newest release
#                v1.3.0-rc1 -> 1.3.0-rc1 (pre-releases never move other tags)
# Weekly rebuild (event "schedule"): only the moving tags (main, 1.2, latest),
# so 1.2.3 and sha-<short> always point at the image first built for them.
set -euo pipefail

ref=${1:?ref} event=${2:?event}
sha=$(git rev-parse --short=7 HEAD)
release_re='^v[0-9]+\.[0-9]+\.[0-9]+$'
newest() { git tag -l "$1" | grep -E "$release_re" | sort -V | tail -n 1 || true; }

tags=()
case "$ref" in
  refs/heads/main)
    tags+=(main)
    [[ $event == schedule ]] || tags+=("sha-$sha")
    ;;
  refs/tags/v*)
    v=${ref#refs/tags/v}
    if [[ v$v =~ $release_re ]]; then
      minor=${v%.*}
      [[ $event == schedule ]] || tags+=("$v" "sha-$sha")
      [[ $(newest "v$minor.*") == "v$v" ]] && tags+=("$minor")
      [[ $(newest 'v*') == "v$v" ]] && tags+=(latest)
    elif [[ $event != schedule ]]; then
      tags+=("$v")
    fi
    ;;
esac
((${#tags[@]})) || { echo "no image tags for $ref ($event)" >&2; exit 1; }
printf '%s\n' "${tags[@]}"
