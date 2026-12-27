# Scheduled Crucible Pin Bump Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add scheduled and manually dispatched PR automation for the Crucible image and only the `nemochonk` weight revision.

**Architecture:** Extend `scripts/bump-crucible.sh` with an `--auto` mode that resolves and patches the two approved pins. Add a GitHub Actions workflow that uses that mode's outputs to commit and open a reviewable PR, while the existing CI workflow validates the PR.

**Tech Stack:** Bash, jq, curl, git, GHCR Registry API, Hugging Face API, GitHub Actions, and the repository's existing Nix/shell test suites.

**Spec:** `docs/superpowers/specs/2026-12-26-scheduled-pin-bump-design.md`

## Global Constraints

- Automated scope is exactly the Crucible image default in `nixos/module.nix` and `.nemochonk.revision` in `nixos/profiles.json`; the other 12 profiles, host overrides, `flake.lock`, and `nixpkgs` are unchanged.
- No automatic merge, image pull, weights download, deploy, or service restart is permitted.
- Do not copy upstream release notes or author names into the PR body; refuse mention-shaped handles before publication.
- Image pins are `ghcr.io/jaedync/crucible-strix-halo:<tag>@sha256:<64 lowercase hex>`; weight pins are 40 lowercase hexadecimal commit SHAs.
- Preserve the existing bounded network settings: `CONNECT_TIMEOUT=10`, `MAX_TIME=45`, and `LS_REMOTE_TIMEOUT=30`.
- Use the existing exit meanings: `0` for a successful no-change or reviewable-change run, `2` when no verified change exists but a required probe failed, and `3` for usage, tooling, catalog, or ambiguous-pin errors.
- The workflow has no `pull_request` trigger; `.github/workflows/ci.yml` remains the PR validation gate, and the bump job runs the same validation before pushing.

## Review Focus

- GHCR returns `latest`, `v0.9.0`, `v0.10.0`, and a prerelease tag: select the highest plain semantic-version tag and ignore the others; pinned by Task 1's `auto selects highest semantic tag` case.
- The image tag is unchanged but its digest moved: mark `image_changed=true` and produce an image PR; pinned by Task 1's `auto moved digest` case.
- Hugging Face fails while the image has a verified change: write only the image, set `weights_probe=failed`, and still produce a reviewable image PR; pinned by Task 1's `auto image change survives weights probe failure` case.
- No artifact changes and Hugging Face fails: leave both files byte-identical and exit `2`; pinned by Task 1's `auto failed probe without change exits 2` case.
- The catalog is malformed or the module has two image defaults: exit `3` before network access or writes; pinned by Task 1's `auto refuses malformed input before network` case.
- An open PR or remote branch already exists for the computed branch: do not push or create a duplicate; pinned by Task 3's workflow guard assertions.

## File Map

- Modify `scripts/bump-crucible.sh`: add GHCR tag discovery, `--auto` comparison/rewrite logic, outputs, usage, and dispatch.
- Modify `tests/test-bump-script.sh`: extend the curl stub and add offline auto-mode and workflow-guard regression cases.
- Create `.github/workflows/bump-crucible.yml`: scheduled/manual PR automation.
- Modify `README.md`: document the new mode, workflow, scope, and human merge boundary; remove the scheduled-bump follow-up.
- Keep `docs/superpowers/specs/2026-12-26-scheduled-pin-bump-design.md` and this plan as the design record.

## Task 1: Add auto-mode fixtures and failing regression tests

**Files:**
- Modify: `tests/test-bump-script.sh`

**Interfaces:**
- Consumes: existing `reset_case`, `set_image_default`, `write_curl_config`, `run_bump`, and assertion helpers.
- Produces: `$WORK/github-output` capture and `assert_output_has`, plus auto-mode cases that later Task 2 must satisfy.

- [ ] **Step 1: Extend the curl stub for GHCR tag listing**

Add these defaults beside the existing stub settings:

```bash
tags_status=200
tags_body='["v0.51.4","v0.55.0","latest"]'
```

Add this case before the existing manifest case in the stub's `case "$url"` statement:

```bash
https://ghcr.io/v2/*/tags/list*)
  if [ "$tags_status" = 200 ]; then
    write_body "{\"tags\":$tags_body}"
  else
    write_body '{}'
  fi
  printf '%s' "$tags_status"
  ;;
```

- [ ] **Step 2: Capture `$GITHUB_OUTPUT` for every script invocation**

Replace `run_bump` with:

```bash
run_bump() {
  : > "$WORK/github-output"
  LAST_OUT="$(GITHUB_OUTPUT="$WORK/github-output" "$TREPO/scripts/bump-crucible.sh" "$@" 2>&1)"
  LAST_RC=$?
}

assert_output_has() { # key expected desc
  if grep -qxF "$1=$2" "$WORK/github-output"; then
    ok "$3"
  else
    fail "$3 (missing $1=$2 in $WORK/github-output)"
  fi
}
```

- [ ] **Step 3: Add a catalog helper and the auto-mode cases**

Add this helper after `set_image_default`:

```bash
set_auto_catalog() { # current nemochonk revision
  jq --arg rev "$1" '.nemochonk.revision = $rev' \
    "$TREPO/nixos/profiles.json" > "$WORK/auto-profiles.json"
  mv "$WORK/auto-profiles.json" "$TREPO/nixos/profiles.json"
  cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
}
```

Add the following cases before the final status check. They deliberately use the real shipped catalog so unrelated entries are checked for preservation.

```bash
# Image-only: latest v0.55.0 has a new digest; nemochonk is unchanged.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\",\"latest\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_rc 0 "auto image-only exits 0"
assert_output_has image_changed true "auto image-only sets image_changed"
assert_output_has weights_changed false "auto image-only leaves weights unchanged"
cp "$WORK/module.before" "$WORK/module.expected"
replace_image_default_in "$WORK/module.expected" "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
assert_files_equal "$WORK/module.expected" "$TREPO/nixos/module.nix" "auto image-only writes only the image pin"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto image-only leaves profiles byte-identical"

# Weights-only: the image is current and nemochonk moves to a new SHA.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 0 "auto weights-only exits 0"
assert_output_has image_changed false "auto weights-only leaves image unchanged"
assert_output_has weights_changed true "auto weights-only sets weights_changed"
assert_json_eq "$TREPO/nixos/profiles.json" '.nemochonk.revision' "$SHA_OTHER" "auto weights-only writes the new SHA"
assert_eq "$(jq -S 'del(.nemochonk.revision)' "$WORK/profiles.before")" \
  "$(jq -S 'del(.nemochonk.revision)' "$TREPO/nixos/profiles.json")" \
  "auto weights-only preserves all other catalog data"

# Combined: both artifacts move and both files are patched.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 0 "auto combined exits 0"
assert_output_has changed true "auto combined sets changed"
assert_json_eq "$TREPO/nixos/profiles.json" '.nemochonk.revision' "$SHA_OTHER" "auto combined writes weights"
assert_eq "$(jq -S 'del(.nemochonk.revision)' "$WORK/profiles.before")" \
  "$(jq -S 'del(.nemochonk.revision)' "$TREPO/nixos/profiles.json")" \
  "auto combined preserves all other catalog data"

# Unchanged: both probes succeed and neither file is rewritten.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 0 "auto unchanged exits 0"
assert_output_has changed false "auto unchanged sets changed false"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto unchanged leaves module byte-identical"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto unchanged leaves profiles byte-identical"

# Moved digest: the tag is the same, but the reviewed bytes changed.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_A}"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_rc 0 "auto moved digest exits 0"
assert_output_has image_changed true "auto moved digest sets image_changed"
assert_output_has image_reason tag-moved "auto moved digest reports tag-moved"

# Partial probe failure: a verified image change still produces a PR payload.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=500"
run_bump --auto
assert_rc 0 "auto image change survives weights probe failure"
assert_output_has weights_probe failed "auto image change reports weights probe failure"
assert_output_has weights_changed false "auto image change does not invent a weights change"

# Image probe failure does not block a verified weights-only change.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_status=500" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 0 "auto weights change survives image probe failure"
assert_output_has image_probe failed "auto weights change reports image probe failure"
assert_output_has weights_changed true "auto weights change survives image probe failure"
assert_json_eq "$TREPO/nixos/profiles.json" '.nemochonk.revision' "$SHA_OTHER" "auto image probe failure still writes weights"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto image probe failure leaves module byte-identical"

# No verified change plus a failed probe is a visible failure, not a no-op.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=500"
run_bump --auto
assert_rc 2 "auto failed probe without change exits 2"
assert_output_has changed false "auto failed probe without change sets changed false"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto failed probe leaves module byte-identical"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto failed probe leaves profiles byte-identical"

# Tag selection ignores latest and prereleases and orders 0.10 after 0.9.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"latest\",\"v0.9.0\",\"v0.10.0\",\"v0.10.0-rc1\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_output_has new_image "${IMAGE_REPO}:v0.10.0@${DIGEST_B}" "auto selects highest semantic tag"

# Manual TARGET selects an exact published tag instead of the newest.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.9.0\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
export TARGET=v0.9.0
run_bump --auto
unset TARGET
assert_rc 0 "auto manual target exits 0"
assert_output_has new_image "${IMAGE_REPO}:v0.9.0@${DIGEST_B}" "auto manual target selects the requested tag"

# Malformed input fails before any registry request.
reset_case
set_image_default "$PIN_A"
printf '%s\n' '{"nemochonk":{"repo":"owner/repo"}}' > "$TREPO/nixos/profiles.json"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
run_bump --auto
assert_rc 3 "auto refuses malformed input before network"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto malformed input leaves catalog untouched"
assert_log_empty "$CURL_LOG" "auto malformed input makes no registry requests"

# Duplicate image defaults are refused before any registry request.
reset_case
set_image_default "$PIN_A"
printf '  default = "ghcr.io/jaedync/crucible-strix-halo:v0.51.4@%s";\n' "$DIGEST_A" \
  >> "$TREPO/nixos/module.nix"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
run_bump --auto
assert_rc 3 "auto refuses duplicate image defaults"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto duplicate defaults leave module untouched"
assert_log_empty "$CURL_LOG" "auto duplicate defaults make no registry requests"
```

- [ ] **Step 4: Run the suite and verify the new tests fail for the missing mode**

Run:

```bash
nix-shell -p coreutils --run 'bash tests/test-bump-script.sh'
```

Expected: existing cases pass and the new cases fail with `unknown mode: --auto` or missing auto outputs. Do not commit a passing implementation in this step.

- [ ] **Step 5: Commit the regression fixtures**

```bash
git add tests/test-bump-script.sh
git commit -m "test: add scheduled Crucible bump coverage"
```

## Task 2: Implement `--auto` resolution, comparison, and rewriting

**Files:**
- Modify: `scripts/bump-crucible.sh`
- Test: `tests/test-bump-script.sh`

**Interfaces:**
- Consumes: `image_default`, `catalog_problems`, `ghcr_digest`, `hf_head_sha`, `is_sha`, `is_image_digest`, `to_lower`, and the existing HTTP scratch directory.
- Produces: `auto_mode` with `$GITHUB_OUTPUT` keys `changed`, `image_changed`, `weights_changed`, `image_probe`, `weights_probe`, `current_image`, `new_image`, `current_weights`, `new_weights`, `image_reason`, `branch`, `pr_title`, and `outcome`.
- Produces: `GHCR_TAG` and `GHCR_TAG_ERR` from the new tag resolver; `TARGET` optionally selects an exact published tag.

- [ ] **Step 1: Add the output helper and GHCR tag resolver**

```bash
auto_out() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
  fi
  printf '%s=%s\n' "$1" "$2"
}
```

Add `sort` and `tail` to `need_tools` because the resolver uses `sort -V` and `tail -n1`, and replace the test tool list with:

```bash
TOOL_LIST="awk cat dirname git grep head jq mktemp mv rm sed sort tail timeout tr wc curl"
```

This ensures the existing missing-tool loop covers the new dependencies. Implement `ghcr_latest_tag` using the existing GHCR token response and an authenticated request to `https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000`. Filter with `grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$'`, sort with `sort -V`, and set `GHCR_TAG` to the last result. If `TARGET` is nonempty, require an exact match in that filtered list; otherwise use the sorted result. Set `GHCR_TAG_ERR` and leave `GHCR_TAG` empty on transport, HTTP, JSON, or empty-list failure. Do not call `ghcr_digest` until the tag is known.

- [ ] **Step 2: Add the auto-mode decision and rewrite helpers**

Add `auto_mode` with this exact decision table:

| Condition | Files rewritten | `changed` | Exit |
|---|---|---|---|
| Both probes OK, neither pin differs | none | `false` | `0` |
| Image differs only | module | `true` | `0` |
| Weights differs only | profiles | `true` | `0` |
| Both differ | both | `true` | `0` |
| One probe failed and the other has a verified difference | only the verified file | `true` | `0` |
| No verified difference and either probe failed | none | `false` | `2` |
| Malformed catalog, ambiguous image default, invalid current pin | none | n/a | `3` |

Parse the current pin before comparing:

```bash
cur_ref="${pinned%%@*}"
cur_tag="${cur_ref##*:}"
cur_digest="${pinned#*@}"
```

Use these comparisons:

```bash
image_changed=false
image_reason=none
if [ "$image_probe" = ok ]; then
  if [ "$cur_tag" != "$GHCR_TAG" ] || \
     [ "$(to_lower "$cur_digest")" != "$(to_lower "$GHCR_DIGEST")" ]; then
    image_changed=true
    if [ "$cur_tag" = "$GHCR_TAG" ]; then image_reason=tag-moved; else image_reason=bump; fi
  fi
fi

weights_changed=false
if [ "$weights_probe" = ok ] && [ "$cur_weights" != "$HF_HEAD_SHA" ]; then
  weights_changed=true
fi
```

Require the current image to contain exactly one valid digest and the current `nemochonk` revision to be a full SHA before any network request. Read `.nemochonk.repo` and `.nemochonk.revision` with `jq`; refuse a missing `nemochonk` entry. Validate the whole catalog with `catalog_problems` before probing, but do not run `check_all`, since that would incorrectly check the other 12 profiles.

For rewriting, use temporary files in the same directories and validate both temporary outputs before installing either one. The module rewrite must replace only the existing image default line. The catalog rewrite must change only `.nemochonk.revision`; assert all other entries and fields with `jq -S` in the tests. If a rewrite or validation fails, remove temporary files and leave the shipped files unchanged.

Compute the aggregate flag before emitting outputs:

```bash
changed=false
if [ "$image_changed" = true ] || [ "$weights_changed" = true ]; then
  changed=true
fi
```

Emit these branch/title rules before returning:

```bash
if [ "$image_changed" = true ] && [ "$weights_changed" = true ]; then
  branch="bump/crucible-${GHCR_TAG}-${GHCR_DIGEST#sha256:}-nemochonk-${HF_HEAD_SHA}"
  pr_title="bump: crucible ${cur_tag} -> ${GHCR_TAG}, nemochonk -> ${HF_HEAD_SHA:0:7}"
elif [ "$image_changed" = true ]; then
  branch="bump/crucible-${GHCR_TAG}-${GHCR_DIGEST#sha256:}"
  pr_title="bump: crucible ${cur_tag} -> ${GHCR_TAG}"
else
  branch="bump/nemochonk-${HF_HEAD_SHA}"
  pr_title="bump: nemochonk -> ${HF_HEAD_SHA:0:7}"
fi
```

When `changed=false`, leave `branch` and `pr_title` empty; do not evaluate the branch rules with an unresolved probe.

Set `current_image="$pinned"`, `current_weights="$cur_weights"`, and, when the respective probe is `ok`, `new_image="${IMAGE_REPO}:${GHCR_TAG}@${GHCR_DIGEST}"` and `new_weights="$HF_HEAD_SHA"`; otherwise leave the corresponding `new_*` value empty.

Set `outcome=bump` for a changed run, `outcome=none` for a verified no-change run, and `outcome=unverified` for the exit-2 case. Set `image_probe` and `weights_probe` to `ok` or `failed`; a failed probe leaves its corresponding `new_*` value empty and never sets its changed flag.

- [ ] **Step 3: Add usage and dispatch**

Add `scripts/bump-crucible.sh --auto` to the usage text and add this exact branch to `main` before `--image`:

```bash
--auto)
  [ $# -eq 0 ] || die "--auto takes no arguments"
  auto_mode
  ;;
```

- [ ] **Step 4: Run the offline suite**

Run:

```bash
nix-shell -p coreutils --run 'bash tests/test-bump-script.sh'
```

Expected: all existing and new cases pass. Also run `bash -n scripts/bump-crucible.sh`; expected: no syntax errors.

- [ ] **Step 5: Commit the implementation**

```bash
git add scripts/bump-crucible.sh tests/test-bump-script.sh
git commit -m "feat: add automatic Crucible pin bump mode"
```

## Task 3: Add the scheduled PR workflow and guard tests

**Files:**
- Create: `.github/workflows/bump-crucible.yml`
- Modify: `tests/test-bump-script.sh`

**Interfaces:**
- Consumes: Task 2's `$GITHUB_OUTPUT` keys and the checked-out `nixos/module.nix` and `nixos/profiles.json`.
- Produces: one branch/PR only when `changed=true`; no PR on a verified no-change run.

- [ ] **Step 1: Create the workflow**

Use this workflow structure, with the schedule `23 5 * * *` and the optional `version` dispatch input passed as `TARGET`:

```yaml
name: Bump Crucible image and nemochonk weights

on:
  schedule:
    - cron: "23 5 * * *"
  workflow_dispatch:
    inputs:
      version:
        description: "Target image tag (default: newest published on GHCR)"
        required: false
        type: string

permissions:
  contents: write
  pull-requests: write

concurrency:
  group: bump-crucible-${{ github.event_name }}

jobs:
  bump:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Resolve and patch pins
        id: bump
        env:
          TARGET: ${{ inputs.version }}
        run: ./scripts/bump-crucible.sh --auto
      - name: Open the bump PR
        if: steps.bump.outputs.changed == 'true'
        env:
          GH_TOKEN: ${{ github.token }}
          BRANCH: ${{ steps.bump.outputs.branch }}
          PR_TITLE: ${{ steps.bump.outputs.pr_title }}
          CURRENT_IMAGE: ${{ steps.bump.outputs.current_image }}
          NEW_IMAGE: ${{ steps.bump.outputs.new_image }}
          CURRENT_WEIGHTS: ${{ steps.bump.outputs.current_weights }}
          NEW_WEIGHTS: ${{ steps.bump.outputs.new_weights }}
          IMAGE_CHANGED: ${{ steps.bump.outputs.image_changed }}
          WEIGHTS_CHANGED: ${{ steps.bump.outputs.weights_changed }}
          IMAGE_PROBE: ${{ steps.bump.outputs.image_probe }}
          WEIGHTS_PROBE: ${{ steps.bump.outputs.weights_probe }}
          BODY_FILE: ${{ runner.temp }}/crucible-bump-body.md
        run: |
          set -euo pipefail
          if gh pr list --repo "$GITHUB_REPOSITORY" --head "$BRANCH" --state open \
               --json number | jq -e 'length > 0' > /dev/null; then
            echo "An open PR for ${BRANCH} already exists; not opening another."
            exit 0
          fi
          if GIT_TERMINAL_PROMPT=0 timeout 30 git ls-remote --exit-code --heads origin "refs/heads/${BRANCH}" >/dev/null 2>&1; then
            echo "Remote branch ${BRANCH} exists without an open PR; refusing to overwrite it."
            exit 0
          fi
          {
            echo "## What moved"
            echo
            echo "| artifact | pinned before | upstream now |"
            echo "|---|---|---|"
            if [ "$IMAGE_CHANGED" = true ]; then
              echo "| image | \`${CURRENT_IMAGE}\` | \`${NEW_IMAGE}\` |"
            else
              echo "| image | \`${CURRENT_IMAGE}\` | *unchanged or unverified* |"
            fi
            if [ "$WEIGHTS_CHANGED" = true ]; then
              echo "| nemochonk | \`${CURRENT_WEIGHTS}\` | \`${NEW_WEIGHTS}\` |"
            else
              echo "| nemochonk | \`${CURRENT_WEIGHTS:-unpinned}\` | *unchanged or unverified* |"
            fi
            if [ "$IMAGE_PROBE" = failed ]; then
              echo
              echo "> Image probe failed; the image was not changed."
            fi
            if [ "$WEIGHTS_PROBE" = failed ]; then
              echo
              echo "> Weights probe failed; nemochonk was not changed."
            fi
            echo
            echo "- [ ] Review the image contract and nemochonk checkpoint compatibility"
            echo "- [ ] Merge manually, then pull/deploy on the target host"
            echo
            echo "No image, weights, deploy, or restart was performed by this automation."
          } > "$BODY_FILE"
          if grep -Eq '(^|[^[:alnum:]_])@[A-Za-z0-9_-]+' "$BODY_FILE"; then
            echo "Refusing to open a PR with mention-shaped handles in its body." >&2
            exit 1
          fi
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git checkout -b "$BRANCH"
          git add nixos/module.nix nixos/profiles.json
          git commit -m "$PR_TITLE"
          git push -u origin "$BRANCH"
          gh pr create --base main --head "$BRANCH" --title "$PR_TITLE" \
            --body-file "$BODY_FILE"
      - name: Record the outcome
        if: always()
        env:
          OUTCOME: ${{ steps.bump.outputs.outcome }}
          CHANGED: ${{ steps.bump.outputs.changed }}
          IMAGE_PROBE: ${{ steps.bump.outputs.image_probe }}
          WEIGHTS_PROBE: ${{ steps.bump.outputs.weights_probe }}
        run: |
          {
            echo "Outcome: ${OUTCOME}"
            echo "Changed: ${CHANGED}"
            echo "Image probe: ${IMAGE_PROBE}"
            echo "Weights probe: ${WEIGHTS_PROBE}"
          } >> "$GITHUB_STEP_SUMMARY"
```

- [ ] **Step 2: Add workflow guard assertions to the existing offline suite**

Append these checks before the final status check:

```bash
workflow="$REPO/.github/workflows/bump-crucible.yml"
grep -qF 'gh pr list --repo "$GITHUB_REPOSITORY" --head "$BRANCH" --state open' "$workflow" \
  && ok "workflow checks for an existing open PR" \
  || fail "workflow checks for an existing open PR"
grep -qF 'timeout 30 git ls-remote --exit-code --heads origin "refs/heads/${BRANCH}"' "$workflow" \
  && ok "workflow refuses to overwrite an existing remote branch" \
  || fail "workflow refuses to overwrite an existing remote branch"
grep -qF "if: steps.bump.outputs.changed == 'true'" "$workflow" \
  && ok "workflow gates PR creation on changed=true" \
  || fail "workflow gates PR creation on changed=true"
grep -qF -- '--body-file "$BODY_FILE"' "$workflow" \
  && ok "workflow uses a structured PR body" \
  || fail "workflow uses a structured PR body"
grep -qF '## What moved' "$workflow" \
  && ok "workflow PR body includes the before/after table" \
  || fail "workflow PR body includes the before/after table"
grep -qF "if grep -Eq '(^|[^[:alnum:]_])@[A-Za-z0-9_-]+' \"\$BODY_FILE\"" "$workflow" \
  && ok "workflow refuses mention-shaped handles" \
  || fail "workflow refuses mention-shaped handles"
if grep -Eq 'CHANGELOG|commit_list|upstream commits' "$workflow"; then
  fail "workflow does not copy upstream release notes or commit prose"
else
  ok "workflow does not copy upstream release notes or commit prose"
fi

mention_re='(^|[^[:alnum:]_])@[A-Za-z0-9_-]+'
if printf '%s\n' 'Thanks @alice for the report' | grep -Eq "$mention_re"; then
  ok "mention guard detects author handles"
else
  fail "mention guard detects author handles"
fi
if printf '%s\n' 'ghcr.io/jaedync/crucible-strix-halo:v0.55.0@sha256:abcdef' | grep -Eq "$mention_re"; then
  fail "mention guard ignores image digest separators"
else
  ok "mention guard ignores image digest separators"
fi
if printf '%s\n' 'email foo@example.com' | grep -Eq "$mention_re"; then
  fail "mention guard ignores email addresses"
else
  ok "mention guard ignores email addresses"
fi
```

- [ ] **Step 3: Validate the workflow and script**

Run:

```bash
git diff --check
bash -n scripts/bump-crucible.sh
nix-shell -p coreutils --run 'bash tests/test-bump-script.sh'
```

Expected: all commands pass. Do not run the workflow with write permissions locally.

- [ ] **Step 4: Commit the workflow**

```bash
git add .github/workflows/bump-crucible.yml tests/test-bump-script.sh
git commit -m "ci: open PRs for Crucible pin updates"
```

## Task 4: Document the automation and remove the follow-up

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Update the bumping section**

Change the section 9 introduction from “Three modes; only two of them write” to “Four modes; three of them write”, then add the following text after the existing `--set-profile` bullet:

```markdown
- **`--auto`** discovers the newest published Crucible image tag and the
  `nemochonk` Hugging Face default-branch revision, then rewrites only pins
  that moved. `.github/workflows/bump-crucible.yml` runs it daily and on manual
  dispatch, and opens a reviewable PR for image-only, weights-only, or combined
  changes. Only `nemochonk` is included; the other profiles remain manual.
  The workflow never merges, pulls, deploys, or restarts anything.
```

- [ ] **Step 2: Remove the scheduled-bump out-of-scope item**

Delete the final `Scheduled bump CI` bullet from section 12 and retain the other follow-up unchanged.

- [ ] **Step 3: Check documentation and commit**

Run:

```bash
git diff --check
git add README.md
git commit -m "docs: document scheduled Crucible pin bumps"
```

## Task 5: Run the complete verification gate

**Files:**
- Verify all files changed by Tasks 1-4.

- [ ] **Step 1: Run the offline bump suite**

```bash
nix-shell -p coreutils --run 'bash tests/test-bump-script.sh'
```

Expected: `bump-script suite: all checks passed`.

- [ ] **Step 2: Run the existing Nix and shell suites**

```bash
nix-shell -p coreutils --run 'bash tests/test-eval-errors.sh'
nix-shell -p coreutils --run 'bash tests/test-profile-catalog.sh'
nix-shell -p coreutils --run 'bash tests/test-unit-invariance.sh'
nix-shell -p coreutils --run 'bash tests/test-pull-script.sh'
nix-shell -p coreutils --run 'bash tests/test-weights-script.sh'
nix-shell -p coreutils --run 'bash tests/test-verify-units.sh'
bash scripts/verify-units.sh
```

Expected: every suite exits `0`; any failure stops the gate and must be fixed before completion.

- [ ] **Step 3: Inspect the final diff and status**

```bash
git diff --check
git status -sb
git diff --stat origin/main HEAD
```

Expected: no whitespace errors, only the approved spec/plan, script, tests, workflow, and README changes are present. Do not push or open a PR without explicit operator confirmation.

## Review follow-up (2026-12-26)

A fresh read-only review of `2221791..5b856d3` found no Critical issues and
three Important issues. The fix pass extracted PR preflight/creation into
`scripts/bump-crucible-pr.sh`, made open-PR, branch-only, clean, API-error, and
mention cases behavioral tests, and made branch-only/API failures nonzero.
The bump job now runs the existing Nix and shell suites plus
`scripts/verify-units.sh` before pushing, so bot-created PRs do not rely on
approval-required `pull_request` automation. Auto mode also preserves catalog
formatting and fails loudly for a manual target whose manifest cannot be
fetched. GHCR `Link` pagination is now implemented and tested, including
manual targets on later pages and later-page failures. The remaining
reviewer-declined questions are recorded with rulings in the execution ledger.
Linux render/build and systemd verification remain required on an
x86_64-linux runner.
