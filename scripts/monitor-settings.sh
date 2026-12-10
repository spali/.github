#!/usr/bin/env bash
# Settings and ruleset checks for central repositories: settings-alerts,
# settings-pvr, settings-actions, settings-event-policy, ruleset-main,
# ruleset-tags (expected values: README "Set up a new repository", steps 6 to
# 8). settings-merge runs for all
# own repositories in monitor-health.sh.
# Writes findings only. Env: FINDINGS INVENTORY CONFIG (file paths).
# shellcheck disable=SC2016 # jq programs, $vars are jq variables
set -euo pipefail
# shellcheck source=scripts/monitor-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/monitor-lib.sh"

need_env FINDINGS INVENTORY CONFIG

# report CHECK REPO PROBLEMS: one red finding when PROBLEMS is not empty.
report() {
  [[ -z $3 ]] || finding red "$1" "$2" "$3"
}

# check_json CHECK REPO PATH PROGRAM [JQ_ARGS...] reads PATH and reports what
# PROGRAM (which prints the problems joined by "; ") finds.
check_json() {
  local check=$1 repo=$2 body problems program=$4
  body=$(fetch "$check" "$repo" "$3") || return 0
  shift 4
  json_out "$check" "$repo" problems -r "$@" "$program" <<<"$body" || return 0
  report "$check" "$repo" "$problems"
}

check_actions() {
  check_json settings-actions "$1" "repos/$1/actions/permissions/workflow" \
    '. as $r | {default_workflow_permissions: "read",
       can_approve_pull_request_reviews: false} | to_entries |
     map(select($r[.key] != .value) |
       "\(.key): got \($r[.key] | tojson), want \(.value | tojson)") | join("; ")'
}

# check_alerts REPO: the endpoint answers 204 when on and 404
# "Vulnerability alerts are disabled." when off (a red setting, not an n/a).
check_alerts() {
  local repo=$1 errf err line
  errf=$(mktemp)
  if gh api "repos/$repo/vulnerability-alerts" >/dev/null 2>"$errf"; then
    rm -f "$errf"
    return 0
  fi
  err=$(<"$errf")
  line=$(err_line "$errf")
  rm -f "$errf"
  if [[ $err == *'Vulnerability alerts are disabled.'* ]]; then
    finding red settings-alerts "$repo" "Dependabot alerts are off"
    return 0
  fi
  finding red check-failed "$repo" "settings-alerts: $line"
}

# check_pvr REPO PRIVATE: the endpoint answers a generic 404 for private
# repositories, so those are skipped without a call.
check_pvr() {
  local repo=$1
  if [[ $2 == true ]]; then
    finding skip settings-pvr "$repo" "private repository"
    return 0
  fi
  check_json settings-pvr "$repo" "repos/$repo/private-vulnerability-reporting" \
    'if .enabled == true then "" else "enabled: got \(.enabled | tojson), want true" end'
}

# Problems of a ruleset detail on stdin; $kind is main or tags. Prints them
# joined by "; ".
RULESET_PROBLEMS='
  def want(field; got; want):
    if got == want then empty
    else "\(field): got \(got | tojson), want \(want | tojson)" end;
  . as $r |
  ($r.rules // [] | map(.type)) as $types |
  ($r.conditions.ref_name // {}) as $ref |
  ([
    want("target"; $r.target; (if $kind == "main" then "branch" else "tag" end)),
    want("enforcement"; $r.enforcement; "active"),
    want("bypass_actors"; ($r.bypass_actors // [] | length); 0),
    want("include"; $ref.include; (if $kind == "main" then ["~DEFAULT_BRANCH"] else ["refs/tags/v*"] end)),
    (if $kind == "tags" then want("exclude"; $ref.exclude; ["refs/tags/v*-next", "refs/tags/v*-pr.*"]) else empty end),
    (if $kind == "tags" then want("rules"; $types; ["update"])
     else
       (("deletion", "non_fast_forward") as $t |
        if $types | index($t) then empty else "rule \($t): missing" end),
       (([$r.rules[] | select(.type == "pull_request")] | first) as $pr |
        if $pr == null then "rule pull_request: missing"
        else want("rule pull_request.allowed_merge_methods";
                  ($pr.parameters.allowed_merge_methods // [] | sort); ["rebase", "squash"]) end),
       (([$r.rules[] | select(.type == "required_status_checks")] | first) as $sc |
        if $sc == null then "rule required_status_checks: missing"
        elif ($sc.parameters.required_status_checks // [] | map(.context) | index("pr / check")) then empty
        else "rule required_status_checks: context pr / check missing" end)
     end)
  ] | join("; "))'

# The workflow that must run on pull_request_target (examples/caller/pr.yml).
PR_WORKFLOW=.github/workflows/pr.yml

# Problems of the Actions policies (the policy details, read with -s into one
# array; $wf is the workflow path).
# A policy counts when it is active, allows the event pull_request_target and
# applies to $wf (workflow_path include lists it, or is empty: all workflows).
# Prints "" when one exists and none of them is broader than needed, else the
# problems joined by "; ".
EVENT_POLICY_PROBLEMS='
  def policy_name: "policy \(.name | tojson) (id \(.id))";
  [ .[] | select(.enforcement == "active") |
    select(any(.rules[]?; .type == "restrict_action_events" and
      (.parameters.allowed_events // [] | index("pull_request_target")))) |
    (.conditions.workflow_path.include // []) as $inc |
    select(($inc | length) == 0 or ($inc | index($wf))) |
    . as $p |
    [ (if ($inc | length) == 0 then "applies to all workflows"
       elif ($inc | length) > 1 then "applies to more workflows than \($wf): \($inc - [$wf] | join(", "))"
       else empty end),
      (([.rules[]? | select(.type == "restrict_actions_actors")] | first) as $a |
       if $a == null then "rule restrict_actions_actors: missing"
       elif ($a.parameters.allowed_actors // [] | length) == 0 then "rule restrict_actions_actors: no allowed actors"
       else empty end)
    ] | map("\($p | policy_name): \(.)") ] as $found |
  if ($found | length) == 0 then "no active Actions policy allows pull_request_target for \($wf)"
  else $found | add // [] | join("; ") end'

# check_event_policy REPO PRIVATE: settings-event-policy. Since 2026-12-08
# GitHub blocks pull_request_target in public repositories unless an Actions
# policy allows it; without one pr.yml ends in startup_failure and the
# required check pr / check never reports. The default block does not apply
# to private repositories, so they are skipped without a call (PRIVATE is
# "true"). The actors of the policy differ per repository: only an empty
# list is a problem.
check_event_policy() {
  local repo=$1 check=settings-event-policy body ids id details problems
  if [[ $2 == true ]]; then
    finding skip "$check" "$repo" "private repository"
    return 0
  fi
  body=$(fetch "$check" "$repo" "repos/$repo/actions/policies?per_page=100" --paginate) || return 0
  json_out "$check" "$repo" ids -r '
    if (.policies | type) != "array" then error("no policies") else . end |
    .policies[] | select(.enforcement == "active") | .id' <<<"$body" || return 0
  details=$(mktemp)
  # shellcheck disable=SC2064 # expand now
  trap "rm -f '$details'; trap - RETURN" RETURN
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    body=$(fetch "$check" "$repo" "repos/$repo/actions/policies/$id") || return 0
    printf '%s\n' "$body" >>"$details"
  done <<<"$ids"
  json_out "$check" "$repo" problems -rs --arg wf "$PR_WORKFLOW" \
    "$EVENT_POLICY_PROBLEMS" "$details" || return 0
  report "$check" "$repo" "$problems"
}

# check_rulesets REPO
check_rulesets() {
  local repo=$1 list rc=0 kind check name missing id
  list=$(fetch ruleset-main "$repo" "repos/$repo/rulesets") || rc=$?
  if [[ $rc -eq 2 ]]; then
    finding skip ruleset-tags "$repo" "rulesets not available"
    return 0
  fi
  [[ $rc -eq 0 ]] || return 0
  for kind in main tags; do
    check=ruleset-$kind
    if [[ $kind == main ]]; then
      name=main
      missing="ruleset main missing"
    else
      name="release tags"
      missing="ruleset release tags missing"
    fi
    json_out "$check" "$repo" id -r --arg n "$name" \
      '[.[] | select(.name == $n) | .id] | first // empty' <<<"$list" || continue
    if [[ -z $id ]]; then
      finding red "$check" "$repo" "$missing"
      continue
    fi
    check_json "$check" "$repo" "repos/$repo/rulesets/$id" \
      "$RULESET_PROBLEMS" --arg kind "$kind"
  done
}

main() {
  local repos repo private
  if ! repos=$(jq -r '.[] | select(.central) | [.name, (.private | tostring)] | @tsv' "$INVENTORY" 2>/dev/null); then
    finding red check-failed - "settings checks: cannot parse inventory"
    return 0
  fi
  while IFS=$'\t' read -r repo private; do
    [[ -n $repo ]] || continue
    checked "$repo"
    check_alerts "$repo"
    check_pvr "$repo" "$private"
    check_actions "$repo"
    check_event_policy "$repo" "$private"
    check_rulesets "$repo"
  done <<<"$repos"
}

main
