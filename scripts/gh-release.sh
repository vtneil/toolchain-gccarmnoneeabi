#!/usr/bin/env bash
#
# Create a GitHub release with its tag on a given commit, upload the assets
# while it is still a draft, then publish it.
#
#   scripts/gh-release.sh TAG SHA TITLE NOTES_FILE ASSET...
#   scripts/gh-release.sh --exists TAG     # prints "true" or "false"
#
# A published release is never changed: bump the package revision instead.
# A draft (e.g. from an interrupted run) is filled in and published.
#
# The workflow token cannot create a tag on a commit whose workflow files
# differ from main's (GitHub needs the `workflows` permission for that). If
# main moved on that way, push the tag yourself and re-run the job; the
# message says how.

set -euo pipefail
REPO=${GITHUB_REPOSITORY:-vtneil/toolchain-gccarmnoneeabi}

release_state() {  # none | draft | published
  local d
  if d=$(gh release view "$1" -R "$REPO" --json isDraft -q .isDraft 2>/dev/null); then
    if [[ $d == true ]]; then echo draft; else echo published; fi
  else
    echo none
  fi
}

if [[ ${1:-} == --exists ]]; then
  if [[ $(release_state "$2") == published ]]; then echo true; else echo false; fi
  exit 0
fi

TAG=$1 SHA=$2 TITLE=$3 NOTES=$4; shift 4
[[ $# -gt 0 ]] || { echo "no assets" >&2; exit 1; }

tag_sha() {  # commit the remote tag points at, or nothing
  local obj type
  read -r obj type < <(gh api "repos/$REPO/git/ref/tags/$1" -q '"\(.object.sha) \(.object.type)"' 2>/dev/null) || return 0
  if [[ $type == tag ]]; then gh api "repos/$REPO/git/tags/$obj" -q .object.sha; else echo "$obj"; fi
}

state=$(release_state "$TAG")
if [[ $state == published ]]; then
  echo "::error::release $TAG is already published; it is left as it is. Bump the package revision to release again." >&2
  exit 1
fi

have=$(tag_sha "$TAG")
if [[ -n $have && $have != "$SHA" ]]; then
  echo "::error::tag $TAG exists on $have, not on the tested commit $SHA." >&2
  exit 1
fi

no_tag() {
  {
    echo "::error::could not create tag $TAG on $SHA with the workflow token."
    echo "If main has newer workflow files than $SHA, push the tag yourself and re-run this job:"
    echo "  git fetch origin && git tag $TAG $SHA && git push origin refs/tags/$TAG"
  } >&2
  exit 1
}

# a draft's tag is only created when it is published
if [[ $state == none ]]; then
  gh release create "$TAG" -R "$REPO" --draft --target "$SHA" \
    --title "$TITLE" --notes-file "$NOTES" >/dev/null || no_tag
fi
gh release upload "$TAG" -R "$REPO" "$@" --clobber
gh release edit "$TAG" -R "$REPO" --title "$TITLE" --notes-file "$NOTES" --draft=false >/dev/null || no_tag
[[ $(tag_sha "$TAG") == "$SHA" ]] || { echo "::error::tag $TAG is not on $SHA after publishing" >&2; exit 1; }
echo "released $TAG on $SHA: https://github.com/${REPO}/releases/tag/${TAG}"
