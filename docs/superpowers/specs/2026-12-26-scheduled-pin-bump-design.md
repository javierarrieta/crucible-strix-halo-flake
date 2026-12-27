# Scheduled Crucible pin bump PRs

Date: 2026-12-26
Status: Implemented; x86_64-linux render/build and systemd verification pending

## Context and scope

`crucible-strix-halo-flake` pins a Crucible container image in
`nixos/module.nix` and model-weight revisions in `nixos/profiles.json`.
`../halogen-flash-flake` already has a scheduled workflow that opens reviewable
PRs when its image and weights move. This spec ports that operational pattern
to Crucible without copying its single-weight-pool assumptions.

The automated scope is deliberately limited to:

- the Crucible image default in `nixos/module.nix`;
- the `nemochonk` entry's `revision` in `nixos/profiles.json`.

The other 12 built-in profiles, host-specific overrides, `flake.lock`, and
`nixpkgs` are out of scope. The automation never merges a PR, pulls an image or
weights, deploys, or restarts a service. A human reviews and merges each PR.

## Goals and non-goals

Goals:

- Detect upstream image and `nemochonk` changes independently.
- Open one combined PR when both move, and image-only or weights-only PRs when
  only one moves.
- Make scheduled and manually dispatched runs safe to repeat.
- Keep upstream/network failures visible without inventing pin changes.
- Reuse the existing offline bump-script test style and CI gates.

Non-goals:

- Automatically updating every profile or adding a general profile discovery
  feature.
- Changing the runtime module, weights sync behavior, or deployment process.
- Treating a registry/API outage as proof that a pin is current or stale.

## Architecture

### 1. Extend `scripts/bump-crucible.sh`

Add an `--auto` mode alongside the existing `--check`, `--image`, and
`--set-profile` modes. It will:

1. Read the single image default line from `nixos/module.nix` and the
   `nemochonk` entry from `nixos/profiles.json`.
2. Resolve the newest published Crucible GHCR tag and its manifest digest.
   Consider semantic-version tags (with the upstream `v` prefix used by the
   current pin), ignore non-version tags such as `latest`, and select the
   highest version rather than relying on a mutable `latest` tag.
3. Read the current `nemochonk.repo` from the catalog and resolve that
   Hugging Face repository's default-branch commit SHA through the Hugging
   Face API.
4. Compare image tag/digest and `nemochonk` revision independently. Rewrite
   only the values that changed; preserve every other catalog entry and field.
5. Emit the current/new values, changed flags, probe status, deterministic
   branch name, and PR title through `$GITHUB_OUTPUT` when running in CI.

The mode must refuse malformed catalogs, ambiguous image defaults, invalid
registry responses, and invalid pin shapes rather than partially rewriting a
file. It must not call deployment or container/weights commands.

### 2. Add `.github/workflows/bump-crucible.yml`

The workflow will use the sibling workflow's operational shape:

- a daily schedule at an off-hour UTC time and `workflow_dispatch`;
- optional manual target-tag input for reviewing a specific published image;
- `contents: write` and `pull-requests: write` permissions;
- one concurrency group shared by scheduled and manual runs;
- checkout, automatic pin resolution/patching, pre-push Nix/Linux validation,
  tested duplicate-branch/PR preflight, commit, push, and PR creation only when
  there is a real change;
- a run-summary report of current/new pins and any verification warnings.

The existing `.github/workflows/ci.yml` remains the PR validation gate. The
bump job also runs the same suites before pushing, so a PR created with
`GITHUB_TOKEN` cannot leave the x86_64 Linux gate unrun; later PR edits still
use `ci.yml`. The bump workflow does not trigger on `pull_request`, so
untrusted PR events cannot commit or push.

### 3. PR and branch behavior

The script/workflow will derive a deterministic branch from the target pins,
so repeated runs do not accumulate duplicate branches. Before pushing, the
`scripts/bump-crucible-pr.sh` checks for an existing open PR for that branch
and skips duplicate creation. An API failure fails closed. A remote branch
without an open PR is an error, not a green no-op, so a failed PR creation
cannot silently block later runs. The helper owns commit, push, and PR creation
and refuses mention-shaped bodies before any git or GitHub API call. A PR body
will contain a before/after table for the image and
`nemochonk`, upstream timestamps or digests when available, warnings for any
artifact that could not be verified, and a short human review checklist. It
will not copy upstream release notes or author names, and the workflow will
refuse mention-shaped handles before PR creation.

The PR will touch only `nixos/module.nix` and/or `nixos/profiles.json`, as
appropriate. It will explicitly state that merging is the deployment gate and
that no image, weights, or service was changed by the automation.

## Failure and safety semantics

- Image and weights probes are independent. A failed probe leaves that
  artifact untouched and is reported as unverified; it is never interpreted as
  “no change.”
- If the other artifact has a verified change, a PR for that change may still
  be opened with the failed probe called out in the PR and run summary.
- If no verified change exists and any required probe failed, the run exits
  nonzero so the scheduled failure is visible.
- If both probes succeed and neither artifact changed, the run exits successfully
  without creating a branch or PR.
- Tooling, catalog, or ambiguous-pin errors exit with the script's tooling
  error status and leave the shipped files untouched.
- Duplicate detection happens before commit/push. A branch-only or failed
  duplicate/API check is nonzero and never pushes or creates a PR. No automatic
  merge or deploy path is introduced.
- A manual image target must resolve both its tag and manifest; a failed target
  probe exits with the tooling error status instead of producing a partial PR.
- Auto mode replaces the single old `nemochonk` revision value without asking
  `jq` to reformat the catalog, and verifies that no other JSON value changed.

## Tests and documentation

Extend `tests/test-bump-script.sh` with stubbed GHCR and Hugging Face responses
covering:

- image-only, `nemochonk`-only, and combined changes;
- unchanged pins and a moved image tag/digest;
- selective probe failures and the no-verified-change failure case;
- preservation of unrelated catalog entries and fields;
- deterministic outputs and refusal of malformed/ambiguous inputs;
- formatting-preserving weights updates and behavioral PR-helper cases for an
  open PR, a branch-only state, a clean creation, API failure, and mentions;
- same-origin GHCR `Link` pagination, including manual targets on later pages
  and fail-closed later-page failures.

Run the existing bump-script suite plus the repository's Nix/CI tests after
implementation. Update README sections on bumping and follow-ups to document
the workflow, its scope, and the human merge/deploy boundary; remove the
scheduled-bump item from the out-of-scope list.

## Acceptance criteria

- A scheduled or manually dispatched run checks the Crucible image and only
  `nemochonk` weights.
- A verified image change, weights change, or both produces a reviewable PR;
  unchanged verified pins produce none.
- Failed upstream probes never cause an unverified rewrite and are visible in
  the run/PR.
- Repeated runs do not create duplicate open PRs.
- Only the intended pin files change, and the existing test/CI suites pass.
- No pull, deploy, restart, or automatic merge is performed by the workflow.
