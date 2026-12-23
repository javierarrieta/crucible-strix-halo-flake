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
#   3  usage or tooling error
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
  local tool
  for tool in curl jq git sed grep awk mktemp timeout; do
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
  local repo_path="${1%%:*}" tag="${1#*:}" token rc=0 digest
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

  digest="$(grep -i '^docker-content-digest:' "$WORK/manifest.headers" \
    | tr -d '\r' | awk '{print $2}' | head -1 || true)"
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
  count="$(printf '%s\n' "$matches" | wc -l)"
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
      if [ "$GHCR_DIGEST" = "$digest" ]; then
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

check_profiles() {
  local name repo rev live listing
  if [ ! -f "$PROFILES" ]; then
    die "missing $PROFILES"
  fi
  jq -e 'type == "object"' "$PROFILES" > /dev/null \
    || die "$PROFILES is not a JSON object"

  # Materialise the listing BEFORE the loop: a process substitution would
  # swallow jq's exit status, so a catalog jq cannot fully read (a non-object
  # entry, a field of the wrong type) would iterate zero rows and --check
  # would report "every pin verified". Any jq failure is a tooling error.
  #
  # The delimiter is \u001f (unit separator), NOT a tab. IFS treats a tab as
  # whitespace, and bash collapses a run of IFS whitespace into a single
  # separator, so an entry missing `repo` renders as `name<TAB><TAB>sha` and
  # the loop binds the SHA into `repo` with an empty revision. That happened to
  # land on the safe UNVERIFIED branch by accident (the empty revision tripped
  # the guard below), but the alignment was luck and the reported fields were
  # wrong. A non-whitespace delimiter preserves empty fields exactly.
  listing="$(jq -r 'to_entries[] | [.key, (.value.repo // ""), (.value.revision // "")] | join("\u001f")' "$PROFILES")" \
    || die "could not read the catalog entries from $PROFILES"

  while IFS=$'\x1f' read -r name repo rev; do
    [ -n "$name" ] || continue
    if [ -z "$repo" ] || [ -z "$rev" ]; then
      echo "  UNVERIFIED: $name has no repo or revision field" >&2
      CHECK_UNVERIFIED=1
      continue
    fi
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
  local ref="$1" name tag full now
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

  ghcr_digest "${IMAGE_REPO}:${tag}"
  if [ -z "$GHCR_DIGEST" ]; then
    die "could not resolve ${IMAGE_REPO}:${tag} -- $GHCR_ERR"
  fi
  full="${IMAGE_REPO}:${tag}@${GHCR_DIGEST}"

  # Rewrite the image option default in place. Nothing else on the line moves.
  # $full is built from the whitelisted ref and the validated digest, so it
  # contains no sed replacement metacharacters (| & \\); repo_re escapes the
  # only metacharacter (.) in the fixed IMAGE_REPO literal.
  sed -i -E "s|^([[:space:]]*default = )\"$(image_repo_re):[^\"]*\";|\1\"${full}\";|" "$MODULE"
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
        shift; break ;;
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
  case "$name" in
    *[!A-Za-z0-9._-]*) die "a profile name may only contain letters, digits and . _ - (got '$name')" ;;
  esac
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
