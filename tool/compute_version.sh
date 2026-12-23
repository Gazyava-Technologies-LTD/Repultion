#!/usr/bin/env bash
set -euo pipefail

series="${1:?usage: compute_version.sh <series> <event> [pr-number]}"
event="${2:-push}"
pr_number="${3:-}"

if [[ ! "$series" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  echo "Invalid version series: $series" >&2
  exit 2
fi

if [[ "$event" == "pull_request" && -n "$pr_number" && ! "$pr_number" =~ ^[0-9]+$ ]]; then
  echo "Invalid PR number: $pr_number" >&2
  exit 2
fi

escaped_series="$(printf '%s' "$series" | sed 's/[.[\*^$()+?{|\\]/\\&/g')"
tag_re="^v${escaped_series}\\.([0-9]+)$"

tag=""
patch=0

pointed_tags=$(git tag --points-at HEAD "v${series}" "v${series}.*")
while IFS= read -r t; do
  t=${t%$'\r'}
  if [[ "$t" == "v${series}" ]]; then
    if [[ -z "$tag" ]]; then
      tag="$t"
      patch=0
    fi
  elif [[ "$t" =~ $tag_re ]]; then
    p=$((10#${BASH_REMATCH[1]}))
    if [[ -z "$tag" ]] || (( p > patch )); then
      tag="$t"
      patch="$p"
    fi
  fi
done <<< "$pointed_tags"

if [[ -z "$tag" ]]; then
  has_series_tag=false
  max_patch=0
  all_tags=$(git tag -l "v${series}" "v${series}.*")
  while IFS= read -r t; do
    t=${t%$'\r'}
    if [[ "$t" == "v${series}" ]]; then
      has_series_tag=true
    elif [[ "$t" =~ $tag_re ]]; then
      has_series_tag=true
      p=$((10#${BASH_REMATCH[1]}))
      if (( p > max_patch )); then
        max_patch="$p"
      fi
    fi
  done <<< "$all_tags"

  if [[ "$event" == "pull_request" ]]; then
    sha7=$(git rev-parse HEAD | cut -c1-7)
    if [[ "$has_series_tag" == true ]]; then
      patch="$max_patch"
    else
      patch=0
    fi
    if [[ -n "$pr_number" ]]; then
      name="${series}.${patch}+pr${pr_number}.${sha7}"
    else
      name="${series}.${patch}+pr.${sha7}"
    fi
    tag="v${name}"
    number=$((patch + 1))
  elif [[ -n "${GITHUB_REF:-}" && "$GITHUB_REF" != "refs/heads/main" && ( "$event" == "workflow_dispatch" || "$event" == "push" ) ]]; then
    sha7=$(git rev-parse HEAD | cut -c1-7)
    if [[ "$has_series_tag" == true ]]; then
      patch="$max_patch"
    else
      patch=0
    fi
    name="${series}.${patch}+dev.${sha7}"
    tag="v${name}"
    number=$((patch + 1))
  else
    if [[ "$has_series_tag" == true ]]; then
      patch=$((max_patch + 1))
      tag="v${series}.${patch}"
    else
      patch=0
      tag="v${series}"
    fi
    name="${series}.${patch}"
    number=$((patch + 1))
  fi
else
  name="${series}.${patch}"
  number=$((patch + 1))
fi

echo "Resolved desktop version: tag=$tag name=$name number=$number" >&2
printf '%s\n' "$name"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "tag=$tag"
    echo "name=$name"
    echo "number=$number"
  } >> "$GITHUB_OUTPUT"
fi
