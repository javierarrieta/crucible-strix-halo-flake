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
#     validates the digest from the manifest header, and refuses other repos.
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
replace_image_default_in() {
  local file="$1" value="$2"
  sed -E -i "s|^([[:space:]]*default = )\"ghcr\\.io/jaedync/crucible-strix-halo:[^\"]*\";\$|\\1\"${value}\";|" "$file"
}

set_image_default() {
  replace_image_default_in "$TREPO/nixos/module.nix" "$1"
  if ! grep -qF "default = \"$1\";" "$TREPO/nixos/module.nix"; then
    fail "fixture helper could not set image default to $1"
  fi
}

LAST_OUT=""
LAST_RC=0
run_bump() {
  LAST_OUT="$("$TREPO/scripts/bump-crucible.sh" "$@" 2>&1)"
  LAST_RC=$?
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
if [ "$status" -ne 0 ]; then
  echo "bump-script suite: FAILED"
  exit 1
fi
echo "bump-script suite: all checks passed"
exit 0
