#!/usr/bin/env bash
set -euo pipefail

# Rewrites the block between the markers in README_PATH with a summary of
# public repositories contributed to over the last DAYS days.
#
# Usage:
#   ./recent-contributions.sh            # update the readme in place
#   ./recent-contributions.sh --dry-run  # print the block instead
#   DRY_RUN=1 ./recent-contributions.sh
#
# Environment:
#   README_PATH   file to update (default: readme.md)
#   DAYS          window size in days (default: 30)
#   OWNER         owner whose repos are listed as "building" (default: metruzanca)
#   EXCLUDE_REPO  repository to omit, usually the profile repo itself

README_PATH="${README_PATH:-readme.md}"
DAYS="${DAYS:-30}"
OWNER="${OWNER:-metruzanca}"
EXCLUDE_REPO="${EXCLUDE_REPO:-$OWNER/$OWNER}"

START_MARKER="<!-- recent-contributions:start -->"
END_MARKER="<!-- recent-contributions:end -->"

DRY_RUN="${DRY_RUN:-0}"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

command -v gh >/dev/null || { echo "gh is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

from="$(date -u -d "$DAYS days ago" +%Y-%m-%dT%H:%M:%SZ)"
to="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

query='
query($from: DateTime!, $to: DateTime!) {
  viewer {
    contributionsCollection(from: $from, to: $to) {
      commitContributionsByRepository(maxRepositories: 100) {
        repository { nameWithOwner isPrivate url description }
        contributions { totalCount }
      }
      pullRequestContributionsByRepository(maxRepositories: 100) {
        repository { nameWithOwner isPrivate url description }
        contributions { totalCount }
      }
      issueContributionsByRepository(maxRepositories: 100) {
        repository { nameWithOwner isPrivate url description }
        contributions { totalCount }
      }
      pullRequestReviewContributionsByRepository(maxRepositories: 100) {
        repository { nameWithOwner isPrivate url description }
        contributions { totalCount }
      }
    }
  }
}'

raw="$(gh api graphql -f query="$query" -f from="$from" -f to="$to")"

block="$(printf '%s' "$raw" | jq -r --arg owner "$OWNER" --arg exclude "$EXCLUDE_REPO" --argjson days "$DAYS" '
  def cell: gsub("\\|"; "\\\\|") | gsub("[\\n\\r\\t]+"; " ");
  def short:
    cell as $d
    | if $d == "" then "no description"
      elif ($d | length) > 100 then ($d[0:97] + "...")
      else $d end;
  def table($rows):
    "| Project | What it is | Activity |\n| --- | --- | --- |\n"
    + ($rows | map("| [\(.label)](\(.url)) | \(.desc) | \(.count) |") | join("\n"));

  .data.viewer.contributionsCollection
  | [.commitContributionsByRepository[],
     .pullRequestContributionsByRepository[],
     .issueContributionsByRepository[],
     .pullRequestReviewContributionsByRepository[]]
  | group_by(.repository.nameWithOwner)
  | map({
      name: .[0].repository.nameWithOwner,
      url: .[0].repository.url,
      desc: .[0].repository.description,
      private: .[0].repository.isPrivate,
      count: (map(.contributions.totalCount) | add)
    })
  | map(select(.private == false and .name != $exclude))
  | map(if (.name | startswith($owner + "/")) then
          . + {own: true, label: (.name | split("/")[1])}
        else
          . + {own: false, label: .name}
        end)
  | sort_by(-.count, .name)
  | map(. + {desc: (.desc // "") | short})
  as $repos
  | ($repos | map(select(.own))) as $own
  | ($repos | map(select(.own | not))) as $external
  | if ($repos | length) == 0 then
      "No public contributions in the last \($days) days."
    else
      "### What I have been building (last \($days) days)\n\n"
      + table($own)
      + (if ($external | length) > 0 then
          "\n\n### Contributing elsewhere (last \($days) days)\n\n" + table($external)
        else "" end)
    end
')"

if [[ "$DRY_RUN" == "1" ]]; then
  printf '%s\n' "$block"
  exit 0
fi

[[ -f "$README_PATH" ]] || { echo "missing $README_PATH" >&2; exit 1; }
grep -qF "$START_MARKER" "$README_PATH" || { echo "missing start marker in $README_PATH" >&2; exit 1; }
grep -qF "$END_MARKER" "$README_PATH" || { echo "missing end marker in $README_PATH" >&2; exit 1; }

block_file="$(mktemp)"
trap 'rm -f "$block_file"' EXIT
printf '%s\n' "$block" > "$block_file"

tmp_file="$(mktemp)"
awk -v start="$START_MARKER" -v end="$END_MARKER" -v blockfile="$block_file" '
  $0 == start {
    print start
    while ((getline line < blockfile) > 0) print line
    close(blockfile)
    skipping = 1
    next
  }
  $0 == end { skipping = 0; print end; next }
  !skipping { print }
' "$README_PATH" > "$tmp_file"

mv "$tmp_file" "$README_PATH"
