#!/usr/bin/env bash
# Refresh the pins this flake ships: the container image digest in
# nixos/module.nix and the weight revisions in nixos/profiles.json.
#
# halogen's bump-image.sh patches Nix string literals in place; this one also
# edits structured JSON (jq) and verifies pins against the registries, so a
# stale pin is a report rather than a silent rewrite.
#
# Modes:
#   --check                                          verify every pin resolves (read-only)
#   --image <name:tag>                               resolve <tag>'s digest, rewrite module.nix
#   --set-profile <name> --repo <owner/repo> [--rev <ref>]
#                                                     set a catalog entry; a ref is
#                                                     resolved to a commit sha
#
# --set-profile rewrites nixos/profiles.json through `jq --indent 2`, which
# normalizes the layout of the shipped compact catalog; the first write can
# therefore show formatting-only churn in the diff alongside the change.
#
# --check exit codes:
#   0  every pin was verified current
#   1  a pin is stale or unresolvable (the registry answered definitively)
#   2  nothing stale, but at least one pin could not be verified — including
#      a bare (mutable) image tag or a resolvable branch/tag profile revision:
#      each resolves, but neither can be verified current
#   3  usage or tooling error: a utility this script needs is missing, the
#      catalog is malformed, or nixos/module.nix does not hold exactly one image
#      default line. A file this tool cannot read is never classified.
# An unreachable upstream is never reported as STALE: only a definitive answer
# from the registry marks a pin bad. --check writes nothing.
#
# Network calls are bounded (curl --connect-timeout/--max-time, timeout(1)
# around git ls-remote) and GIT_TERMINAL_PROMPT=0 stops a private or renamed
# repository from blocking on a credential prompt.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILES="$REPO/nixos/profiles.json"
MODULE="$REPO/nixos/module.nix"

# The one image this flake pins. --image refuses any other repository: the
# module's image option describes this image and nothing else.
IMAGE_REPO="ghcr.io/jaedync/crucible-strix-halo"
GHCR="https://ghcr.io"
HF_API="https://huggingface.co/api"
HF_GIT="https://huggingface.co"
# Advertise index and manifest media types so a multi-arch tag resolves to its
# index digest rather than to one platform's manifest.
ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json"

CONNECT_TIMEOUT=10
MAX_TIME=45
LS_REMOTE_TIMEOUT=30

EXIT_OK=0
EXIT_STALE=1
EXIT_UNVERIFIED=2
EXIT_ERROR=3

# Scratch for curl bodies and stderr captures.
WORK=""

die() { printf 'bump-crucible: %s\n' "$*" >&2; exit "$EXIT_ERROR"; }

cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; return 0; }
trap cleanup EXIT

work_dir() {
  if [ -z "$WORK" ]; then
    WORK="$(mktemp -d)" || die "could not create a scratch directory"
  fi
}

need_tools() {
  # Every external utility this script uses, including the ones used before any
  # of them can be checked by errexit: dirname resolves REPO at source time,
  # cat prints the usage, tr/head/wc are the digest and default-line pipelines,
  # and mv/rm do the atomic rewrites. A missing one is a tooling error (exit
  # 3) -- never a false "every pin verified", and never an unverified pin that
  # would blame the network for a broken host.
  local tool
  for tool in dirname mktemp cat sed grep awk tr head wc jq curl git timeout mv rm; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
  done
}

# 40 lowercase hex characters: a full commit sha, as opposed to a branch, tag,
# or the mutable revision strings some upstream repositories publish.
is_sha() {
  case "$1" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 40 ]
}

# is_image_digest <digest>: the shape nixos/module.nix reads as a digest pin --
# "sha256:" plus 64 hex digits. Case is deliberately not part of the contract:
# the module accepts uppercase hex and lowercases it before comparing, so an
# uppercase pin is a real pin, not a malformed one. (The registry-side check in
# ghcr_digest stays lowercase-strict: GHCR serves canonical lowercase digests.)
is_image_digest() {
  printf '%s' "$1" | grep -qE '^sha256:[0-9a-fA-F]{64}$'
}

# to_lower <string>: the same text with A-Z mapped to a-z. Used to compare
# digests case-insensitively; tr rather than ${x,,} keeps this working on the
# bash 3.2 that /bin/bash still is on older macOS.
to_lower() {
  printf '%s' "$1" | tr 'A-Z' 'a-z'
}

# --- resolvers ---------------------------------------------------------------
# Each resolver reports through globals and returns 0. Bash runs a command
# substitution in a subshell, so a resolver that echoed its result could not
# also hand an error classification back to its caller.

# http_get <url>: body in $HTTP_BODY, status in $HTTP_STATUS, curl's exit code
# in $CURL_RC.
HTTP_BODY=""
HTTP_STATUS=""
CURL_RC=0

http_get() {
  local rc=0
  work_dir
  HTTP_BODY="$WORK/body"
  : > "$HTTP_BODY"
  : > "$WORK/err"
  HTTP_STATUS="$(curl -sS -o "$HTTP_BODY" -w '%{http_code}' \
    --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
    -- "$1" 2>"$WORK/err")" || rc=$?
  CURL_RC=$rc
  return 0
}

# ghcr_digest <name>:<tag> -> the manifest digest in $GHCR_DIGEST. On failure
# $GHCR_ERR says why and $GHCR_KIND is "definitive" (the registry answered: no
# such tag) or "transport" (no answer could be trusted).
GHCR_DIGEST=""
GHCR_ERR=""
GHCR_KIND="transport"

ghcr_digest() {
  local repo_path="${1%%:*}" tag="${1#*:}" token rc=0 digest header header_rc=0
  GHCR_DIGEST=""
  GHCR_ERR=""
  GHCR_KIND="transport"
  if [ "$tag" = "$1" ] || [ -z "$tag" ]; then
    GHCR_ERR="$1 is not a name:tag reference"
    GHCR_KIND="definitive"
    return 0
  fi
  repo_path="${repo_path#ghcr.io/}"

  http_get "${GHCR}/token?scope=repository:${repo_path}:pull"
  if [ "$CURL_RC" -ne 0 ] || [ "$HTTP_STATUS" != "200" ]; then
    GHCR_ERR="token request for $repo_path failed (http ${HTTP_STATUS:-none}, curl rc $CURL_RC)"
    return 0
  fi
  token="$(jq -r '.token // empty' < "$HTTP_BODY")"
  if [ -z "$token" ]; then
    GHCR_ERR="ghcr returned no token for $repo_path"
    return 0
  fi

  HTTP_STATUS="$(curl -sS -o "$WORK/manifest.json" -D "$WORK/manifest.headers" \
    -w '%{http_code}' \
    -H "Authorization: Bearer $token" -H "Accept: $ACCEPT" \
    --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
    -- "${GHCR}/v2/${repo_path}/manifests/${tag}" 2>"$WORK/err")" || rc=$?
  if [ "$rc" -ne 0 ] || [ "$HTTP_STATUS" != "200" ]; then
    GHCR_ERR="manifest request for $repo_path:$tag failed (http ${HTTP_STATUS:-none}, curl rc $rc)"
    if [ "$HTTP_STATUS" = "404" ]; then
      GHCR_KIND="definitive"
    fi
    return 0
  fi

  # Read the header line before parsing it. The old pipeline's status was
  # head's, so a tr/head/awk that failed looked exactly like a header that was
  # never sent and was reported as an unverified pin -- a network verdict for
  # what is a tooling fault. grep distinguishes the two: no such header (rc 1)
  # is the registry not answering, a failed read or parse is exit 3.
  header="$(grep -i '^docker-content-digest:' "$WORK/manifest.headers")" || header_rc=$?
  case "$header_rc" in
    0) ;;
    1) header="" ;;
    *) die "could not read the manifest digest header for $repo_path:$tag" ;;
  esac
  digest=""
  if [ -n "$header" ]; then
    digest="$(printf '%s\n' "$header" | tr -d '\r' | awk '{print $2}' | head -1)" \
      || die "could not parse the manifest digest header for $repo_path:$tag"
  fi
  if ! printf '%s' "$digest" | grep -qE '^sha256:[0-9a-f]{64}$'; then
    GHCR_ERR="no usable digest header for $repo_path:$tag"
    return 0
  fi
  GHCR_DIGEST="$digest"
  return 0
}

# resolve_ref <owner/repo> <name>: resolve a branch or tag name to a COMMIT
# sha in $RESOLVED_SHA, git's exit code in $LS_REMOTE_RC. An empty
# $RESOLVED_SHA with rc 0 means the repository answered and no such branch or
# tag exists. A branch of that name wins over a tag of the same name. An
# annotated tag's own ref sha is a tag object, not a commit, so the peeled
# `refs/tags/<name>^{}` line is preferred; a lightweight tag has no peeled
# line and already names a commit.
RESOLVED_SHA=""
LS_REMOTE_RC=0

resolve_ref() {
  local repo="$1" name="$2" rc=0 out head_sha tag_sha peeled_sha
  work_dir
  : > "$WORK/ls-remote.err"
  out="$(GIT_TERMINAL_PROMPT=0 timeout "$LS_REMOTE_TIMEOUT" \
    git ls-remote "${HF_GIT}/${repo}" \
      "refs/heads/${name}" "refs/tags/${name}" "refs/tags/${name}^{}" \
      2>"$WORK/ls-remote.err")" || rc=$?
  LS_REMOTE_RC=$rc
  RESOLVED_SHA=""
  if [ "$rc" -eq 0 ]; then
    head_sha="$(printf '%s\n' "$out" | awk -v r="refs/heads/${name}" '$2 == r {print $1; exit}')"
    tag_sha="$(printf '%s\n' "$out" | awk -v r="refs/tags/${name}" '$2 == r {print $1; exit}')"
    peeled_sha="$(printf '%s\n' "$out" | awk -v r="refs/tags/${name}^{}" '$2 == r {print $1; exit}')"
    if [ -n "$head_sha" ]; then
      RESOLVED_SHA="$head_sha"
    elif [ -n "$peeled_sha" ]; then
      RESOLVED_SHA="$peeled_sha"
    else
      RESOLVED_SHA="$tag_sha"
    fi
  fi
  return 0
}

# hf_head_sha <owner/repo>: the sha of the repository's default branch in
# $HF_HEAD_SHA, with the HTTP status and curl code in $HF_HEAD_STATUS/$HF_HEAD_RC.
HF_HEAD_SHA=""
HF_HEAD_STATUS=""
HF_HEAD_RC=0

hf_head_sha() {
  local rc=0
  HF_HEAD_SHA=""
  http_get "${HF_API}/models/$1"
  HF_HEAD_RC=$CURL_RC
  HF_HEAD_STATUS="$HTTP_STATUS"
  if [ "$CURL_RC" -eq 0 ] && [ "$HTTP_STATUS" = "200" ]; then
    HF_HEAD_SHA="$(jq -r '.sha // empty' < "$HTTP_BODY")"
  fi
  return 0
}

# --- nixos/module.nix -------------------------------------------------------
# The image option's default line. --image rewrites it with the same shape
# plus a capture group around the `default = ` prefix.

# image_repo_re: $IMAGE_REPO as a sed ERE fragment. IMAGE_REPO is a fixed
# literal from this script (not operator input); only "." is a metacharacter
# in it, and escaping it keeps the match exact rather than any-char.
image_repo_re() {
  printf '%s' "${IMAGE_REPO//./\\.}"
}

image_default() {
  local matches count repo_re
  repo_re="$(image_repo_re)"
  matches="$(sed -nE "s|^[[:space:]]*default = \"(${repo_re}:[^\"]*)\";\$|\1|p" "$MODULE")"
  if [ -z "$matches" ]; then
    die "no image default line found in nixos/module.nix"
  fi
  # The count is what decides "exactly one pin", so a wc that fails or answers
  # with something that is not a number has to stop the run. An empty $count
  # makes the comparison below a bash error, and an error inside an `if`
  # condition is not fatal under errexit -- the function would fall through and
  # report a pin that was never counted.
  count="$(printf '%s\n' "$matches" | wc -l)" \
    || die "could not count the image default lines in nixos/module.nix"
  count="${count//[[:space:]]/}"
  case "$count" in
    ''|*[!0-9]*)
      die "could not count the image default lines in nixos/module.nix (wc answered '$count')"
      ;;
  esac
  if [ "$count" -ne 1 ]; then
    die "expected exactly one image default line in nixos/module.nix, found $count"
  fi
  printf '%s\n' "$matches"
}

# --- modes ------------------------------------------------------------------
usage() {
  cat <<'USAGE'
usage: scripts/bump-crucible.sh --check
       scripts/bump-crucible.sh --image <name:tag>
       scripts/bump-crucible.sh --set-profile <name> --repo <owner/repo> [--rev <ref>]

  --check             verify that every pin in nixos/module.nix and
                      nixos/profiles.json resolves upstream. Read-only.
                      Exit 0 (all pins current), 1 (a pin is stale or
                      unresolvable), 2 (something could not be verified,
                      including a bare mutable image tag or a resolvable
                      branch/tag profile revision), 3 (usage or tooling
                      error).
  --image <name:tag> resolve <tag>'s manifest digest and rewrite the image
                      option default in nixos/module.nix. Only the crucible
                      image repository is accepted.
  --set-profile       set a catalog entry in nixos/profiles.json. <name> may
                      be positional or --name. An omitted --rev uses the
                      repository's default branch via the Hugging Face API;
                      an explicit branch, tag, or full sha is resolved as
                      such to a commit sha before it is written. An
                      unresolvable revision is refused rather than guessed.
                      Rewrites through jq --indent 2, which normalizes the
                      JSON layout; expect formatting-only churn on first use.
USAGE
}

check_image() {
  local pinned ref digest live rc=0
  # errexit is suspended inside check_all (it runs on the left of ||), so a
  # failing image_default would leave $pinned empty and the bare-tag branch
  # would misclassify it as an unresolvable image pin (exit 1) instead of a
  # tooling error. Propagate the failure as a tooling error (exit 3) instead.
  pinned="$(image_default)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    exit "$rc"
  fi
  case "$pinned" in
    *@sha256:*)
      ref="${pinned%%@*}"
      digest="${pinned#*@}"
      echo "checking image pin: $ref"
      # A pin whose digest is not sha256:<64 hex> is not a digest pin as far as
      # the module is concerned -- module.nix matches that shape and treats
      # anything else as a bare tag -- so there is no digest for the registry to
      # disagree with. Report UNVERIFIED (exit 2) rather than a STALE verdict
      # against a digest the module never used.
      if ! is_image_digest "$digest"; then
        echo "  UNVERIFIED: $pinned -- not a sha256:<64 hex> digest, so the module does not read it as pinned" >&2
        CHECK_UNVERIFIED=1
        return 0
      fi
      ghcr_digest "$ref"
      if [ -z "$GHCR_DIGEST" ]; then
        if [ "$GHCR_KIND" = "definitive" ]; then
          echo "  UNRESOLVABLE: $ref -- $GHCR_ERR" >&2
          CHECK_FAILED=1
        else
          echo "  UNVERIFIED: $ref -- $GHCR_ERR" >&2
          CHECK_UNVERIFIED=1
        fi
        return 0
      fi
      # Compared case-insensitively: the module normalises uppercase hex, so an
      # uppercase-equivalent pin names the very digest the registry serves.
      if [ "$(to_lower "$GHCR_DIGEST")" = "$(to_lower "$digest")" ]; then
        echo "  ok: digest matches ($GHCR_DIGEST)"
      else
        echo "  STALE: module says $digest, registry says $GHCR_DIGEST" >&2
        CHECK_FAILED=1
      fi
      ;;
    *)
      # The module allows a bare tag, but it is mutable: there is no digest
      # pin to compare against, so even a tag that resolves cannot be called
      # verified current. Ask the registry anyway so a missing tag is a
      # definitive UNRESOLVABLE, and report a resolvable one as UNVERIFIED
      # (exit 2) rather than a false ok.
      echo "checking image pin: $pinned"
      ghcr_digest "$pinned"
      if [ -z "$GHCR_DIGEST" ]; then
        if [ "$GHCR_KIND" = "definitive" ]; then
          echo "  UNRESOLVABLE: $pinned -- $GHCR_ERR" >&2
          CHECK_FAILED=1
        else
          echo "  UNVERIFIED: $pinned -- $GHCR_ERR" >&2
          CHECK_UNVERIFIED=1
        fi
      else
        echo "  UNVERIFIED: $pinned resolves to $GHCR_DIGEST, but a bare tag is mutable and not digest-pinned" >&2
        CHECK_UNVERIFIED=1
      fi
      ;;
  esac
  return 0
}

# catalog_problems: one line per way the catalog violates the shape the rest of
# this script assumes. Empty output means the catalog is well formed.
#
# The contract is nixos/module.nix's profiles submodule plus the listing this
# script flattens: a profile name is one safe path component, repo is
# owner/repo, revision is a commit sha or a simple tag, exclude and serveArgs
# are lists of strings, environment is an object of strings. No string -- key
# or value -- may hold a control character: CR or LF would end a listing row
# early, U+001F is the field delimiter itself, and any other C0 character or
# DEL lands verbatim in a path or a container argument.
#
# This runs BEFORE the flattening. A row the read loop cannot bind is
# classified from misaligned fields, so a catalog that cannot be read has to
# fail closed as a tooling error instead of producing a verdict about a pin.
CATALOG_PROBLEM_JQ='
  def safe_str: if type != "string" then false else (explode | all(. >= 32 and . != 127)) end;
  def name_ok: safe_str and (test("^[A-Za-z0-9][A-Za-z0-9._-]*$"));
  def repo_ok: safe_str and (test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"));
  def rev_ok: safe_str and (test("^[A-Za-z0-9][A-Za-z0-9._-]*$"));
  def str_array_ok: if type != "array" then false else all(.[]; safe_str) end;
  def env_ok:
    if type != "object" then false
    else (all(keys_unsorted[]; safe_str) and all(.[]; safe_str)) end;
  if type != "object" then
    ["the catalog is not a JSON object"]
  else
    [ to_entries[]
      | . as $e
      | ($e.value | type) as $vtype
      | (if ($e.key | name_ok) then empty
         else "profile name \($e.key | @json) is not one safe path component" end),
        (if $vtype == "object" then empty
         else "profile \($e.key | @json) is not a JSON object" end),
        (if $vtype != "object" then empty else
          (if ($e.value | has("repo")) | not then "profile \($e.key | @json): repo is missing"
           elif ($e.value.repo | repo_ok) then empty
           else "profile \($e.key | @json): repo must be owner/repo" end),
          (if ($e.value | has("revision")) | not then "profile \($e.key | @json): revision is missing"
           elif ($e.value.revision | rev_ok) then empty
           else "profile \($e.key | @json): revision must be a commit sha or a simple tag" end),
          (if ($e.value | has("label")) | not then empty
           elif ($e.value.label | safe_str) then empty
           else "profile \($e.key | @json): label must be a string" end),
          (if ($e.value | has("exclude")) | not then empty
           elif ($e.value.exclude | str_array_ok) then empty
           else "profile \($e.key | @json): exclude must be a list of strings" end),
          (if ($e.value | has("environment")) | not then empty
           elif ($e.value.environment | env_ok) then empty
           else "profile \($e.key | @json): environment must be an object of strings" end),
          (if ($e.value | has("serveArgs")) | not then empty
           elif ($e.value.serveArgs | str_array_ok) then empty
           else "profile \($e.key | @json): serveArgs must be a list of strings" end)
        end)
    ] | .[]
  end
'

catalog_problems() {
  jq -r "$CATALOG_PROBLEM_JQ" "$PROFILES"
}

check_profiles() {
  local name repo rev live listing problem problems
  if [ ! -f "$PROFILES" ]; then
    die "missing $PROFILES"
  fi
  # One validator owns the shape of the file, including "is this an object at
  # all": a second, narrower check here would answer that case with a message
  # of its own and hide the problems the validator found in the rest of it.
  problems="$(catalog_problems)" || die "could not validate the catalog in $PROFILES"
  if [ -n "$problems" ]; then
    while IFS= read -r problem; do
      [ -n "$problem" ] || continue
      printf 'bump-crucible: %s: %s\n' "$PROFILES" "$problem" >&2
    done <<< "$problems"
    die "$PROFILES is malformed; nothing was classified"
  fi

  # Materialise the listing BEFORE the loop: a process substitution would
  # swallow jq's exit status, so a catalog jq cannot fully read would iterate
  # zero rows and --check would report "every pin verified". Validation above
  # has already refused such a catalog, so any jq failure now is a tooling
  # error rather than a shape to classify.
  #
  # The delimiter is \u001f (unit separator), NOT a tab. IFS treats a tab as
  # whitespace, and bash collapses a run of IFS whitespace into a single
  # separator, so a field-boundary character inside a value would shift every
  # field after it. Validation above rejects every control character, so the
  # delimiter cannot appear inside a field here.
  listing="$(jq -r 'to_entries[] | [.key, .value.repo, .value.revision] | join("\u001f")' "$PROFILES")" \
    || die "could not read the catalog entries from $PROFILES"

  while IFS=$'\x1f' read -r name repo rev; do
    # A catalog with no entries makes `<<<` yield one empty line; there is no
    # row to bind, and an empty name is not a profile the validator would have
    # accepted.
    [ -n "$name" ] || continue
    if is_sha "$rev"; then
      # A sha pin is checked for existence, not for drift: the revision
      # endpoint answers with the commit it resolved, and 404 means that
      # commit is gone. A branch lookup cannot answer that question, which is
      # why sha pins do not go through ls-remote.
      http_get "${HF_API}/models/${repo}/revision/${rev}"
      case "$CURL_RC/$HTTP_STATUS" in
        0/200)
          # A 200 whose body is not a JSON object (a truncated transfer, an
          # intermediary's error page) is a tooling anomaly, not proof the pin
          # is gone: report UNVERIFIED (exit 2), never UNRESOLVABLE (exit 1).
          if ! jq -e 'type == "object"' < "$HTTP_BODY" > /dev/null 2>&1; then
            echo "  UNVERIFIED: $name@$rev -- revision endpoint returned a non-JSON body (http 200)" >&2
            CHECK_UNVERIFIED=1
          else
            live="$(jq -r '.sha // empty' < "$HTTP_BODY")"
            if [ -z "$live" ]; then
              # A JSON object with no .sha -- an empty {} body, or a truncated
              # transfer that still parsed as an object. The endpoint answered
              # nothing about the pin, which is the same tooling anomaly as the
              # non-JSON body above: UNVERIFIED (exit 2), never UNRESOLVABLE
              # (exit 1). Only a DEFINITE different sha means the pin is gone.
              echo "  UNVERIFIED: $name@$rev -- revision endpoint returned no sha (http 200)" >&2
              CHECK_UNVERIFIED=1
            elif ! is_sha "$live"; then
              # A .sha that is not a full lowercase commit sha -- a number, an
              # object, a ref name, uppercase hex, a truncated value -- is not
              # an answer about this pin either: UNVERIFIED (exit 2). Only a
              # DIFFERENT full sha proves the pinned revision is gone.
              echo "  UNVERIFIED: $name@$rev -- revision endpoint returned an unusable sha (${live:0:40})" >&2
              CHECK_UNVERIFIED=1
            elif [ "$live" = "$rev" ]; then
              echo "  ok(sha): $name@$rev still resolves"
            else
              echo "  UNRESOLVABLE: $name is pinned to $rev but $repo resolves that revision to $live" >&2
              CHECK_FAILED=1
            fi
          fi
          ;;
        */404)
          echo "  UNRESOLVABLE: $name@$rev no longer exists in $repo" >&2
          CHECK_FAILED=1
          ;;
        *)
          echo "  UNVERIFIED: $name@$rev -- revision lookup failed (http ${HTTP_STATUS:-none}, curl rc $CURL_RC)" >&2
          CHECK_UNVERIFIED=1
          ;;
      esac
    else
      resolve_ref "$repo" "$rev"
      if [ "$LS_REMOTE_RC" -ne 0 ]; then
        echo "  UNVERIFIED: $name@$rev -- could not list $repo's refs (git rc $LS_REMOTE_RC)" >&2
        CHECK_UNVERIFIED=1
      elif [ -n "$RESOLVED_SHA" ]; then
        # A branch or tag resolves, but it is mutable: like a bare image tag
        # it can be resolved, never verified current, so report UNVERIFIED
        # (exit 2) rather than a false ok.
        echo "  UNVERIFIED: $name@$rev resolves to ${RESOLVED_SHA} -- mutable ref, not a pinned commit sha" >&2
        CHECK_UNVERIFIED=1
      else
        echo "  UNRESOLVABLE: $name is pinned to $rev but $repo has no such branch or tag" >&2
        CHECK_FAILED=1
      fi
    fi
  done <<< "$listing"
  return 0
}

check_all() {
  CHECK_FAILED=0
  CHECK_UNVERIFIED=0
  echo "checking $MODULE"
  check_image
  echo "checking $PROFILES"
  check_profiles
  if [ "$CHECK_FAILED" -ne 0 ]; then
    echo "bump-crucible: the pins above are stale or unresolvable; nothing was written" >&2
    return "$EXIT_STALE"
  fi
  if [ "$CHECK_UNVERIFIED" -ne 0 ]; then
    echo "bump-crucible: some pins could not be verified; nothing was written" >&2
    return "$EXIT_UNVERIFIED"
  fi
  echo "bump-crucible: every pin verified"
  return "$EXIT_OK"
}

image_mode() {
  local ref="$1" name tag full now tmp
  # Whitelist before anything reaches the sed rewrite below: the reference is
  # substituted into a sed program, so only characters that are inert there.
  if [[ ! "$ref" =~ ^[A-Za-z0-9._/:_-]+$ ]]; then
    die "an image reference may only contain letters, digits and . _ - / : (got '$ref')"
  fi
  name="${ref%%:*}"
  tag="${ref#*:}"
  if [ "$tag" = "$ref" ] || [ -z "$tag" ] || [ -z "$name" ]; then
    die "usage: --image <name:tag>, e.g. --image jaedync/crucible-strix-halo:v0.51.4"
  fi
  name="${name#ghcr.io/}"
  if [ "$name" != "${IMAGE_REPO#ghcr.io/}" ]; then
    die "refusing to pin '$ref': this flake only ships ${IMAGE_REPO}"
  fi

  # The exactly-one guard runs BEFORE the rewrite, not after it. `sed` edits
  # every match, so with two default lines the rewrite would land on both and
  # the count check would fire on an already-mangled module.nix: exit 3 with
  # the file it was asked to protect corrupted. Guarding first also means a
  # module this tool cannot repair is reported without a registry round trip.
  image_default > /dev/null

  ghcr_digest "${IMAGE_REPO}:${tag}"
  if [ -z "$GHCR_DIGEST" ]; then
    die "could not resolve ${IMAGE_REPO}:${tag} -- $GHCR_ERR"
  fi
  full="${IMAGE_REPO}:${tag}@${GHCR_DIGEST}"

  # Rewrite through a temp file in the same directory and rename it over the
  # module, so an interrupted or failed rewrite leaves the shipped module.nix
  # exactly as it was instead of a half-edited one. Nothing else on the line
  # moves. $full is built from the whitelisted ref and the validated digest, so
  # it contains no sed replacement metacharacters (| & \\); repo_re escapes the
  # only metacharacter (.) in the fixed IMAGE_REPO literal.
  tmp="${MODULE}.tmp.$$"
  if ! sed -E "s|^([[:space:]]*default = )\"$(image_repo_re):[^\"]*\";|\1\"${full}\";|" "$MODULE" > "$tmp"; then
    rm -f "$tmp"
    die "could not rewrite $MODULE"
  fi
  if ! mv "$tmp" "$MODULE"; then
    rm -f "$tmp"
    die "could not install the rewritten $MODULE"
  fi
  now="$(image_default)"
  if [ "$now" != "$full" ]; then
    die "the rewrite did not land; nixos/module.nix now says '${now}'"
  fi

  echo "module image default is now $full"
  echo "next: re-run the module suites (./tests/test-eval-errors.sh, ./tests/test-unit-invariance.sh);"
  echo "      no test pins the default digest, so they should pass unchanged."
}

set_profile() {
  local name="" repo="" rev="" resolved tmp api_sha
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)
        [ $# -ge 2 ] && [ -n "$2" ] || die "--name needs a value"
        name="$2"; shift 2 ;;
      --repo)
        [ $# -ge 2 ] && [ -n "$2" ] || die "--repo needs a value"
        repo="$2"; shift 2 ;;
      --rev)
        [ $# -ge 2 ] && [ -n "$2" ] || die "--rev needs a value"
        rev="$2"; shift 2 ;;
      --)
        # Nothing after `--` may be dropped on the floor: `-- --rev zzz` would
        # otherwise look like it set the revision while the tool resolved the
        # default branch and wrote a pin the operator never asked for.
        if [ $# -gt 1 ]; then
          die "unexpected argument after --: $2"
        fi
        shift ;;
      -*)
        die "unknown argument $1" ;;
      *)
        if [ -z "$name" ]; then name="$1"; shift
        else die "unexpected argument $1"; fi ;;
    esac
  done
  if [ -z "$name" ] || [ -z "$repo" ]; then
    die "usage: --set-profile <name> --repo <owner/repo> [--rev <ref>]"
  fi
  # The module asserts this exact shape for a profile name, because the name is
  # interpolated into the weights paths and has to be one safe path component.
  # A name it would reject must not reach nixos/profiles.json -- including one
  # that arrives as the VALUE of --name, which the option parser accepts.
  if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    die "a profile name must match [A-Za-z0-9][A-Za-z0-9._-]* (got '$name')"
  fi
  if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    die "--repo must be exactly owner/repo (got '$repo')"
  fi

  if [ ! -f "$PROFILES" ]; then
    die "missing $PROFILES"
  fi
  jq -e 'type == "object"' "$PROFILES" > /dev/null \
    || die "$PROFILES is not a JSON object"

  # Resolve to a commit sha before writing. An unresolvable revision is a
  # refusal: storing a branch name would silently make the pin mutable.
  if is_sha "$rev"; then
    resolved="$rev"
    # A sha the caller already resolved is recorded as given, but a sha the
    # registry definitively does not know about is refused, classified the same
    # way --check classifies it. An unreachable registry only warns: refusing an
    # operator's own pin because a lookup failed is worse than writing it.
    http_get "${HF_API}/models/${repo}/revision/${rev}"
    case "$CURL_RC/$HTTP_STATUS" in
      0/200)
        # The endpoint answered: its .sha must be the revision we were given,
        # matching how --check classifies a mismatch.
        api_sha="$(jq -r '.sha // empty' < "$HTTP_BODY")"
        if [ "$api_sha" != "$rev" ]; then
          die "$repo resolves $rev to ${api_sha:-no sha}; refusing to write a revision the registry does not confirm"
        fi ;;
      */404)
        die "$repo does not contain $rev; refusing to write an unresolvable revision" ;;
      *)
        printf 'bump-crucible: warning: could not verify that %s contains %s (http %s, curl rc %s); writing it as given\n' \
          "$repo" "$rev" "${HTTP_STATUS:-none}" "$CURL_RC" >&2 ;;
    esac
  elif [ -z "$rev" ]; then
    hf_head_sha "$repo"
    resolved="$HF_HEAD_SHA"
    if ! is_sha "$resolved"; then
      die "could not resolve the default branch of $repo to a commit sha (http ${HF_HEAD_STATUS:-none}, curl rc $HF_HEAD_RC)"
    fi
  else
    resolve_ref "$repo" "$rev"
    resolved="$RESOLVED_SHA"
    if [ "$LS_REMOTE_RC" -ne 0 ]; then
      die "could not list $repo's refs to resolve '$rev' (git rc $LS_REMOTE_RC)"
    fi
    if ! is_sha "$resolved"; then
      die "$repo has no branch or tag named '$rev'; refusing to write an unresolvable revision"
    fi
  fi

  tmp="${PROFILES}.tmp.$$"
  if ! jq --indent 2 --arg n "$name" --arg repo "$repo" --arg rev "$resolved" \
    '.[$n] = ((.[$n] // {label: $n, repo: $repo, revision: $rev, exclude: [], environment: {}, serveArgs: []})
      | .repo = $repo | .revision = $rev)' "$PROFILES" > "$tmp"; then
    rm -f "$tmp"
    die "could not rewrite $PROFILES"
  fi
  if ! jq -e 'type == "object"' "$tmp" > /dev/null; then
    rm -f "$tmp"
    die "the rewritten $PROFILES is not a JSON object"
  fi
  mv "$tmp" "$PROFILES"

  if [ -n "$rev" ] && [ "$resolved" != "$rev" ]; then
    echo "resolved $rev -> $resolved"
  fi
  echo "profile $name -> $repo@$resolved"
  echo "nixos/module.nix reads $PROFILES at evaluation time; no rebuild step is needed."
}

main() {
  need_tools
  if [ $# -lt 1 ]; then
    usage >&2
    exit "$EXIT_ERROR"
  fi
  local mode="$1"
  shift
  case "$mode" in
    --check)
      [ $# -eq 0 ] || die "--check takes no arguments"
      check_all || exit $?
      ;;
    --image)
      [ $# -eq 1 ] || die "usage: --image <name:tag>"
      image_mode "$1"
      ;;
    --set-profile)
      set_profile "$@"
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage >&2
      die "unknown mode: $mode"
      ;;
  esac
}

main "$@"
