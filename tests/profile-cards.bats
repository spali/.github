#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
  load helpers/git-repos
  repos_init
  SCRIPT="$BATS_TEST_DIRNAME/../scripts/profile-cards.sh"
  unset GH_TOKEN PROFILE_BRANCH
  export PROFILE_CARDS='[{"card":"stats","options":"a=b","path":"profile/stats.svg"},{"card":"top-langs","options":"","path":"profile/top-langs.svg"}]'
  SRC="$BATS_TEST_TMPDIR/src"
  mkdir -p "$SRC/profile"
  echo '<svg>stats</svg>' >"$SRC/profile/stats.svg"
  echo '<svg>langs</svg>' >"$SRC/profile/top-langs.svg"
  README=$(commit - README.md hello)
  set_ref "$TG" refs/heads/main "$README"
}

# refused CARDS runs check with CARDS and expects exit 1 and an error.
refused() {
  PROFILE_CARDS=$1 run --separate-stderr "$SCRIPT" check
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ $stderr == error:* ]]
}

# card PATH prints a one-card list with PATH.
card() {
  jq -nc --arg p "$1" '[{card: "stats", options: "", path: $p}]'
}

@test "check prints the valid list compact" {
  run --separate-stderr "$SCRIPT" check
  [ "$status" -eq 0 ]
  [ "$output" = "$PROFILE_CARDS" ]
}

@test "check accepts pin, wakatime and gist cards" {
  PROFILE_CARDS='[{"card":"pin","path":"a.svg"},{"card":"wakatime","path":"b.svg"},{"card":"gist","path":"c.svg"}]' \
    run --separate-stderr "$SCRIPT" check
  [ "$status" -eq 0 ]
}

@test "check refuses an empty list" { refused '[]'; }
@test "check refuses a non-array" { refused '{"card":"stats"}'; }
@test "check refuses invalid JSON" { refused 'nope'; }
@test "check refuses an unknown card" { refused '[{"card":"foo","path":"a.svg"}]'; }
@test "check refuses a missing path" { refused '[{"card":"stats"}]'; }
@test "check refuses a path without .svg" { refused "$(card profile/stats.png)"; }
@test "check refuses an absolute path" { refused "$(card /x.svg)"; }
@test "check refuses a .. segment" { refused "$(card profile/../../x.svg)"; }
@test "check refuses a leading .. segment" { refused "$(card ../x.svg)"; }
@test "check refuses a path in .git" { refused "$(card .git/x.svg)"; }
@test "check refuses an empty segment" { refused "$(card profile//x.svg)"; }

@test "check refuses a duplicate path" {
  refused '[{"card":"stats","path":"a.svg"},{"card":"top-langs","path":"a.svg"}]'
}

@test "check without PROFILE_CARDS is a usage error" {
  unset PROFILE_CARDS
  run --separate-stderr "$SCRIPT" check
  [ "$status" -eq 2 ]
}

@test "commit writes all cards in one commit and pushes" {
  run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 0 ]
  head=$(ref "$TG" refs/heads/main)
  [ "$output" = "pushed $head" ]
  [ "$(git -C "$TG" rev-parse "$head^")" = "$README" ]
  [ "$(git -C "$TG" log -1 --format=%s main)" = "chore: update profile cards" ]
  [ "$(git -C "$TG" log -1 --format=%cn main)" = sync ]
  [ "$(git -C "$TG" show main:profile/stats.svg)" = '<svg>stats</svg>' ]
  [ "$(git -C "$TG" show main:profile/top-langs.svg)" = '<svg>langs</svg>' ]
  [ "$(git -C "$TG" show main:README.md)" = hello ]
}

@test "commit without changes pushes nothing" {
  "$SCRIPT" commit "$SRC" >/dev/null
  head=$(ref "$TG" refs/heads/main)
  rm -rf "$WORK" && mkdir "$WORK"
  run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 0 ]
  [ "$output" = unchanged ]
  [ "$(ref "$TG" refs/heads/main)" = "$head" ]
}

@test "commit uses PROFILE_BRANCH" {
  set_ref "$TG" refs/heads/test "$README"
  PROFILE_BRANCH=test run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 0 ]
  [ "$(ref "$TG" refs/heads/main)" = "$README" ]
  [ "$(git -C "$TG" show test:profile/stats.svg)" = '<svg>stats</svg>' ]
}

@test "commit without committer fails before cloning" {
  unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
  run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 1 ]
  [[ $stderr == *GIT_COMMITTER_NAME* ]]
  [ -z "$(ls -A "$WORK")" ]
}

@test "commit authors as the committer" {
  run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 0 ]
  [ "$(git -C "$TG" log -1 --format='%an <%ae>' main)" = 'sync <sync@example.com>' ]
}

@test "commit fails on a missing card file and pushes nothing" {
  rm "$SRC/profile/top-langs.svg"
  run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 1 ]
  [[ $stderr == *profile/top-langs.svg* ]]
  [ "$(ref "$TG" refs/heads/main)" = "$README" ]
}

@test "commit refuses an invalid list before cloning" {
  PROFILE_CARDS='[]' run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$WORK")" ]
}

@test "commit fails when the target moved ahead" {
  other=$(commit "$README" other.txt x)
  # a race: the pre-push hook moves the target before the push lands
  mkdir -p "$BATS_TEST_TMPDIR/hooks"
  printf '#!/bin/sh\nunset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_COUNT\ngit -C %q push -q -f %q %s:refs/heads/main\n' "$SCRATCH" "$TG" "$other" >"$BATS_TEST_TMPDIR/hooks/pre-push"
  chmod +x "$BATS_TEST_TMPDIR/hooks/pre-push"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$BATS_TEST_TMPDIR/hooks" \
    run --separate-stderr "$SCRIPT" commit "$SRC"
  [ "$status" -eq 1 ]
  [ "$(ref "$TG" refs/heads/main)" = "$other" ]
}

@test "commit without SRC_DIR is a usage error" {
  run --separate-stderr "$SCRIPT" commit
  [ "$status" -eq 2 ]
}

# wf QUERY runs yq QUERY on the reusable workflow.
wf() {
  yq -r "$1" "$BATS_TEST_DIRNAME/../.github/workflows/profile-cards.yml"
}

@test "workflow checks the card list before rendering" {
  run wf '.jobs.card.steps[].id // ""'
  [ "$status" -eq 0 ]
  [[ $output == *$'check\n'*render* ]]
  [ "$(wf '.jobs.card.steps[] | select(.id == "check") | .env.PROFILE_CARDS')" = '${{ inputs.cards }}' ]
  [ "$(wf '.jobs.card.strategy.matrix.include')" = '${{ fromJSON(inputs.cards) }}' ]
}

@test "workflow fails the card job on a data error" {
  [ "$(wf '.jobs.card.steps[] | select(.id == "render") | .with.fail_on_error')" = true ]
  [ "$(wf '.jobs.card.steps[] | select(.id == "render") | .with.token')" = '${{ secrets.token }}' ]
  # pinned by sha with its version, any version (Renovate updates it)
  [[ $(wf '.jobs.card.steps[] | select(.id == "render") | .uses') =~ ^stats-organization/github-readme-stats-action@[0-9a-f]{40}$ ]]
  grep -qE 'uses: stats-organization/github-readme-stats-action@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' \
    "$BATS_TEST_DIRNAME/../.github/workflows/profile-cards.yml"
}

@test "workflow commits only after all cards succeeded" {
  [ "$(wf '.jobs.commit.needs')" = card ]
  [ "$(wf '.jobs.commit.if // ""')" = "" ]
}

@test "workflow commits as the app bot with its user id" {
  run wf '.jobs.commit.steps[] | select(.id == "committer") | .run'
  [[ $output == *'users/${APP_SLUG}[bot]'* ]]
  [[ $output == *'+${APP_SLUG}[bot]@users.noreply.github.com'* ]]
  [ "$(wf '.jobs.commit.steps[] | select(.id == "commit") | .env.GIT_COMMITTER_EMAIL')" = '${{ steps.committer.outputs.email }}' ]
}

@test "workflow scopes the app token to the profile repository" {
  run wf '.jobs.commit.steps[] | select(.id == "app-token") | .with | keys | .[]'
  [ "$output" = $'client-id\nprivate-key\nowner\nrepositories\npermission-contents\npermission-metadata' ]
  [ "$(wf '.jobs.commit.steps[] | select(.id == "app-token") | .with.permission-contents')" = write ]
  [ "$(wf '.jobs.commit.steps[] | select(.id == "app-token") | .with.permission-metadata')" = read ]
  [ "$(wf '.jobs.commit.steps[] | select(.id == "app-token") | .with.repositories')" = '${{ steps.target.outputs.name }}' ]
}

@test "workflow keeps tokens out of checkouts and run lines" {
  run wf '[.jobs[].steps[] | select(.uses // "" | test("^actions/checkout@")) | .with.persist-credentials] | unique | .[]'
  [ "$output" = false ]
  ! grep -E 'run:.*\$\{\{' "$BATS_TEST_DIRNAME/../.github/workflows/profile-cards.yml"
  [ "$(wf '.permissions.contents')" = read ]
}

@test "check reports the first of several problems" {
  many=$(jq -nc '[range(2000) | {card: "foo", path: "../x\(.).svg"}]')
  PROFILE_CARDS=$many run --separate-stderr "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ $stderr == 'error: unknown card: "foo"' ]]
}

@test "check refuses a non-object entry" {
  refused '["stats"]'
  [[ $stderr == *'unknown card: "stats"'* ]]
}
