#!/usr/bin/env bash
# Preflight and create a Crucible bump PR without hiding duplicate or API errors.
# Exit codes for `check`: 0 clear, 2 open PR (caller may skip), 1 branch-only
# (caller must fail), 4 check/tooling error. `create` turns an open PR into a
# successful skip, but preserves every other failure.
set -euo pipefail

usage() {
  echo "usage: scripts/bump-crucible-pr.sh check|create" >&2
}

fail() {
  printf 'bump-crucible-pr: %s\n' "$*" >&2
  exit 4
}

need_tools() {
  local tool
  for tool in gh git jq timeout grep; do
    command -v "$tool" >/dev/null 2>&1 || fail "missing required tool: $tool"
  done
}

check() {
  local pr_json rc
  if [ -z "${BRANCH:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
    printf 'bump-crucible-pr: BRANCH and GITHUB_REPOSITORY are required\n' >&2
    return 4
  fi

  if ! pr_json="$(gh pr list --repo "$GITHUB_REPOSITORY" --head "$BRANCH" \
    --state open --json number)"; then
    printf 'bump-crucible-pr: could not list open PRs for %s\n' "$BRANCH" >&2
    return 4
  fi
  if ! printf '%s' "$pr_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    printf 'bump-crucible-pr: gh returned an invalid PR list for %s\n' "$BRANCH" >&2
    return 4
  fi
  if printf '%s' "$pr_json" | jq -e 'length > 0' >/dev/null; then
    printf 'An open PR for %s already exists; not opening another.\n' "$BRANCH"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      printf 'PR step: skipped -- an open PR for %s already exists.\n' "$BRANCH" \
        >> "$GITHUB_STEP_SUMMARY"
    fi
    return 2
  fi

  if GIT_TERMINAL_PROMPT=0 timeout 30 git ls-remote --exit-code --heads origin \
    "refs/heads/${BRANCH}" >/dev/null 2>&1; then
    printf 'bump-crucible-pr: remote branch %s exists without an open PR; refusing to continue\n' \
      "$BRANCH" >&2
    return 1
  else
    rc=$?
    # git ls-remote --exit-code returns 2 when no matching ref exists.
    if [ "$rc" -ne 2 ]; then
      printf 'bump-crucible-pr: could not check remote branch %s (git rc %s)\n' \
        "$BRANCH" "$rc" >&2
      return 4
    fi
  fi
  return 0
}

validate_body() {
  if [ -z "${PR_TITLE:-}" ] || [ -z "${BODY_FILE:-}" ] || [ ! -f "$BODY_FILE" ]; then
    printf 'bump-crucible-pr: PR_TITLE and a readable BODY_FILE are required\n' >&2
    return 4
  fi
  # GitHub treats a bare @handle as a mention. Refuse the body before any
  # registry, git, or PR API call rather than risking a notification.
  if grep -Eq '(^|[^[:alnum:]_])@[A-Za-z0-9_-]+' "$BODY_FILE"; then
    printf 'bump-crucible-pr: refusing a PR body with mention-shaped handles\n' >&2
    return 4
  fi
  return 0
}

create() {
  local rc=0
  validate_body || rc=$?
  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi

  check || rc=$?
  case "$rc" in
    0) ;;
    2) return 0 ;;
    *) return "$rc" ;;
  esac

  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git checkout -b "$BRANCH"
  git add nixos/module.nix nixos/profiles.json
  git commit -m "$PR_TITLE"
  git push -u origin "$BRANCH"
  gh pr create --base main --head "$BRANCH" --title "$PR_TITLE" \
    --body-file "$BODY_FILE"
}

main() {
  need_tools
  case "${1:-}" in
    check)
      [ $# -eq 1 ] || fail "check takes no arguments"
      check
      ;;
    create)
      [ $# -eq 1 ] || fail "create takes no arguments"
      create
      ;;
    *)
      usage
      exit 4
      ;;
  esac
}

main "$@"
