#!/usr/bin/env bash
set -euo pipefail

# Rewrites two blocks in README_PATH:
#
#   recent-contributions  public repos contributed to, sorted by last activity
#   recent-languages      language mix weighted by activity per repo
#
# Your own repos use the last DAYS days (default 30) and external repos use
# EXT_DAYS (default 90), since contributions elsewhere tend to be sparse.
# Language stats always use DAYS.
#
# Repositories without a description are skipped from the contributions list,
# so it only shows projects that are ready to present. Language stats still
# count every public repo you touched.
#
# Usage:
#   ./recent-contributions.sh            # update the readme in place
#   ./recent-contributions.sh --dry-run  # print the blocks instead
#   DRY_RUN=1 ./recent-contributions.sh
#
# Environment:
#   README_PATH   file to update (default: readme.md)
#   DAYS          window for your own repos (default: 30)
#   EXT_DAYS      window for other people's repos (default: 90)
#   OWNER         owner whose repos are listed as "building" (default: metruzanca)
#   EXCLUDE_REPO  repository to omit, usually the profile repo itself
#   LANG_INCLUDE  comma separated allowlist of languages shown in the share line

README_PATH="${README_PATH:-readme.md}"
DAYS="${DAYS:-30}"
EXT_DAYS="${EXT_DAYS:-90}"
OWNER="${OWNER:-metruzanca}"
EXCLUDE_REPO="${EXCLUDE_REPO:-$OWNER/$OWNER}"
LANG_INCLUDE="${LANG_INCLUDE:-Go,TypeScript,Shell,Gleam,Rust,Python}"

CONTRIB_START="<!-- recent-contributions:start -->"
CONTRIB_END="<!-- recent-contributions:end -->"
LANG_START="<!-- recent-languages:start -->"
LANG_END="<!-- recent-languages:end -->"

DRY_RUN="${DRY_RUN:-0}"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

command -v gh >/dev/null || { echo "gh is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
from="$(date -u -d "$DAYS days ago" +%Y-%m-%dT%H:%M:%SZ)"
from_ext="$(date -u -d "$EXT_DAYS days ago" +%Y-%m-%dT%H:%M:%SZ)"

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

build_repos() {
  jq -c --arg owner "$OWNER" --arg exclude "$EXCLUDE_REPO" '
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
    | map(select(.private == false and .name != $exclude))
    | map(if (.name | startswith($owner + "/")) then
            . + {own: true, label: (.name | split("/")[1])}
          else
            . + {own: false, label: .name}
          end)
  ' <<<"$1"
}

recent="$(gh api graphql -f query="$collection_query" -f from="$from" -f to="$now")"
repos_recent="$(build_repos "$recent")"
user_id="$(jq -r '.data.viewer.id' <<<"$recent")"

extended="$(gh api graphql -f query="$collection_query" -f from="$from_ext" -f to="$now")"
repos_extended="$(build_repos "$extended")"

# Own repos come from the short window, everything else from the long one.
repos="$(jq -c -n --argjson recent "$repos_recent" --argjson extended "$repos_extended" '
  ($recent | map(select(.own))) + ($extended | map(select(.own | not)))
')"

# Latest commit authored by the user on each repo default branch, plus the
# repo language bytes, queried in one request using aliases (r1, r2, ...).
repo_query=""
idxmap_lines=()
idx=0
while IFS=$'\t' read -r repo_owner repo_name is_own; do
  idx=$((idx + 1))
  since="$from"
  [[ "$is_own" == "false" ]] && since="$from_ext"
  repo_query+="  r${idx}: repository(owner: \"${repo_owner}\", name: \"${repo_name}\") { defaultBranchRef { target { ... on Commit { history(first: 1, author: {id: \"${user_id}\"}, since: \"${since}\") { nodes { committedDate } } } } } languages(first: 10, orderBy: {field: SIZE, direction: DESC}) { edges { size node { name } } } }"$'\n'
  idxmap_lines+=("r${idx}"$'\t'"${repo_owner}/${repo_name}")
done < <(jq -r '.[] | "\(.name | split("/")[0])\t\(.name | split("/")[1])\t\(.own)"' <<<"$repos")

if [[ ${#idxmap_lines[@]} -gt 0 ]]; then
  repo_data="$(gh api graphql -f query="query {
${repo_query}}")"
  idxmap="$(printf '%s\n' "${idxmap_lines[@]}" | jq -Rn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries')"
else
  repo_data='{"data":{}}'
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

rendered="$(jq -n \
  --argjson repos "$repos" \
  --argjson recent_repos "$repos_recent" \
  --argjson repo_data "$repo_data" \
  --argjson prs "$prs" \
  --argjson idxmap "$idxmap" \
  --argjson lang_include "$(printf '%s' "$LANG_INCLUDE" | jq -Rc 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))')" \
  --arg from "$from" \
  --arg from_ext "$from_ext" \
  --argjson days "$DAYS" \
  --argjson ext_days "$EXT_DAYS" '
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
  def date_map($threshold):
    (.data.viewer.pullRequests.nodes
     | map(select(.createdAt >= $threshold))
     | group_by(.repository.nameWithOwner)
     | map({key: .[0].repository.nameWithOwner, value: (map(.createdAt) | max)})
     | from_entries);
  def lang_table($repos; $langs; $include):
    ($include | map(ascii_downcase)) as $included
    | ([$repos[] as $r
      | ($langs[$r.name] // []) as $edges
      | ($edges | map(.size) | add // 0) as $total
      | select($total > 0)
      | $edges[]
      | {lang: .node.name, weight: (.size / $total * $r.count)}]
     | map(select((.lang | ascii_downcase) as $l | ($included | index($l)) != null))
     | group_by(.lang)
     | map({lang: .[0].lang, weight: (map(.weight) | add)})
     | sort_by(-.weight, .lang)
     | .[:8]
     | (map(.weight) | add) as $sum
     | map(. + {raw: (.weight / $sum * 1000)})
     | map(. + {tenths: (.raw | floor), rem: (.raw - (.raw | floor))})
     | (1000 - (map(.tenths) | add)) as $left
     | (sort_by(-.rem, .lang) | to_entries
        | map(if .key < $left then .value + {tenths: (.value.tenths + 1)} else .value end))
     | sort_by(-.tenths, .lang)
     | if length == 0 then ""
       else (map("\(( .tenths / 10 | floor)).\(.tenths % 10)% \(.lang)") | join(", "))
       end);

  ($repo_data.data // {}
   | to_entries
   | map({key: $idxmap[.key], value: (.value.defaultBranchRef.target.history.nodes[0].committedDate // null)})
   | from_entries) as $commitdates
  | ($repo_data.data // {}
     | to_entries
     | map({key: $idxmap[.key], value: (.value.languages.edges // [])})
     | from_entries) as $langs
  | ($prs | date_map($from)) as $prdates_recent
  | ($prs | date_map($from_ext)) as $prdates_extended
  | $repos
  | map(. + {
      date: (
        (if .own
         then maxdate($commitdates[.name]; $prdates_recent[.name])
         else maxdate($commitdates[.name]; $prdates_extended[.name])
         end) // (if .own then $from else $from_ext end)
      )
    })
  | map(. + {ts: (.date | timestamp)})
  | sort_by(-.ts, .name)
  | map(. + {desc: (.desc | short)})
  as $all
  | ($all | map(select(.desc != ""))) as $shown
  | ($shown | map(select(.own))) as $own
  | ($shown | map(select(.own | not))) as $external
  | {
      contributions:
        (if ($shown | length) == 0 then
           "No public repositories with a description were contributed to recently."
         else
           (if ($own | length) > 0 then
              "### What I have been building (last \($days) days)\n\n" + table($own)
            else "" end)
           + (if ($external | length) > 0 then
                (if ($own | length) > 0 then "\n\n" else "" end)
                + "### Contributing elsewhere (last \($ext_days) days)\n\n" + table($external)
              else "" end)
         end),
      languages:
        (lang_table($recent_repos; $langs; $lang_include) as $t
         | if $t == "" then "No language data for the last \($days) days."
           else "### Languages (last \($days) days)\n\n" + $t end)
    }
')"

contributions_block="$(jq -r '.contributions' <<<"$rendered")"
languages_block="$(jq -r '.languages' <<<"$rendered")"

if [[ "$DRY_RUN" == "1" ]]; then
  printf '%s\n\n%s\n' "$contributions_block" "$languages_block"
  exit 0
fi

[[ -f "$README_PATH" ]] || { echo "missing $README_PATH" >&2; exit 1; }

replace_block() {
  local start="$1" end="$2" content="$3"
  grep -qF "$start" "$README_PATH" || { echo "missing marker $start in $README_PATH" >&2; return 1; }
  grep -qF "$end" "$README_PATH" || { echo "missing marker $end in $README_PATH" >&2; return 1; }

  local block_file tmp_file
  block_file="$(mktemp)"
  tmp_file="$(mktemp)"
  printf '%s\n' "$content" > "$block_file"

  awk -v start="$start" -v end="$end" -v blockfile="$block_file" '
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
  rm -f "$block_file"
}

replace_block "$CONTRIB_START" "$CONTRIB_END" "$contributions_block"
replace_block "$LANG_START" "$LANG_END" "$languages_block"
