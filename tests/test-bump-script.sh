#!/usr/bin/env bash
#
# Offline regression tests for scripts/bump-crucible.sh. Runs against a temp
# copy of the repo pieces with stub curl and git on PATH; no network, root,
# or GPU is needed. The real jq/sed/awk/grep/mktemp/timeout are used.
#
# The cases pin the bump tool's review fixes as behavior:
#   - --check classifies digest pins (ok/stale/unverified), bare mutable tags
#     (UNVERIFIED exit 2) and missing tags (UNRESOLVABLE exit 1);
#   - --check profile sha pins use the HF revision endpoint and classify a
#     mismatch or 404 as unresolvable (exit 1); a ref pin resolves to a commit
#     sha but is reported UNVERIFIED (exit 2) as a mutable ref, while a missing
#     ref is UNRESOLVABLE (exit 1) and a git failure is UNVERIFIED (exit 2);
#   - --set-profile resolves annotated tags to the peeled commit (never the
#     tag object), prefers a branch over a same-named tag, resolves
#     lightweight tags, resolves an explicit --rev main through ls-remote
#     rather than the default-branch API, uses the default-branch API only
#     when --rev is omitted, and refuses an empty --rev without writing;
#   - --image rewrites only the image default line in nixos/module.nix,
#     validates the digest from the manifest header, and refuses other repos;
#   - --auto covers independent probes, moved digests, malformed catalogs,
#     semantic tag selection, formatting preservation, failed TARGETs,
#     pagination guards (repeat/unsafe/invalid/ambiguous links, page ceiling),
#     invalid current pin shapes, and the rollback/ambiguity rewrite guards;
#   - the PR helper behaviorally covers open PRs, branch-only state, clean
#     creation, API and branch-check failures, invalid PR-list shapes, the
#     check subcommand's exit codes, and mention-shaped body rejection.
#
# Tests must fail if those bugs are reintroduced. Output is readable; the
# suite exits non-zero if any check fails.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO="$PWD"

status=0
ok() { echo "ok: $*"; }
fail() { echo "NOT OK: $*"; status=1; }

for tool in jq sed awk grep mktemp timeout; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "FAIL: missing required tool: $tool"
    exit 1
  }
done

# Resolved before PATH is narrowed to the stub directory below, so the
# broken-tool stubs can still hand back to the real utility when a case does
# not ask them to misbehave.
REAL_WC="$(command -v wc)"
REAL_HEAD="$(command -v head)"

WORK="$(mktemp -d)" || { echo "FAIL: could not create scratch dir"; exit 1; }
trap 'rm -rf "$WORK"' EXIT
export TEST_WORK="$WORK"

STUB="$WORK/stub"
TREPO="$WORK/repo"
CURL_LOG="$WORK/curl.log"
CURL_URL_LOG="$WORK/curl-url.log"
GIT_LOG="$WORK/git.log"
CONFIG="$WORK/curl-config"
GIT_FIXTURE="$WORK/git-fixture"
mkdir -p "$STUB" "$TREPO"

# A stub on PATH must be the whole network surface: curl and git only log and
# answer from fixture files under $TEST_WORK. Everything else is real.
cat > "$STUB/curl" <<'STUB'
#!/usr/bin/env bash
set -u
W="${TEST_WORK:?}"
printf '%s\n' "$*" >> "$W/curl.log"

token_status=200
manifest_status=200
manifest_digest=""
models_status=200
models_sha=""
tags_status=200
tags_body='["v0.51.4","v0.55.0","latest"]'
tags_link=""
tags_always_next=0
tags_page2_status=200
tags_page2_body='[]'
revision_status=200
revision_sha=""
revision_body_raw=""
transport_fail=0
token="stub-token"
# shellcheck disable=SC1090
[ -f "$W/curl-config" ] && . "$W/curl-config"

out=""
headers=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="${2:-}"; shift 2 ;;
    -D) headers="${2:-}"; shift 2 ;;
    -w|-H|--connect-timeout|--max-time) shift 2 ;;
    --) shift; url="${1:-}"; [ $# -gt 0 ] && shift ;;
    -sS) shift ;;
    --*) shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
[ -n "$url" ] || { echo "stub curl: no URL" >&2; exit 2; }
printf '%s\n' "$url" >> "$W/curl-url.log"
[ -n "$headers" ] && : > "$headers"

if [ "$transport_fail" = 1 ]; then
  exit 7
fi

write_body() {
  if [ -n "$out" ] && [ "$out" != /dev/stdout ]; then
    printf '%s' "$1" > "$out"
  else
    printf '%s' "$1"
  fi
}
write_headers() {
  [ -n "$headers" ] || return 0
  printf '%s\n' "$1" > "$headers"
}

case "$url" in
  https://ghcr.io/token\?*)
    if [ "$token_status" = 200 ]; then
      write_body "{\"token\":\"$token\"}"
    else
      write_body '{}'
    fi
    printf '%s' "$token_status"
    ;;
  https://ghcr.io/v2/*/tags/list*)
    case "$url" in
      *"last="*)
        if [ "$tags_page2_status" = 200 ]; then
          write_body "{\"tags\":$tags_page2_body}"
          if [ "$tags_always_next" = 1 ]; then
            last="${url##*last=}"
            last="${last%%&*}"
            write_headers "Link: <https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=${last}.x>; rel=\"next\""
          fi
        else
          write_body '{}'
        fi
        printf '%s' "$tags_page2_status"
        ;;
      *)
        if [ "$tags_status" = 200 ]; then
          write_body "{\"tags\":$tags_body}"
          [ -n "$tags_link" ] && write_headers "Link: $tags_link"
        else
          write_body '{}'
        fi
        printf '%s' "$tags_status"
        ;;
    esac
    ;;
  https://ghcr.io/v2/*/manifests/*)
    if [ "$manifest_status" = 200 ]; then
      [ -n "$manifest_digest" ] && write_headers "Docker-Content-Digest: $manifest_digest"
      write_body '{}'
    else
      write_body '{}'
    fi
    printf '%s' "$manifest_status"
    ;;
  https://huggingface.co/api/models/*/revision/*)
    if [ "$revision_status" = 200 ]; then
      if [ -n "$revision_body_raw" ]; then
        write_body "$revision_body_raw"
      else
        write_body "{\"sha\":\"$revision_sha\"}"
      fi
    else
      write_body '{}'
    fi
    printf '%s' "$revision_status"
    ;;
  https://huggingface.co/api/models/*)
    if [ "$models_status" = 200 ]; then
      write_body "{\"sha\":\"$models_sha\"}"
    else
      write_body '{}'
    fi
    printf '%s' "$models_status"
    ;;
  *)
    write_body '{}'
    printf '599'
    ;;
esac
STUB

cat > "$STUB/git" <<'STUB'
#!/usr/bin/env bash
set -u
W="${TEST_WORK:?}"
printf '%s\n' "$*" >> "$W/git.log"
if [ "${1:-}" != "ls-remote" ]; then
  echo "stub git: unexpected command: ${1:-}" >&2
  exit 2
fi
shift
if [ $# -lt 1 ]; then
  echo "stub git: ls-remote without repository" >&2
  exit 2
fi
shift # repository URL
[ -f "$W/git-fail" ] && exit 128
fixture="$W/git-fixture"
[ -f "$fixture" ] || exit 0
# Match only explicitly requested patterns: real `git ls-remote <url> ref`
# emits no peeled `refs/tags/<name>^{}` line unless that pattern is requested,
# and the script requests it explicitly.
while IFS=$'\t' read -r sha ref; do
  [ -n "${sha:-}" ] || continue
  for pat in "$@"; do
    if [ "$ref" = "$pat" ]; then
      printf '%s\t%s\n' "$sha" "$ref"
      break
    fi
  done
done < "$fixture"
exit 0
STUB

chmod +x "$STUB/curl" "$STUB/git"
export PATH="$STUB:$PATH"

hexn() { local i; for ((i = 0; i < $2; i++)); do printf '%s' "$1"; done; }
sha40() { hexn "$1" 40; }
sha256() { printf 'sha256:%s' "$(hexn "$1" 64)"; }

IMAGE_REPO="ghcr.io/jaedync/crucible-strix-halo"
DIGEST_A="$(sha256 a)"
DIGEST_B="$(sha256 b)"
NEW_DIGEST="$(sha256 e)"
PIN_A="${IMAGE_REPO}:v0.51.4@${DIGEST_A}"
BARE_TAG="${IMAGE_REPO}:v0.51.4"

SHA_PROF="$(sha40 3)"
SHA_OTHER="$(sha40 4)"
REF_TAG_OBJ="$(sha40 5)"
REF_PEELED="$(sha40 6)"
TAG_OBJ="$(sha40 7)"
PEELED="$(sha40 8)"
COLL_BRANCH="$(sha40 9)"
COLL_TAG="$(sha40 a)"
COLL_PEELED="$(sha40 b)"
LIGHT_COMMIT="$(sha40 c)"
MAIN_BRANCH="$(sha40 d)"
MAIN_TAG="$(sha40 e)"
MAIN_PEELED="$(sha40 f)"
DEFAULT_SHA="$(sha40 1)"
EMPTY_SHA="$(sha40 2)"

reset_case() {
  : > "$CURL_LOG"
  : > "$CURL_URL_LOG"
  : > "$GIT_LOG"
  rm -f "$CONFIG" "$GIT_FIXTURE" "$WORK/git-fail"
  rm -rf "$TREPO"
  mkdir -p "$TREPO/scripts" "$TREPO/nixos"
  cp "$REPO/scripts/bump-crucible.sh" "$TREPO/scripts/bump-crucible.sh"
  chmod +x "$TREPO/scripts/bump-crucible.sh"
  cp "$REPO/nixos/module.nix" "$TREPO/nixos/module.nix"
  cp "$REPO/nixos/profiles.json" "$TREPO/nixos/profiles.json"
}

write_curl_config() {
  : > "$CONFIG"
  local line
  for line in "$@"; do printf '%s\n' "$line" >> "$CONFIG"; done
}

write_git_fixture() {
  : > "$GIT_FIXTURE"
  local pair sha ref
  for pair in "$@"; do
    sha="${pair%% *}"
    ref="${pair#* }"
    printf '%s\t%s\n' "$sha" "$ref" >> "$GIT_FIXTURE"
  done
}

# Rewrite exactly the image option default line in the temp module copy.
# Written portably (temp file + mv) so the suite also runs on BSD sed.
replace_image_default_in() {
  local file="$1" value="$2"
  local tmp="${file}.replace.$$"
  sed -E "s|^([[:space:]]*default = )\"ghcr\\.io/jaedync/crucible-strix-halo:[^\"]*\";\$|\\1\"${value}\";|" \
    "$file" > "$tmp" && mv "$tmp" "$file"
}

set_image_default() {
  replace_image_default_in "$TREPO/nixos/module.nix" "$1"
  if ! grep -qF "default = \"$1\";" "$TREPO/nixos/module.nix"; then
    fail "fixture helper could not set image default to $1"
  fi
}

set_auto_catalog() { # current nemochonk revision
  jq --arg rev "$1" '.nemochonk.revision = $rev' \
    "$TREPO/nixos/profiles.json" > "$WORK/auto-profiles.json"
  mv "$WORK/auto-profiles.json" "$TREPO/nixos/profiles.json"
  cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
}

LAST_OUT=""
LAST_RC=0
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

assert_rc() { # expected desc
  if [ "$LAST_RC" -eq "$1" ]; then
    ok "$2"
  else
    fail "$2 (expected exit $1, got $LAST_RC)"
    printf '%s\n' "$LAST_OUT" | sed 's/^/    /' >&2
  fi
}

assert_out_has() { # needle desc
  if grep -qF -- "$1" <<< "$LAST_OUT"; then
    ok "$2"
  else
    fail "$2 (output missing '$1')"
    printf '%s\n' "$LAST_OUT" | sed 's/^/    /' >&2
  fi
}

assert_out_lacks() { # needle desc
  if grep -qF -- "$1" <<< "$LAST_OUT"; then
    fail "$2 (output unexpectedly contains '$1')"
    printf '%s\n' "$LAST_OUT" | sed 's/^/    /' >&2
  else
    ok "$2"
  fi
}

assert_eq() { # expected actual desc
  if [ "$1" = "$2" ]; then
    ok "$3"
  else
    fail "$3 (expected '$1', got '$2')"
  fi
}

assert_files_equal() { # expected actual desc
  if cmp -s "$1" "$2"; then
    ok "$3"
  else
    fail "$3"
    diff -u "$1" "$2" | sed 's/^/    /' >&2 || true
  fi
}

assert_json_eq() { # file jq_expr expected desc
  local got
  got="$(jq -r "$2" "$1")" || { fail "$4 (jq failed on $2)"; return 0; }
  assert_eq "$3" "$got" "$4"
}

assert_log_has() { # file needle desc
  if [ -f "$1" ] && grep -qF -- "$2" "$1"; then
    ok "$3"
  else
    fail "$3 (missing '$2' in $(basename "$1"))"
  fi
}

assert_log_lacks_line() { # file exact_line desc
  if [ -f "$1" ] && grep -qxF -- "$2" "$1"; then
    fail "$3 (unexpected line '$2' in $(basename "$1"))"
  else
    ok "$3"
  fi
}

assert_log_empty() { # file desc
  if [ -s "$1" ]; then
    fail "$2 ($(basename "$1") has calls)"
    sed -n '1,5p' "$1" | sed 's/^/    /' >&2
  else
    ok "$2"
  fi
}

# ===========================================================================
echo "== --check: image digest pins =="
# ===========================================================================

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$PIN_A"
write_curl_config "manifest_digest=$DIGEST_A"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
run_bump --check
assert_rc 0 "matching digest pin exits 0"
assert_out_has "ok: digest matches" "matching digest pin reports ok"
assert_out_has "every pin verified" "matching digest pin reports all verified"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "--check leaves module.nix untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "--check leaves profiles.json untouched"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$PIN_A"
write_curl_config "manifest_digest=$DIGEST_B"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
run_bump --check
assert_rc 1 "stale digest pin exits 1"
assert_out_has "STALE" "stale digest pin reports STALE"
assert_out_has "nothing was written" "stale digest pin reports nothing written"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "stale digest check writes nothing"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$PIN_A"
write_curl_config "transport_fail=1"
run_bump --check
assert_rc 2 "unreachable registry exits 2"
assert_out_has "UNVERIFIED" "unreachable registry reports UNVERIFIED"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$PIN_A"
write_curl_config "token_status=500" "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 2 "token endpoint HTTP failure exits 2"
assert_out_has "UNVERIFIED" "token endpoint HTTP failure reports UNVERIFIED"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$BARE_TAG"
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 2 "bare mutable tag that resolves exits 2"
assert_out_has "UNVERIFIED" "bare mutable tag reports UNVERIFIED"
assert_out_has "resolves to $DIGEST_A" "bare mutable tag reports the resolved digest"
assert_out_has "mutable" "bare mutable tag reports why it is unverified"
assert_out_lacks "ok: digest matches" "bare mutable tag is never reported ok"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "$BARE_TAG"
write_curl_config "manifest_status=404"
run_bump --check
assert_rc 1 "missing bare tag exits 1"
assert_out_has "UNRESOLVABLE" "missing bare tag reports UNRESOLVABLE"
assert_out_lacks "UNVERIFIED" "missing bare tag is not classified unverified"

# ===========================================================================
echo "== --check: profile pins =="
# ===========================================================================

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"testpack":{"label":"Test Pack","repo":"owner/testpack","revision":"$SHA_PROF","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A" "revision_status=200" "revision_sha=$SHA_PROF"
run_bump --check
assert_rc 0 "matching profile sha pin exits 0"
assert_out_has "ok(sha): testpack@$SHA_PROF still resolves" "matching profile sha pin reports ok(sha)"
assert_log_has "$CURL_URL_LOG" "https://huggingface.co/api/models/owner/testpack/revision/$SHA_PROF" "profile sha pin uses the HF revision endpoint"
assert_log_empty "$GIT_LOG" "profile sha pin does not call git ls-remote"

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"testpack":{"label":"Test Pack","repo":"owner/testpack","revision":"$SHA_PROF","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A" "revision_status=200" "revision_sha=$SHA_OTHER"
run_bump --check
assert_rc 1 "differing profile sha resolution exits 1"
assert_out_has "UNRESOLVABLE: testpack is pinned to $SHA_PROF" "differing profile sha is reported UNRESOLVABLE"

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"testpack":{"label":"Test Pack","repo":"owner/testpack","revision":"$SHA_PROF","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A" "revision_status=404"
run_bump --check
assert_rc 1 "404 profile sha pin exits 1"
assert_out_has "UNRESOLVABLE: testpack@$SHA_PROF no longer exists" "404 profile sha pin is reported UNRESOLVABLE"

# A 200 whose body is not a JSON object (a truncated transfer, an intermediary's
# error page) is a tooling anomaly: UNVERIFIED (exit 2), never UNRESOLVABLE
# (exit 1) — the endpoint did not answer, so nothing is proven stale. The value
# is quoted in the config line because the stub SOURCES it and the body
# contains spaces.
reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"testpack":{"label":"Test Pack","repo":"owner/testpack","revision":"$SHA_PROF","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A" "revision_status=200" 'revision_body_raw="<html><body>502 Bad Gateway</body></html>"'
run_bump --check
assert_rc 2 "non-JSON 200 body exits 2 (UNVERIFIED, not UNRESOLVABLE)"
assert_out_has "UNVERIFIED: testpack@$SHA_PROF -- revision endpoint returned a non-JSON body" "non-JSON 200 body is reported UNVERIFIED"
assert_out_lacks "UNRESOLVABLE" "non-JSON 200 body is not classified unresolvable"

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"refpack":{"label":"Ref Pack","repo":"owner/refpack","revision":"release-tag","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A"
write_git_fixture "$REF_TAG_OBJ refs/tags/release-tag" "$REF_PEELED refs/tags/release-tag^{}"
run_bump --check
assert_rc 2 "resolvable ref pin exits 2 (mutable ref is UNVERIFIED)"
assert_out_has "UNVERIFIED: refpack@release-tag resolves to $REF_PEELED -- mutable ref, not a pinned commit sha" "ref pin peels an annotated tag and reports UNVERIFIED"
assert_out_lacks "ok(ref)" "resolvable ref pin is never reported ok(ref)"
assert_out_lacks "(head " "ref status line no longer says head"

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"refpack":{"label":"Ref Pack","repo":"owner/refpack","revision":"no-such-ref","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 1 "missing ref pin exits 1"
assert_out_has "UNRESOLVABLE: refpack is pinned to no-such-ref" "missing ref pin reports UNRESOLVABLE"

reset_case
set_image_default "$PIN_A"
cat > "$TREPO/nixos/profiles.json" <<EOF
{"refpack":{"label":"Ref Pack","repo":"owner/refpack","revision":"release-tag","exclude":[],"environment":{},"serveArgs":[]}}
EOF
write_curl_config "manifest_digest=$DIGEST_A"
: > "$WORK/git-fail"
run_bump --check
assert_rc 2 "ref pin git failure exits 2"
assert_out_has "UNVERIFIED: refpack@release-tag" "ref pin git failure reports UNVERIFIED"

# ===========================================================================
echo "== --set-profile: ref resolution and catalog preservation =="
# ===========================================================================
# Catalog assertions compare jq -S (semantic) output rather than raw bytes:
# --set-profile rewrites through jq --indent 2, normalizing the shipped
# catalog's compact layout on first write.

reset_case
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
qwen4_other_before="$(jq -S '.qwen4 | del(.repo, .revision)' "$TREPO/nixos/profiles.json")"
others_before="$(jq -S 'del(.qwen4)' "$TREPO/nixos/profiles.json")"
write_git_fixture "$TAG_OBJ refs/tags/v1.2.3" "$PEELED refs/tags/v1.2.3^{}"
run_bump --set-profile qwen4 --repo owner/annotated --rev v1.2.3
assert_rc 0 "annotated tag profile update exits 0"
assert_out_has "resolved v1.2.3 -> $PEELED" "annotated tag reports the peeled commit"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.revision" "$PEELED" "annotated tag writes the peeled commit, not the tag object"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.repo" "owner/annotated" "profile repo is updated"
assert_eq "$qwen4_other_before" "$(jq -S '.qwen4 | del(.repo, .revision)' "$TREPO/nixos/profiles.json")" "profile entry's other fields are preserved"
assert_eq "$others_before" "$(jq -S 'del(.qwen4)' "$TREPO/nixos/profiles.json")" "other catalog entries are preserved"
assert_log_empty "$CURL_LOG" "tag resolution uses ls-remote, not the API"

reset_case
write_git_fixture "$COLL_BRANCH refs/heads/release" "$COLL_TAG refs/tags/release" "$COLL_PEELED refs/tags/release^{}"
run_bump --set-profile qwen4 --repo owner/collision --rev release
assert_rc 0 "branch/tag collision profile update exits 0"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.revision" "$COLL_BRANCH" "branch name collision prefers the branch"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.repo" "owner/collision" "collision update writes the repo"

reset_case
write_git_fixture "$LIGHT_COMMIT refs/tags/v2-light"
run_bump --set-profile qwen4 --repo owner/light --rev v2-light
assert_rc 0 "lightweight tag profile update exits 0"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.revision" "$LIGHT_COMMIT" "lightweight tag resolves to its commit"

reset_case
write_git_fixture "$MAIN_BRANCH refs/heads/main" "$MAIN_TAG refs/tags/main" "$MAIN_PEELED refs/tags/main^{}"
write_curl_config "models_status=500" "models_sha=$MAIN_PEELED"
run_bump --set-profile qwen4 --repo owner/explicit-main --rev main
assert_rc 0 "explicit --rev main exits 0 via ls-remote"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.revision" "$MAIN_BRANCH" "explicit --rev main resolves refs/heads/main, preferring the branch"
assert_log_has "$GIT_LOG" "https://huggingface.co/owner/explicit-main" "explicit --rev main calls git ls-remote for the repo"
assert_log_has "$GIT_LOG" "refs/heads/main" "explicit --rev main requests refs/heads/main"
assert_log_lacks_line "$CURL_URL_LOG" "https://huggingface.co/api/models/owner/explicit-main" "explicit --rev main does not use the default-branch API"

reset_case
write_git_fixture "$MAIN_BRANCH refs/heads/main"
write_curl_config "models_status=200" "models_sha=$DEFAULT_SHA"
run_bump --set-profile qwen4 --repo owner/default
assert_rc 0 "omitted --rev exits 0 via the default-branch API"
assert_json_eq "$TREPO/nixos/profiles.json" ".qwen4.revision" "$DEFAULT_SHA" "omitted --rev writes the default-branch sha"
assert_log_has "$CURL_URL_LOG" "https://huggingface.co/api/models/owner/default" "omitted --rev uses the default-branch API"
assert_log_empty "$GIT_LOG" "omitted --rev does not call git ls-remote"

reset_case
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "models_status=200" "models_sha=$EMPTY_SHA"
run_bump --set-profile qwen4 --repo owner/empty --rev ""
assert_rc 3 'empty --rev "" exits 3'
assert_out_has "--rev needs a value" 'empty --rev "" is refused as a missing value'
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" 'empty --rev "" leaves profiles.json unchanged'
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" 'empty --rev "" leaves module.nix unchanged'
assert_log_empty "$CURL_LOG" 'empty --rev "" makes no curl requests'
assert_log_empty "$GIT_LOG" 'empty --rev "" makes no git calls'

# ===========================================================================
echo "== --image: rewrite and repository validation =="
# ===========================================================================

reset_case
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
write_curl_config "manifest_digest=$NEW_DIGEST"
NEW_REF="${IMAGE_REPO}:v9.9.9"
run_bump --image "$NEW_REF"
assert_rc 0 "--image exits 0 when the manifest digest is resolved"
assert_out_has "module image default is now ${NEW_REF}@${NEW_DIGEST}" "--image reports the new pinned default"
cp "$WORK/module.before" "$WORK/module.expected"
replace_image_default_in "$WORK/module.expected" "${NEW_REF}@${NEW_DIGEST}"
assert_files_equal "$WORK/module.expected" "$TREPO/nixos/module.nix" "--image rewrites only the image default line"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "--image leaves profiles.json unchanged"
assert_log_has "$CURL_URL_LOG" "https://ghcr.io/token?scope=repository:jaedync/crucible-strix-halo:pull" "--image requests a GHCR pull token"
assert_log_has "$CURL_URL_LOG" "https://ghcr.io/v2/jaedync/crucible-strix-halo/manifests/v9.9.9" "--image requests the tag manifest"

reset_case
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
run_bump --image "ghcr.io/other/repo:v1.2.3"
assert_rc 3 "--image rejects an unknown repository with exit 3"
assert_out_has "refusing to pin" "--image says it is refusing the repository"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "rejected --image leaves module.nix unchanged"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "rejected --image leaves profiles.json unchanged"
assert_log_empty "$CURL_LOG" "rejected --image makes no network requests"
assert_log_empty "$GIT_LOG" "rejected --image makes no git calls"

# ===========================================================================
echo "== --check: image digest shape and case =="
# ===========================================================================
# nixos/module.nix reads a digest pin as sha256:<64 hex> and lowercases it, so
# an uppercase-equivalent pin names the very digest the registry serves. A
# case-sensitive compare calls that pin STALE, and a pin whose digest is not
# even that shape has no digest to compare at all: neither may be reported as
# a definitive stale pin. Catches a case-sensitive digest compare (uppercase
# pin -> STALE) and a missing shape check (malformed pin -> STALE against a
# registry the module never asked about).
DIGEST_A_UPPER="sha256:$(hexn A 64)"
DIGEST_B_UPPER="sha256:$(hexn B 64)"
SHA_LETTERS="$(hexn a 20)$(hexn f 20)"
SHA_LETTERS_UPPER="$(printf '%s' "$SHA_LETTERS" | tr 'a-f' 'A-F')"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "${IMAGE_REPO}:v0.51.4@${DIGEST_A_UPPER}"
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 0 "uppercase-equivalent digest pin exits 0"
assert_out_has "ok: digest matches ($DIGEST_A)" "uppercase-equivalent digest pin matches the lowercase registry digest"
assert_out_lacks "STALE" "uppercase-equivalent digest pin is never reported STALE"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "${IMAGE_REPO}:v0.51.4@${DIGEST_B_UPPER}"
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 1 "uppercase but differing digest pin exits 1"
assert_out_has "STALE" "an uppercase digest naming a different digest is still STALE"

# A 40-hex value is a commit sha, not a manifest digest: the module does not
# read it as a digest pin, so there is no digest for the registry to disagree
# with. Same for a digest whose hex is not hex at all.
reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "${IMAGE_REPO}:v0.51.4@sha256:$(sha40 3)"
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 2 "short digest pin exits 2 (UNVERIFIED, not STALE)"
assert_out_has "UNVERIFIED" "short digest pin is reported UNVERIFIED"
assert_out_lacks "STALE" "short digest pin is not reported STALE"

reset_case
printf '{}\n' > "$TREPO/nixos/profiles.json"
set_image_default "${IMAGE_REPO}:v0.51.4@sha256:$(hexn z 64)"
write_curl_config "manifest_digest=$DIGEST_A"
run_bump --check
assert_rc 2 "non-hex digest pin exits 2 (UNVERIFIED, not STALE)"
assert_out_has "UNVERIFIED" "non-hex digest pin is reported UNVERIFIED"
assert_out_lacks "STALE" "non-hex digest pin is not reported STALE"

# A sha the revision endpoint answers with has to be a full lowercase commit
# sha before it can prove the pin gone. A number, an object, a ref name, an
# uppercase sha or a truncated one is not an answer about the pin at all:
# UNVERIFIED (exit 2), never UNRESOLVABLE (exit 1). Catches comparing $live to
# the pin without checking its shape first.
unusable_sha_case() { # <desc> <json body>
  reset_case
  set_image_default "$PIN_A"
  printf '%s\n' "{\"testpack\":{\"label\":\"Test Pack\",\"repo\":\"owner/testpack\",\"revision\":\"$SHA_PROF\",\"exclude\":[],\"environment\":{},\"serveArgs\":[]}}" \
    > "$TREPO/nixos/profiles.json"
  {
    echo "manifest_digest=$DIGEST_A"
    echo "revision_status=200"
    # Single-quoted so the stub, which SOURCES this file, keeps the JSON's
    # double quotes as literal characters.
    printf 'revision_body_raw=%s\n' "'$2'"
  } > "$CONFIG"
  run_bump --check
  assert_rc 2 "$1 exits 2"
  assert_out_has "UNVERIFIED: testpack@$SHA_PROF" "$1 is reported UNVERIFIED"
  assert_out_lacks "UNRESOLVABLE" "$1 is not classified unresolvable"
}

unusable_sha_case "a numeric .sha" '{"sha":12345}'
unusable_sha_case "an object .sha" '{"sha":{"oid":"abc"}}'
unusable_sha_case "a ref-name .sha" '{"sha":"refs/heads/main"}'
unusable_sha_case "an uppercase .sha" "{\"sha\":\"$SHA_LETTERS_UPPER\"}"
unusable_sha_case "a truncated .sha" "{\"sha\":\"${SHA_PROF:0:20}\"}"

# ===========================================================================
echo "== missing and broken external tools =="
# ===========================================================================
# Every external utility the script uses has to be checked before any fallible
# use of it. A tool that is absent must be a tooling error (exit 3): never a
# false "every pin verified" (exit 0) and never an unverified pin (exit 2),
# which would blame the network for a broken host. Each case narrows PATH to a
# directory holding symlinks to every tool except the one under test, so the
# stubbed curl/git remain the only network boundary.
TOOL_LIST="awk cat dirname git grep head jq mktemp mv rm sed sort tail timeout tr wc curl"

path_without() { # <dir> <omitted-tool>
  local dir="$1" omit="$2" tool src
  rm -rf "$dir"
  mkdir -p "$dir" || return 1
  for tool in bash $TOOL_LIST; do
    [ "$tool" = "$omit" ] && continue
    src="$(command -v "$tool")" || {
      echo "path_without: no real $tool on PATH" >&2
      return 1
    }
    ln -s "$src" "$dir/$tool" || return 1
  done
  return 0
}

run_bump_path() { # <dir> args...
  local dir="$1"
  shift
  LAST_OUT="$(PATH="$dir" "$TREPO/scripts/bump-crucible.sh" "$@" 2>&1)"
  LAST_RC=$?
}

reset_case
set_image_default "$PIN_A"
printf '{}\n' > "$TREPO/nixos/profiles.json"
write_curl_config "manifest_digest=$DIGEST_A"

# First prove the narrowed PATH is not itself the failure: the same run with
# every tool present must still verify the pin.
path_without "$WORK/path-full" "__none__" || fail "could not build the full tool PATH"
run_bump_path "$WORK/path-full" --check
assert_rc 0 "the narrowed PATH alone still verifies the pin"

for tool in $TOOL_LIST; do
  reset_case
  set_image_default "$PIN_A"
  printf '{}\n' > "$TREPO/nixos/profiles.json"
  write_curl_config "manifest_digest=$DIGEST_A"
  if ! path_without "$WORK/path-$tool" "$tool"; then
    fail "could not build a PATH without $tool"
    continue
  fi
  run_bump_path "$WORK/path-$tool" --check
  assert_rc 3 "--check with $tool missing from PATH exits 3"
  assert_out_has "missing required tool: $tool" "--check with $tool missing names $tool"
  assert_log_empty "$CURL_LOG" "--check with $tool missing makes no network requests"
done

# A tool that is missing must not leave a half-written catalog behind either.
reset_case
write_curl_config "models_status=200" "models_sha=$DEFAULT_SHA"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
path_without "$WORK/path-nomv" "mv" || fail "could not build a PATH without mv"
run_bump_path "$WORK/path-nomv" --set-profile qwen4 --repo owner/x
assert_rc 3 "--set-profile with mv missing exits 3"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "--set-profile with mv missing leaves profiles.json unchanged"

# broken_tool <name> <real-path>: a stub that is present but misbehaves, so a
# tool that runs and answers nonsense cannot be confused with a tool that had
# nothing to say. $TEST_WORK/broken-<name> makes it fail; $TEST_WORK/
# garbage-<name> makes it print garbage and succeed.
broken_tool() {
  cat > "$STUB/$1" <<STUB
#!/usr/bin/env bash
set -u
W="\${TEST_WORK:?}"
if [ -f "\$W/broken-$1" ]; then exit 1; fi
if [ -f "\$W/garbage-$1" ]; then echo garbage; exit 0; fi
exec "$2" "\$@"
STUB
  chmod +x "$STUB/$1"
}

broken_tool wc "$REAL_WC"
broken_tool head "$REAL_HEAD"

# image_default counts the default lines with wc, and the digest pipeline
# parses the manifest header with head. A wc that fails, a wc that answers with
# something that is not a count, and a head that fails must all stop the run:
# the count is what decides "exactly one pin".
for knob in broken garbage; do
  reset_case
  set_image_default "$PIN_A"
  printf '{}\n' > "$TREPO/nixos/profiles.json"
  write_curl_config "manifest_digest=$DIGEST_A"
  : > "$WORK/$knob-wc"
  run_bump --check
  assert_rc 3 "--check with wc $knob exits 3"
  rm -f "$WORK/$knob-wc"
done

reset_case
set_image_default "$PIN_A"
printf '{}\n' > "$TREPO/nixos/profiles.json"
write_curl_config "manifest_digest=$DIGEST_A"
: > "$WORK/broken-head"
run_bump --check
assert_rc 3 "--check with head failing exits 3"
assert_out_lacks "UNVERIFIED" "a failing head is not reported as an unverified pin"
rm -f "$WORK/broken-head"
rm -f "$STUB/wc" "$STUB/head"

# ===========================================================================
echo "== --set-profile: profile name contract =="
# ===========================================================================
# nixos/module.nix asserts a profile name matches [A-Za-z0-9][A-Za-z0-9._-]*
# because the name is interpolated into the weights paths. A name the module
# would reject must not reach nixos/profiles.json, and the refusal has to happen
# before any resolution or write: no network call, no catalog churn. Catches a
# name check that only looks at the character set (leading '.' or '-' slips
# through) and a `--` that silently drops the arguments after it.

refused_name_case() { # <desc> <args...>
  local desc="$1"
  shift
  reset_case
  cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
  # The revision resolves, so a name that is NOT refused would be written and
  # exit 0: the refusal has to be the reason the run stops.
  write_curl_config "revision_status=200" "revision_sha=$DEFAULT_SHA"
  run_bump --set-profile "$@"
  assert_rc 3 "$desc is refused with exit 3"
  assert_out_has "[A-Za-z0-9][A-Za-z0-9._-]*" "$desc names the profile-name contract"
  assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "$desc leaves profiles.json unchanged"
  assert_log_empty "$CURL_LOG" "$desc makes no curl requests"
  assert_log_empty "$GIT_LOG" "$desc makes no git calls"
}

# A leading '-' is the case that matters most: it reaches the tool as the value
# of --name rather than as an option, so the option parser accepts it.
refused_name_case "--name -bad" --name -bad --repo owner/x --rev "$DEFAULT_SHA"
refused_name_case "--name .hidden" --name .hidden --repo owner/x --rev "$DEFAULT_SHA"
refused_name_case "--name _bad" --name _bad --repo owner/x --rev "$DEFAULT_SHA"
refused_name_case "a positional name with a space" "bad name" --repo owner/x --rev "$DEFAULT_SHA"
refused_name_case "a positional name with a slash" "bad/name" --repo owner/x --rev "$DEFAULT_SHA"

# Arguments after `--` are refused, not dropped: `-- --rev zzz` looks like it
# set the revision while the tool would resolve the default branch instead.
reset_case
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
write_curl_config "revision_status=200" "revision_sha=$DEFAULT_SHA"
run_bump --set-profile qwen4 --repo owner/x -- --rev zzz
assert_rc 3 "arguments after -- are refused with exit 3"
assert_out_has "after --" "the refusal says what was wrong with --"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "arguments after -- leave profiles.json unchanged"
assert_log_empty "$CURL_LOG" "arguments after -- make no curl requests"
assert_log_empty "$GIT_LOG" "arguments after -- make no git calls"

# The strict contract must not over-reject: a name the module accepts is
# written, leading digit included.
reset_case
write_curl_config "revision_status=200" "revision_sha=$DEFAULT_SHA"
run_bump --set-profile 9pack.name-1_2 --repo owner/ok --rev "$DEFAULT_SHA"
assert_rc 0 "a name the module accepts is written"
assert_json_eq "$TREPO/nixos/profiles.json" '.["9pack.name-1_2"].revision' "$DEFAULT_SHA" "the accepted name is the catalog key"

assert_log_lacks() { # file needle desc
  if [ -f "$1" ] && grep -qF -- "$2" "$1"; then
    fail "$3 (unexpected '$2' in $(basename "$1"))"
  else
    ok "$3"
  fi
}

# ===========================================================================
echo "== --check: catalog validation =="
# ===========================================================================
# --check flattens the catalog into a read loop, so a row the loop cannot bind
# gets classified from misaligned fields: an entry with no `repo` renders as
# name<delimiter><delimiter>sha and the sha lands in `repo`, a CR or a LF ends
# the row early, and the U+001F field delimiter splits one field in two. So
# validation runs BEFORE the flattening and fails closed: a malformed catalog
# is a tooling error (exit 3), never a verdict about a pin. Catches a missing
# shape/type check, a missing control-character check, and an empty key that
# the read loop silently skips.
catalog_rejected_case() { # <desc> <json>
  local desc="$1" json="$2"
  reset_case
  set_image_default "$PIN_A"
  printf '%s\n' "$json" > "$TREPO/nixos/profiles.json"
  write_curl_config "manifest_digest=$DIGEST_A"
  cp "$TREPO/nixos/profiles.json" "$WORK/catalog.before"
  run_bump --check
  assert_rc 3 "$desc exits 3"
  assert_out_has "is malformed" "$desc is reported as a malformed catalog"
  assert_files_equal "$WORK/catalog.before" "$TREPO/nixos/profiles.json" "$desc leaves profiles.json untouched"
  assert_log_lacks "$CURL_URL_LOG" "huggingface.co" "$desc makes no registry request"
  assert_log_empty "$GIT_LOG" "$desc makes no git calls"
}

catalog_rejected_case "an empty profile key" '{"":{"repo":"owner/x","revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a newline inside the revision" '{"p":{"repo":"owner/x","revision":"abc\ndef"}}'
catalog_rejected_case "a U+001F inside the repo" '{"p":{"repo":"owner\u001fx","revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a control character inside the label" '{"p":{"label":"a\u0001b","repo":"owner/x","revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a tab inside serveArgs" '{"p":{"repo":"owner/x","revision":"'"$SHA_PROF"'","serveArgs":["a\tx"]}}'
catalog_rejected_case "an exclude of the wrong type" '{"p":{"repo":"owner/x","revision":"'"$SHA_PROF"'","exclude":"nope"}}'
catalog_rejected_case "an environment of the wrong type" '{"p":{"repo":"owner/x","revision":"'"$SHA_PROF"'","environment":[]}}'
catalog_rejected_case "a revision that is a number" '{"p":{"repo":"owner/x","revision":123}}'
catalog_rejected_case "a missing repo field" '{"p":{"revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a profile name that is not one component" '{"bad name":{"repo":"owner/x","revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a repo that is not owner/repo" '{"p":{"repo":"onestring","revision":"'"$SHA_PROF"'"}}'
catalog_rejected_case "a revision that is not one component" '{"p":{"repo":"owner/x","revision":"bad/rev"}}'
catalog_rejected_case "an entry that is not an object" '{"p":"nope"}'
catalog_rejected_case "a catalog that is not an object" '[1,2,3]'

# The shipped catalog is itself well formed, so validation must let --check
# reach the pins. The stub answers 404 for every revision, which is a
# definitive UNRESOLVABLE (exit 1); an exit 3 here would mean the validator
# rejects the file this flake actually ships.
reset_case
set_image_default "$PIN_A"
write_curl_config "manifest_digest=$DIGEST_A" "revision_status=404"
run_bump --check
assert_rc 1 "the shipped catalog passes validation (exit 1, never 3)"
assert_out_lacks "is malformed" "the shipped catalog is not called malformed"
assert_out_has "UNRESOLVABLE" "the shipped catalog is still checked pin by pin"

# ===========================================================================
echo "== --image: duplicate image default lines =="
# ===========================================================================
# The exactly-one guard has to run before the rewrite, not after it. `sed -i`
# edits every match, so with two default lines the rewrite would land on both
# and the count check would fire on an already-mangled module.nix: the tool
# would exit 3 having corrupted the file it was asked to protect. Catches a
# guard that runs after the sed, and an in-place rewrite that leaves a stray
# temp file behind when it fails.
reset_case
write_curl_config "manifest_digest=$NEW_DIGEST"
printf '  default = "ghcr.io/jaedync/crucible-strix-halo:v0.51.4@%s";\n' "$DIGEST_A" \
  >> "$TREPO/nixos/module.nix"
# Snapshot AFTER the duplicate line is added: the file the run must leave
# untouched is the two-line module, not the one-line one.
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
run_bump --image "${IMAGE_REPO}:v9.9.9"
assert_rc 3 "two image default lines exit 3"
assert_out_has "expected exactly one image default line" "two image default lines are refused by the count guard"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "two image default lines leave module.nix byte-identical"
assert_log_empty "$CURL_LOG" "two image default lines are refused before the registry is asked"

stray="$(ls "$TREPO/nixos"/module.nix.tmp.* 2>/dev/null || true)"
if [ -n "$stray" ]; then
  fail "a refused --image leaves a temp file behind ($stray)"
else
  ok "a refused --image leaves no temp file behind"
fi

# ===========================================================================
echo "== --auto: scheduled pin updates =="
# ===========================================================================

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
assert_output_has image_release_url "https://github.com/jaedync/crucible-strix-halo/releases/tag/v0.55.0" "auto image-only emits the Crucible release link"
assert_output_has weights_commit_url "" "auto image-only does not emit an unchanged weights link"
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
assert_output_has image_release_url "" "auto weights-only does not emit an unchanged image link"
assert_output_has weights_commit_url "https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview/tree/${SHA_OTHER}" "auto weights-only emits the pinned NemoChonk commit link"
assert_output_has branch "bump/nemochonk-${SHA_OTHER}" "auto weights-only emits the nemochonk branch"
assert_output_has pr_title "bump: nemochonk -> ${SHA_OTHER:0:7}" "auto weights-only emits the nemochonk PR title"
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
assert_output_has image_release_url "https://github.com/jaedync/crucible-strix-halo/releases/tag/v0.55.0" "auto combined emits the Crucible release link"
assert_output_has weights_commit_url "https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview/tree/${SHA_OTHER}" "auto combined emits the pinned NemoChonk commit link"
assert_output_has branch "bump/crucible-v0.55.0-${DIGEST_B#sha256:}-nemochonk-${SHA_OTHER}" "auto combined emits the combined branch"
assert_output_has pr_title "bump: crucible v0.51.4 -> v0.55.0, nemochonk -> ${SHA_OTHER:0:7}" "auto combined emits the combined PR title"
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
assert_output_has outcome none "auto unchanged reports outcome none"
assert_output_has branch "" "auto unchanged emits an empty branch"
assert_output_has pr_title "" "auto unchanged emits an empty PR title"
assert_output_has image_release_url "" "auto unchanged emits no image release link"
assert_output_has weights_commit_url "" "auto unchanged emits no weights commit link"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto unchanged leaves module byte-identical"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto unchanged leaves profiles byte-identical"

# Moved digest: the tag is the same, but the reviewed bytes changed.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_A}"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_rc 0 "auto moved digest exits 0"
assert_output_has image_changed true "auto moved digest sets image_changed"
assert_output_has image_reason tag-moved "auto moved digest reports tag-moved"
assert_output_has image_release_url "https://github.com/jaedync/crucible-strix-halo/releases/tag/v0.55.0" "auto moved digest still emits the release link"
cp "$WORK/module.before" "$WORK/module.expected"
replace_image_default_in "$WORK/module.expected" "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
assert_files_equal "$WORK/module.expected" "$TREPO/nixos/module.nix" "auto moved digest writes the new digest"

# Partial probe failure: a verified image change still produces a PR payload.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=500"
run_bump --auto
assert_rc 0 "auto image change survives weights probe failure"
assert_output_has weights_probe failed "auto image change reports weights probe failure"
assert_output_has weights_changed false "auto image change does not invent a weights change"
assert_output_has image_release_url "https://github.com/jaedync/crucible-strix-halo/releases/tag/v0.55.0" "auto image change keeps its release link when weights probe fails"
assert_output_has weights_commit_url "" "auto failed weights probe emits no commit link"
cp "$WORK/module.before" "$WORK/module.expected"
replace_image_default_in "$WORK/module.expected" "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
assert_files_equal "$WORK/module.expected" "$TREPO/nixos/module.nix" "auto image change survives weights probe failure writes image"
assert_output_has branch "bump/crucible-v0.55.0-${DIGEST_B#sha256:}" "auto image change emits a branch"
assert_output_has pr_title "bump: crucible v0.51.4 -> v0.55.0" "auto image change emits a PR title"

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
assert_output_has image_release_url "" "auto failed image probe emits no release link"
assert_output_has weights_commit_url "https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview/tree/${SHA_OTHER}" "auto weights change keeps its commit link when image probe fails"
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
assert_output_has outcome unverified "auto failed probe without change reports outcome unverified"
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

# Tag pagination follows next links and selects across every page.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=v0.51.4>; rel=\"next\"'" \
  "tags_page2_body='[\"v0.9.0\",\"v0.52.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_rc 0 "auto paginated tags exits 0"
assert_output_has new_image "${IMAGE_REPO}:v0.52.0@${DIGEST_B}" "auto selects highest semantic tag across pages"
assert_log_has "$CURL_URL_LOG" 'tags/list?n=1000&last=v0.51.4' "auto requests the next GHCR tag page"

# Manual TARGET can resolve a tag that is only present on a later page.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\"]'" \
  "tags_link='</v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=v0.51.4>; rel=\"next\"'" \
  "tags_page2_body='[\"v0.9.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
export TARGET=v0.9.0
run_bump --auto
unset TARGET
assert_rc 0 "auto manual target on a later page exits 0"
assert_output_has new_image "${IMAGE_REPO}:v0.9.0@${DIGEST_B}" "auto manual target resolves across pages"
assert_log_has "$CURL_URL_LOG" 'tags/list?n=1000&last=v0.51.4' "auto manual target requests the next page"

# A failed later page is unverified and cannot produce a speculative rewrite.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=v0.55.0>; rel=\"next\"'" \
  "tags_page2_status=500" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto failed later tag page exits 2 without a verified change"
assert_output_has image_probe failed "auto failed later tag page reports image probe failure"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto failed later tag page leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto failed later tag page leaves profiles untouched"
assert_log_has "$CURL_URL_LOG" 'tags/list?n=1000&last=v0.55.0' "auto failed later tag page requests the next page"

# A repeated next link is refused by the loop guard instead of looping.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000>; rel=\"next\"'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto repeated next link exits 2 without a verified change"
assert_output_has image_probe failed "auto repeated next link reports image probe failure"
assert_out_has "repeated tag pagination link" "auto repeated next link names the loop guard"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto repeated next link leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto repeated next link leaves profiles untouched"

# A next link to a different origin is refused; the bearer token never travels.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='<https://evil.example/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=v0.55.0>; rel=\"next\"'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto unsafe next link exits 2 without a verified change"
assert_output_has image_probe failed "auto unsafe next link reports image probe failure"
assert_out_has "unsafe next link" "auto unsafe next link names the origin guard"
assert_log_lacks "$CURL_URL_LOG" "evil.example" "auto unsafe next link never contacts the other origin"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto unsafe next link leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto unsafe next link leaves profiles untouched"

# A rel="next" that carries no URL is a malformed header, not the last page.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='rel=\"next\"'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto invalid next link exits 2 without a verified change"
assert_output_has image_probe failed "auto invalid next link reports image probe failure"
assert_out_has "invalid next link" "auto invalid next link names the header guard"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto invalid next link leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto invalid next link leaves profiles untouched"

# Two contradictory next links are ambiguous and refused rather than guessed.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=a>; rel=\"next\", <https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=b>; rel=\"next\"'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto ambiguous next links exits 2 without a verified change"
assert_output_has image_probe failed "auto ambiguous next links reports image probe failure"
assert_out_has "ambiguous tag pagination links" "auto ambiguous next links names the ambiguity guard"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto ambiguous next links leave module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto ambiguous next links leave profiles untouched"

# The RFC 8288 unquoted token form (rel=next) is followed, not truncated.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=v0.51.4>; rel=next'" \
  "tags_page2_body='[\"v0.9.0\",\"v0.52.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
run_bump --auto
assert_rc 0 "auto unquoted rel=next exits 0"
assert_output_has new_image "${IMAGE_REPO}:v0.52.0@${DIGEST_B}" "auto follows an unquoted rel=next link"

# Distinct next links cannot loop forever: the page ceiling fails closed.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" \
  "tags_link='<https://ghcr.io/v2/jaedync/crucible-strix-halo/tags/list?n=1000&last=start>; rel=\"next\"'" \
  "tags_always_next=1" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto runaway pagination exits 2 without a verified change"
assert_output_has image_probe failed "auto runaway pagination reports image probe failure"
assert_out_has "exceeded 200 pages" "auto runaway pagination names the page ceiling"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto runaway pagination leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto runaway pagination leaves profiles untouched"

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

# Auto weights updates preserve the catalog's existing formatting.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_PROF"
jq -c . "$TREPO/nixos/profiles.json" > "$WORK/compact-profiles.json"
mv "$WORK/compact-profiles.json" "$TREPO/nixos/profiles.json"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 0 "auto formatting-preservation case completes"
sed "s/$SHA_PROF/$SHA_OTHER/g" "$WORK/profiles.before" > "$WORK/profiles.expected"
assert_files_equal "$WORK/profiles.expected" "$TREPO/nixos/profiles.json" "auto weights update changes only the revision bytes"

# A missing nemochonk entry is a tooling error before any network request.
reset_case
set_image_default "$PIN_A"
jq 'del(.nemochonk)' "$TREPO/nixos/profiles.json" > "$WORK/no-nemochonk.json"
mv "$WORK/no-nemochonk.json" "$TREPO/nixos/profiles.json"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
run_bump --auto
assert_rc 3 "auto refuses a catalog without nemochonk"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto missing nemochonk leaves catalog untouched"
assert_log_empty "$CURL_LOG" "auto missing nemochonk makes no registry requests"

# An invalid tag response is unverified, not a reason to rewrite weights.
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_OTHER"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='not-json'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 2 "auto invalid tag response exits 2 without a verified change"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto invalid tag response leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto invalid tag response leaves profiles untouched"

# An unknown manual target is refused before any pin is written.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_PROF"
export TARGET=v9.9.9
run_bump --auto
unset TARGET
assert_rc 3 "auto unknown manual target exits 3"

# A manual target whose manifest cannot be fetched must also fail loudly.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_status=500" "models_status=200" "models_sha=$SHA_OTHER"
export TARGET=v0.55.0
run_bump --auto
unset TARGET
assert_rc 3 "auto manual target manifest failure exits 3"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto manual target manifest failure leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto manual target manifest failure leaves profiles untouched"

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

# Invalid current pin shapes are tooling errors before any registry request.
reset_case
set_image_default "$BARE_TAG"
run_bump --auto
assert_rc 3 "auto refuses a bare image tag"
assert_out_has "requires a digest-pinned image default" "auto bare tag names the digest-pin requirement"
assert_log_empty "$CURL_LOG" "auto bare tag makes no registry requests"

reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@sha256:$(hexn a 63)"
run_bump --auto
assert_rc 3 "auto refuses a malformed image digest"
assert_out_has "invalid image digest" "auto malformed digest names the digest shape"
assert_log_empty "$CURL_LOG" "auto malformed digest makes no registry requests"

reset_case
set_image_default "${IMAGE_REPO}:bad/tag@${DIGEST_B}"
run_bump --auto
assert_rc 3 "auto refuses an invalid current image tag"
assert_out_has "invalid image reference" "auto invalid image tag names the reference shape"
assert_log_empty "$CURL_LOG" "auto invalid image tag makes no registry requests"

reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "main"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
run_bump --auto
assert_rc 3 "auto refuses a non-SHA nemochonk revision"
assert_out_has "requires nemochonk to be pinned to a full commit sha" "auto non-SHA revision names the sha requirement"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto non-SHA revision leaves catalog untouched"
assert_log_empty "$CURL_LOG" "auto non-SHA revision makes no registry requests"

# The weights rewrite refuses an ambiguous old revision (two occurrences).
reset_case
set_image_default "${IMAGE_REPO}:v0.55.0@${DIGEST_B}"
set_auto_catalog "$SHA_PROF"
jq --arg rev "$SHA_PROF" '.["dup"] = {label:"dup", repo:"owner/dup", revision:$rev}' \
  "$TREPO/nixos/profiles.json" > "$WORK/dup.json"
mv "$WORK/dup.json" "$TREPO/nixos/profiles.json"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
write_curl_config "tags_body='[\"v0.55.0\"]'" "manifest_digest=$DIGEST_B" \
  "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
assert_rc 3 "auto refuses an ambiguous old nemochonk revision"
assert_out_has "expected exactly one old nemochonk revision" "auto ambiguous revision names the ambiguity guard"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto ambiguous revision leaves module untouched"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto ambiguous revision leaves profiles untouched"

# A failed install of the second rewritten file rolls the first back.
reset_case
set_image_default "$PIN_A"
set_auto_catalog "$SHA_PROF"
cp "$TREPO/nixos/module.nix" "$WORK/module.before"
cp "$TREPO/nixos/profiles.json" "$WORK/profiles.before"
REAL_MV="$(command -v mv)"
cat > "$STUB/mv" <<STUB
#!/usr/bin/env bash
set -u
W="\${TEST_WORK:?}"
if [ -f "\$W/mv-fail-profiles" ]; then
  for arg in "\$@"; do
    case "\$arg" in
      */nixos/profiles.json) exit 1 ;;
    esac
  done
fi
exec "$REAL_MV" "\$@"
STUB
chmod +x "$STUB/mv"
: > "$WORK/mv-fail-profiles"
write_curl_config "tags_body='[\"v0.51.4\",\"v0.55.0\"]'" \
  "manifest_digest=$DIGEST_B" "models_status=200" "models_sha=$SHA_OTHER"
run_bump --auto
rm -f "$STUB/mv" "$WORK/mv-fail-profiles"
assert_rc 3 "auto failed second install exits 3"
assert_files_equal "$WORK/module.before" "$TREPO/nixos/module.nix" "auto failed second install rolls back module.nix"
assert_files_equal "$WORK/profiles.before" "$TREPO/nixos/profiles.json" "auto failed second install leaves profiles.json untouched"

# ===========================================================================
echo "== workflow and PR helper guards =="
# ===========================================================================
PR_STUB="$WORK/pr-stub"
mkdir -p "$PR_STUB"
cat > "$PR_STUB/gh" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$TEST_WORK/pr-gh.log"
if [ "${1:-}" = pr ] && [ "${2:-}" = list ]; then
  [ -f "$TEST_WORK/pr-gh-fail" ] && exit 1
  if [ -f "$TEST_WORK/pr-gh-nonarray" ]; then
    printf '{"number":1}\n'
  elif [ -f "$TEST_WORK/pr-open-pr" ]; then
    printf '[{"number":1}]\n'
  else
    printf '[]\n'
  fi
  exit 0
fi
if [ "${1:-}" = pr ] && [ "${2:-}" = create ]; then
  [ -f "$TEST_WORK/pr-create-fail" ] && exit 1
  printf 'created\n'
  exit 0
fi
exit 2
STUB
cat > "$PR_STUB/git" <<'STUB'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$TEST_WORK/pr-git.log"
if [ "${1:-}" = ls-remote ]; then
  [ -f "$TEST_WORK/pr-git-fail" ] && exit 128
  if [ -f "$TEST_WORK/pr-branch-exists" ]; then
    exit 0
  fi
  exit 2
fi
exit 0
STUB
chmod +x "$PR_STUB/gh" "$PR_STUB/git"

reset_pr() {
  : > "$WORK/pr-gh.log"
  : > "$WORK/pr-git.log"
  rm -f "$WORK/pr-open-pr" "$WORK/pr-branch-exists" "$WORK/pr-gh-fail" \
    "$WORK/pr-git-fail" "$WORK/pr-create-fail" "$WORK/pr-gh-nonarray"
  printf '## What moved\n' > "$WORK/pr-body.md"
}
run_pr() {
  LAST_OUT="$(PATH="$PR_STUB:$PATH" \
    BRANCH="bump/test" GITHUB_REPOSITORY="owner/repo" GH_TOKEN="stub" \
    PR_TITLE="test bump" BODY_FILE="$WORK/pr-body.md" \
    "$REPO/scripts/bump-crucible-pr.sh" create 2>&1)"
  LAST_RC=$?
}
run_pr_check() {
  LAST_OUT="$(PATH="$PR_STUB:$PATH" \
    BRANCH="bump/test" GITHUB_REPOSITORY="owner/repo" GH_TOKEN="stub" \
    "$REPO/scripts/bump-crucible-pr.sh" check 2>&1)"
  LAST_RC=$?
}
run_pr_no_branch() {
  LAST_OUT="$(PATH="$PR_STUB:$PATH" \
    GITHUB_REPOSITORY="owner/repo" GH_TOKEN="stub" \
    PR_TITLE="test bump" BODY_FILE="$WORK/pr-body.md" \
    "$REPO/scripts/bump-crucible-pr.sh" create 2>&1)"
  LAST_RC=$?
}

reset_pr
: > "$WORK/pr-open-pr"
run_pr
assert_rc 0 "PR helper skips an existing open PR"
assert_log_empty "$WORK/pr-git.log" "open PR does not run git commands"
assert_log_lacks "$WORK/pr-gh.log" "pr create" "open PR does not create another PR"

reset_pr
: > "$WORK/pr-branch-exists"
run_pr
assert_rc 1 "PR helper fails loudly for a branch without a PR"
assert_log_lacks "$WORK/pr-git.log" "push" "branch-only does not push"
assert_log_lacks "$WORK/pr-gh.log" "pr create" "branch-only does not create a PR"

reset_pr
run_pr
assert_rc 0 "PR helper creates a PR when no duplicate exists"
assert_log_has "$WORK/pr-git.log" "push" "clean PR helper pushes the branch"
assert_log_has "$WORK/pr-git.log" "add nixos/module.nix nixos/profiles.json" "clean PR helper stages only the two pin files"
assert_log_has "$WORK/pr-gh.log" "pr create" "clean PR helper creates the PR"

reset_pr
: > "$WORK/pr-gh-fail"
run_pr
assert_rc 4 "PR helper fails closed when gh pr list fails"
assert_log_lacks "$WORK/pr-git.log" "push" "gh failure does not push"
assert_log_lacks "$WORK/pr-gh.log" "pr create" "gh failure does not create a PR"

reset_pr
: > "$WORK/pr-git-fail"
run_pr
assert_rc 4 "PR helper fails closed when the branch check errors"
assert_out_has "could not check remote branch" "branch check failure names the ls-remote failure"
assert_log_lacks "$WORK/pr-git.log" "push" "branch check failure does not push"
assert_log_lacks "$WORK/pr-gh.log" "pr create" "branch check failure does not create a PR"

reset_pr
: > "$WORK/pr-gh-nonarray"
run_pr
assert_rc 4 "PR helper fails closed on a non-array PR list"
assert_out_has "invalid PR list" "non-array PR list names the shape check"
assert_log_empty "$WORK/pr-git.log" "non-array PR list does not run git commands"

reset_pr
run_pr_no_branch
assert_rc 4 "PR helper fails closed when BRANCH is unset"
assert_out_has "BRANCH and GITHUB_REPOSITORY are required" "missing BRANCH names the required variables"
assert_log_empty "$WORK/pr-gh.log" "missing BRANCH makes no gh calls"
assert_log_empty "$WORK/pr-git.log" "missing BRANCH makes no git calls"

# check mode's documented contract: 0 clear, 2 open PR, 1 branch-only.
reset_pr
run_pr_check
assert_rc 0 "check mode returns 0 when the branch is clear"
reset_pr
: > "$WORK/pr-open-pr"
run_pr_check
assert_rc 2 "check mode returns 2 for an open PR"
reset_pr
: > "$WORK/pr-branch-exists"
run_pr_check
assert_rc 1 "check mode returns 1 for a branch without a PR"

# The open-PR skip is recorded in the step summary when one is set.
reset_pr
: > "$WORK/pr-open-pr"
: > "$WORK/step-summary"
GITHUB_STEP_SUMMARY="$WORK/step-summary" run_pr
assert_rc 0 "PR helper skips an open PR with a summary set"
assert_log_has "$WORK/step-summary" "PR step: skipped -- an open PR for bump/test already exists." "open PR skip is recorded in the step summary"

reset_pr
printf 'Thanks @alice for the report\n' > "$WORK/pr-body.md"
run_pr
assert_rc 4 "PR helper rejects mention-shaped handles"
assert_log_empty "$WORK/pr-gh.log" "mention rejection makes no gh calls"
assert_log_empty "$WORK/pr-git.log" "mention rejection makes no git calls"

workflow="$REPO/.github/workflows/bump-crucible.yml"
grep -qF './scripts/bump-crucible-pr.sh create' "$workflow" \
  && ok "workflow delegates PR creation to the tested helper" \
  || fail "workflow delegates PR creation to the tested helper"
grep -qF 'bash scripts/verify-units.sh' "$workflow" \
  && ok "workflow includes the systemd verification gate" \
  || fail "workflow includes the systemd verification gate"
grep -qF '## Release notes' "$workflow" \
  && ok "workflow includes a release notes section" \
  || fail "workflow includes a release notes section"
if grep -qF 'IMAGE_RELEASE_URL: ${{ steps.bump.outputs.image_release_url }}' "$workflow" && \
  grep -qF 'WEIGHTS_COMMIT_URL: ${{ steps.bump.outputs.weights_commit_url }}' "$workflow" && \
  grep -qF 'echo "- [Crucible image release notes]($IMAGE_RELEASE_URL)"' "$workflow" && \
  grep -qF 'echo "- [NemoChonk pinned commit]($WEIGHTS_COMMIT_URL)"' "$workflow"; then
  ok "workflow includes both release link templates"
else
  fail "workflow includes both release link templates"
fi
if awk '/Run bump validation suites/{v=1} /Open the bump PR/{if(v) found=1} END{exit !found}' "$workflow"; then
  ok "workflow validates before creating the PR"
else
  fail "workflow validates before creating the PR"
fi
if grep -Eq 'CHANGELOG|commit_list|upstream commits' "$workflow"; then
  fail "workflow does not copy upstream release notes or commit prose"
else
  ok "workflow does not copy upstream release notes or commit prose"
fi
if awk '
  /- name: Run bump validation suites/ { want = "suites"; next }
  /- name: Open the bump PR/ { want = "pr"; next }
  {
    if (want != "") {
      if ($0 ~ /if: steps\.bump\.outputs\.changed == .true./) {
        if (want == "suites") suites = 1
        if (want == "pr") pr = 1
      }
      want = ""
    }
  }
  END { exit !(suites && pr) }
' "$workflow"; then
  ok "workflow gates validation and PR creation on changed=true"
else
  fail "workflow gates validation and PR creation on changed=true"
fi
grep -qF 'timeout-minutes: 30' "$workflow" \
  && ok "workflow bounds the bump job with timeout-minutes" \
  || fail "workflow bounds the bump job with timeout-minutes"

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

# ===========================================================================
if [ "$status" -ne 0 ]; then
  echo "bump-script suite: FAILED"
  exit 1
fi
echo "bump-script suite: all checks passed"
exit 0
