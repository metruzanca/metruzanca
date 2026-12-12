#!/usr/bin/env bash
set -euo pipefail

# Rewrites the block between the markers in README_PATH with a summary of
# public repositories contributed to over the last DAYS days.
#
# Repositories without a description are skipped, so the list only shows
# projects that are ready to present. Entries are sorted by the date of the
# most recent contribution.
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

collection_query='
query($from: DateTime!, $to: DateTime!) {
  viewer {
    id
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

viewer="$(gh api graphql -f query="$collection_query" -f from="$from" -f to="$to")"
user_id="$(jq -r '.data.viewer.id' <<<"$viewer")"

# Public, described repos with activity in the window.
repos="$(jq -c --arg owner "$OWNER" --arg exclude "$EXCLUDE_REPO" '
  def trimmed: gsub("^\\s+|\\s+$"; "");
  .data.viewer.contributionsCollection
  | [.commitContributionsByRepository[],
     .pullRequestContributionsByRepository[],
     .issueContributionsByRepository[],
     .pullRequestReviewContributionsByRepository[]]
  | group_by(.repository.nameWithOwner)
  | map({
      name: .[0].repository.nameWithOwner,
      url: .[0].repository.url,
      desc: (.[0].repository.description // "" | trimmed),
      private: .[0].repository.isPrivate,
      count: (map(.contributions.totalCount) | add)
    })
  | map(select(.private == false and .name != $exclude and (.desc | length) > 0))
  | map(if (.name | startswith($owner + "/")) then
          . + {own: true, label: (.name | split("/")[1])}
        else
          . + {own: false, label: .name}
        end)
' <<<"$viewer")"

# Latest commit authored by the user on each repo default branch, queried in
# one request using aliases (r1, r2, ...).
commit_query=""
idxmap_lines=()
idx=0
while IFS=$'\t' read -r repo_owner repo_name; do
  idx=$((idx + 1))
  commit_query+="  r${idx}: repository(owner: \"${repo_owner}\", name: \"${repo_name}\") { defaultBranchRef { target { ... on Commit { history(first: 1, author: {id: \"${user_id}\"}, since: \"${from}\") { nodes { committedDate } } } } } }"$'\n'
  idxmap_lines+=("r${idx}"$'\t'"${repo_owner}/${repo_name}")
done < <(jq -r '.[] | "\(.name | split("/")[0])\t\(.name | split("/")[1])"' <<<"$repos")

if [[ ${#idxmap_lines[@]} -gt 0 ]]; then
  commits="$(gh api graphql -f query="query {
${commit_query}}")"
  idxmap="$(printf '%s\n' "${idxmap_lines[@]}" | jq -Rn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries')"
else
  commits='{"data":{}}'
  idxmap='{}'
fi

# Creation dates of the user's recent pull requests, used for repos where the
# only contribution is a PR (for example forks and other people's projects).
prs="$(gh api graphql -f query='
query {
  viewer {
    pullRequests(first: 100, orderBy: {field: UPDATED_AT, direction: DESC}) {
      nodes { createdAt repository { nameWithOwner } }
    }
  }
}')"

block="$(jq -rn \
  --argjson repos "$repos" \
  --argjson commits "$commits" \
  --argjson prs "$prs" \
  --argjson idxmap "$idxmap" \
  --arg from "$from" \
  --argjson days "$DAYS" '
  def cell: gsub("\\|"; "\\\\|") | gsub("[\\n\\r\\t]+"; " ");
  def short:
    cell as $d
    | if ($d | length) > 100 then ($d[0:97] + "...") else $d end;
  def maxdate($a; $b):
    if $a == null then $b
    elif $b == null then $a
    elif $a > $b then $a
    else $b end;
  def timestamp:
    sub("\\.[0-9]+"; "") | fromdateiso8601;
  def pretty:
    .[0:10] as $d
    | ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"][($d[5:7] | tonumber) - 1]
      + " " + ($d[8:10] | tonumber | tostring);
  def table($rows):
    "| Project | What it is | Activity | Last active |\n| --- | --- | --- | --- |\n"
    + ($rows | map("| [\(.label)](\(.url)) | \(.desc) | \(.count) | \(.date | pretty) |") | join("\n"));

  ($commits.data // {}
   | to_entries
   | map({key: $idxmap[.key], value: (.value.defaultBranchRef.target.history.nodes[0].committedDate // null)})
   | from_entries) as $commitdates
  | ($prs.data.viewer.pullRequests.nodes
     | map(select(.createdAt >= $from))
     | group_by(.repository.nameWithOwner)
     | map({key: .[0].repository.nameWithOwner, value: (map(.createdAt) | max)})
     | from_entries) as $prdates
  | $repos
  | map(. + {date: ((maxdate($commitdates[.name]; $prdates[.name])) // $from)})
  | map(. + {ts: (.date | timestamp)})
  | sort_by(-.ts, .name)
  | map(. + {desc: .desc | short})
  as $sorted
  | ($sorted | map(select(.own))) as $own
  | ($sorted | map(select(.own | not))) as $external
  | if ($sorted | length) == 0 then
      "No public repositories with a description were contributed to in the last \($days) days."
    else
      (if ($own | length) > 0 then
         "### What I have been building (last \($days) days)\n\n" + table($own)
       else "" end)
      + (if ($external | length) > 0 then
          (if ($own | length) > 0 then "\n\n" else "" end)
          + "### Contributing elsewhere (last \($days) days)\n\n" + table($external)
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
tmp_file="$(mktemp)"
trap 'rm -f "$block_file" "$tmp_file"' EXIT
printf '%s\n' "$block" > "$block_file"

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
