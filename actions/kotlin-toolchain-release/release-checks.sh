#!/usr/bin/env bash
# Release gates for a Kotlin Toolchain library, shared by the kotlin-toolchain-release action and a maintainer's shell.
# Bash 3.2 (macOS runners): no mapfile, no associative arrays.
#
#   release-checks.sh green-ci <sha> [<check name>...]
#       Wait for every check the default branch's ruleset requires on <sha>, plus each named one, and fail unless each
#       passed. Needs GH_TOKEN and GITHUB_REPOSITORY.
#   release-checks.sh no-snapshots <version>
#       Fail if any POM or Gradle module staged in $MAVEN_LOCAL for <version> depends on a -SNAPSHOT. Maven Central
#       rejects such a release only after the upload.
#   release-checks.sh wasm-ids <version> <artifactId>...
#       Fail unless $MAVEN_LOCAL stages each <artifactId> (the -wasm-js and -wasm-wasi ids consumers resolve) for
#       <version>. Toolchains before 0.15.0 stage -wasmjs and -wasmwasi instead.
#   release-checks.sh bundle <version> <zip>...
#       Fail unless the Central bundles, one per published module, together hold exactly the files $MAVEN_LOCAL stages
#       for <version>, byte for byte, apart from signatures and checksums. What is attested from Maven Local is then
#       what Central receives.
#   release-checks.sh bundle-digest <zip>...
#       Print the SHA-256 of every file in the bundles apart from signatures and checksums. Every publish re-signs, so
#       this is what stays equal between the checked bundles and the ones uploaded.
#   release-checks.sh uploaded <version> <jvm artifactId>[,<jvm artifactId>...] [--repo1-only]
#       Print true if this version was uploaded: its GitHub Release exists (made only after an upload, so it marks
#       one still syncing to repo1), or repo1 serves the artifact's POM. Print false
#       on a 404 from repo1 and fail on anything else. With several artifacts, one per module, all must agree: some
#       public and some not fails, since a re-run would skip the missing ones. --repo1-only skips the Release, for a repo that makes its
#       Release before uploading.
#   release-checks.sh rehearse <signing key file> <zip>...
#       Run ./kotlin publish mavenCentral against a local stand-in Portal, signed with the given throwaway key, and
#       fail unless it received one upload per bundle, each equal to one of them, and the log names exactly the
#       deployments it made. Run it in the directory holding ./kotlin.
#   release-checks.sh publish-deployments <deployment id>...
#       Publish validated Central Portal deployments and wait until each is PUBLISHED. Nothing is published unless
#       every one is VALIDATED (or already PUBLISHED, which is skipped); if a publish call still fails after retries,
#       the error names which deployments went out and which to publish by hand. Reads
#       KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_USERNAME, _PASSWORD and _API_URL, as ./kotlin does; PUBLISH_TIMEOUT (1800s).
#   release-checks.sh deployment-id <publish log>
#       Print each deployment id ./kotlin publish mavenCentral logged, one per line.
#
# MAVEN_LOCAL defaults to ~/.m2/repository and MAVEN_GROUP_PATH to org/meshtastic.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

die() {
  echo "::error::$*" >&2
  exit 1
}

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

maven_local() { echo "${MAVEN_LOCAL:-$HOME/.m2/repository}"; }
group_path() { echo "${MAVEN_GROUP_PATH:-org/meshtastic}"; }

green_ci() {
  local sha="$1"
  shift
  local repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  # checks[i] is a required context and apps[i] the app the ruleset pins it to (empty: any).
  local -a checks=() apps=()
  local name app branch
  local rules
  branch="$(gh api "repos/$repo" --jq .default_branch)" || die "cannot read $repo"
  rules="$(gh api "repos/$repo/rules/branches/$branch" \
    --jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | "\(.context)\t\(.integration_id // "")"')" ||
    die "cannot read the rules on $branch; refusing to release without its required checks"
  while IFS=$'\t' read -r name app; do
    [ -n "$name" ] || continue
    checks+=("$name")
    apps+=("$app")
  done <<<"$rules"
  local known
  for name in "$@"; do
    known=false
    for ((i = 0; i < ${#checks[@]}; i++)); do [ "${checks[$i]}" != "$name" ] || known=true; done
    [ "$known" = true ] || { checks+=("$name"); apps+=(""); }
  done
  [ ${#checks[@]} -gt 0 ] || die "no required checks on $branch and none named; refusing to release unchecked"

  local deadline=$((SECONDS + ${GREEN_CI_TIMEOUT:-2700}))
  local i check conclusion
  local -a filter
  for ((i = 0; i < ${#checks[@]}; i++)); do
    check="${checks[$i]}"
    app="${apps[$i]}"
    filter=(-f check_name="$check")
    # Only the app the ruleset names may satisfy the check, as for the ruleset itself.
    [ -z "$app" ] || filter+=(-f app_id="$app")
    while :; do
      # check_name filters server-side; the unfiltered list is paginated and can hide the run.
      # Any passing run decides: the merge queue's run passes on the commit it fast-forwards main to, and the
      # push run on that commit can still be cancelled by the next merge. Otherwise the newest run decides.
      if ! conclusion="$(gh api -X GET "repos/$repo/commits/$sha/check-runs" "${filter[@]}" \
        --jq '.check_runs | sort_by(.started_at) |
          (map(select(.conclusion == "success" or .conclusion == "skipped" or .conclusion == "neutral")) | last) // last |
          if . == null then "" else (.conclusion // "pending") end')"; then
        echo "::warning::check-runs query failed for '$check'; retrying"
        conclusion="pending"
      fi
      # A context with no pinned app may be a commit status rather than a check run.
      if [ -z "$conclusion" ] && [ -z "$app" ] && ! conclusion="$(gh api "repos/$repo/commits/$sha/status" |
        jq -r --arg c "$check" '[.statuses[] | select(.context == $c) | .state] | first // ""')"; then
        echo "::warning::status query failed for '$check'; retrying"
        conclusion="pending"
      fi
      # skipped and neutral pass, as they do for the ruleset itself.
      case "$conclusion" in
        success | skipped | neutral)
          echo "ok   $check ($conclusion)"
          break
          ;;
        "" | pending) ;;
        *) die "'$check' concluded '$conclusion' on $sha" ;;
      esac
      [ $SECONDS -lt $deadline ] || die "timed out waiting for '$check' on $sha"
      echo "wait $check"
      sleep 30
    done
  done
}

no_snapshots() {
  local version="$1"
  local root
  root="$(maven_local)/$(group_path)"
  local -a staged=()
  local path
  while IFS= read -r path; do
    staged+=("$path")
  done < <(find "$root" -path "*/$version/*" \( -name '*.pom' -o -name '*.module' \) 2>/dev/null)
  [ ${#staged[@]} -gt 0 ] || die "nothing staged for $version under $root; run ./kotlin publish mavenLocal first"
  local hits
  hits="$(grep -H -- '-SNAPSHOT' "${staged[@]}" || true)"
  [ -z "$hits" ] || die "$version depends on a -SNAPSHOT:"$'\n'"$hits"
  echo "ok   ${#staged[@]} staged POM/module files for $version, no -SNAPSHOT dependency"
}

wasm_ids() {
  local version="$1"
  shift
  [ $# -gt 0 ] || die "wasm-ids needs the artifact ids to look for"
  local root id
  root="$(maven_local)/$(group_path)"
  for id in "$@"; do
    [ -f "$root/$id/$version/$id-$version.pom" ] ||
      die "$id is not staged for $version under $root: this Toolchain renames the wasm artifacts, and consumers resolve $id"
  done
  echo "ok   $* staged for $version"
}

# Signatures and checksums are made per upload; everything else must match.
unsigned() {
  grep -Ev '\.(asc|md5|sha1|sha256|sha512)$' || true
}

# Unzip every bundle into one directory; a file in two bundles is an error, since each module uploads its own.
unzipped() {
  local dir zip path
  dir="$(mktemp -d)"
  for zip in "$@"; do
    [ -f "$zip" ] || die "no Central bundle at '$zip'"
    while IFS= read -r path; do
      [ ! -e "$dir/$path" ] || die "$path is in more than one Central bundle"
    done < <(unzip -Z1 "$zip" | grep -v '/$')
    unzip -q "$zip" -d "$dir" || die "cannot unzip $zip"
  done
  echo "$dir"
}

bundle() {
  local version="$1"
  shift
  [ $# -gt 0 ] || die "bundle needs at least one Central bundle"
  local root group dir bundled staged path
  root="$(maven_local)"
  group="$(group_path)"
  dir="$(unzipped "$@")"
  bundled="$(cd "$dir" && find . -type f | sed 's|^\./||' | unsigned | sort)"
  staged="$( (cd "$root" && find "$group" -path "*/$version/*" -type f 2>/dev/null) | unsigned |
    grep -v '/_remote\.repositories$' | sort)"
  [ -n "$bundled" ] || die "the Central bundles hold no artifacts"
  [ "$bundled" = "$staged" ] ||
    die "the Central bundles and Maven Local stage different files for $version (< staged, > bundled):"$'\n'"$(diff <(echo "$staged") <(echo "$bundled") || true)"
  while IFS= read -r path; do
    cmp -s "$dir/$path" "$root/$path" || die "$path differs between the Central bundles and Maven Local"
  done <<<"$bundled"
  echo "ok   $# Central bundle(s) hold the $(echo "$bundled" | wc -l | tr -d ' ') files staged for $version, byte for byte"
}

bundle_digest() {
  local dir
  dir="$(unzipped "$@")"
  (cd "$dir" && find . -type f | sed 's|^\./||' | unsigned | sort | while IFS= read -r path; do
    printf '%s  %s\n' "$(shasum -a 256 <"$path" | cut -d' ' -f1)" "$path"
  done)
}

uploaded() {
  local version="$1" artifact="$2" mode="${3:-}"
  local repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  if [ "$mode" != --repo1-only ] && gh release view "v$version" --repo "$repo" >/dev/null 2>&1; then
    echo "the v$version GitHub Release exists, so it was uploaded" >&2
    echo true
    return
  fi
  local a served found=() missing=()
  for a in ${artifact//,/ }; do
    served="$(pom_served "$version" "$a")" || exit 1
    if [ "$served" = true ]; then found+=("$a"); else missing+=("$a"); fi
  done
  if [ ${#found[@]} -gt 0 ] && [ ${#missing[@]} -gt 0 ]; then
    die "repo1 serves ${found[*]} $version but not ${missing[*]}. If the missing ones published in the last 30 minutes, repo1 is still syncing: re-run later. If they are still VALIDATED, publish them in the Central Portal; never drop them, since a re-run cannot upload one module alone"
  fi
  [ ${#found[@]} -gt 0 ] && echo true || echo false
}

pom_served() {
  local version="$1" artifact="$2" url code
  url="https://repo1.maven.org/maven2/$(group_path)/$artifact/$version/$artifact-$version.pom"
  for _ in 1 2 3 4 5; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' "$url" || echo 000)"
    echo "Maven Central POM probe for $artifact $version: HTTP $code" >&2
    case "$code" in
      200) echo true; return ;;
      404) echo false; return ;;
    esac
    sleep 20
  done
  die "Maven Central did not answer 200 or 404 for $url"
}

portal_api() {
  local method="$1" path="$2" token
  token="$(printf '%s:%s' "${KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_USERNAME:?}" "${KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_PASSWORD:?}" | base64 | tr -d '\n')"
  # stderr: stdout is the response the callers parse.
  [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$token" >&2
  # The header goes through curl's config on stdin, never the command line.
  curl -sS --max-time 60 -X "$method" -w '\n%{http_code}' -K - \
    "${KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_API_URL:-https://central.sonatype.com/api/v1}$path" \
    <<<"header = \"Authorization: Bearer $token\""
}

deployment_state() {
  local out code
  out="$(portal_api POST "/publisher/status?id=$1")" || return 1
  code="${out##*$'\n'}"
  [ "$code" = 200 ] || { echo "::error::the Portal answered $code for deployment $1" >&2; return 1; }
  jq -r '.deploymentState' <<<"${out%$'\n'*}"
}

publish_deployments() {
  local id state out deadline unread=0 todo=() sent=()
  for id in "$@"; do
    state="$(deployment_state "$id")" || die "cannot read deployment $id; nothing was published"
    case "$state" in
      VALIDATED) todo+=("$id") ;;
      PUBLISHING | PUBLISHED) echo "deployment $id is already $state"; sent+=("$id") ;;
      *) die "deployment $id is $state, not VALIDATED; this step published nothing" ;;
    esac
  done
  for id in ${todo[@]+"${todo[@]}"}; do
    out=""
    for attempt in 1 2 3; do
      out="$(portal_api POST "/publisher/deployment/$id")" || out=$'\n000'
      [ "${out##*$'\n'}" = 204 ] && break
      echo "publishing deployment $id: HTTP ${out##*$'\n'} (attempt $attempt)" >&2
      sleep "${PUBLISH_POLL:-10}"
    done
    if [ "${out##*$'\n'}" != 204 ]; then
      # A lost acknowledgement is not a refusal: ask the Portal what happened before saying anything was spared.
      state="$(deployment_state "$id")" || state=unknown
      case "$state" in
        PUBLISHING | PUBLISHED) ;;
        VALIDATED)
          [ ${#sent[@]} -eq 0 ] && die "the Portal refused to publish deployment $id: ${out%$'\n'*}; nothing was published"
          die "deployment(s) ${sent[*]} are publishing but $id was refused (${out%$'\n'*}): publish the rest of ${todo[*]} in the Central Portal, never drop them" ;;
        *) die "cannot tell whether deployment $id was published (state $state): check ${todo[*]} at https://central.sonatype.com/publishing/deployments and drop nothing" ;;
      esac
    fi
    sent+=("$id")
    echo "publishing deployment $id"
  done
  deadline=$((SECONDS + ${PUBLISH_TIMEOUT:-1800}))
  for id in "$@"; do
    while :; do
      if state="$(deployment_state "$id")"; then unread=0; else state=unknown; unread=$((unread + 1)); fi
      case "$state" in
        PUBLISHED) echo "ok   deployment $id published"; break ;;
        FAILED) die "deployment $id FAILED in the Portal" ;;
      esac
      [ $unread -lt 10 ] || die "cannot read deployment $id from the Portal, ten times running"
      [ $SECONDS -lt $deadline ] || die "deployment $id is still $state after ${PUBLISH_TIMEOUT:-1800}s"
      sleep "${PUBLISH_POLL:-10}"
    done
  done
}

rehearse() {
  local key="$1"
  shift
  [ -f "$key" ] || die "no signing key at '$key'"
  [ $# -gt 0 ] || die "rehearse needs at least one Central bundle"
  local portal uploads log logged made status zip upload matched
  portal="$(mktemp -d)"
  log="$portal/publish.log"
  # Its own output goes to a file, so it never holds the caller's pipe open.
  python3 -I "$here/fake-central-portal.py" "$portal" >"$portal/portal.log" 2>&1 &
  portal_pid=$!
  trap 'kill "$portal_pid" 2>/dev/null || true' EXIT
  # A freshly installed Python can take a while to start on a cold runner.
  for _ in $(seq 300); do
    [ -s "$portal/port" ] && break
    kill -0 "$portal_pid" 2>/dev/null || break
    sleep 0.2
  done
  if [ ! -s "$portal/port" ]; then
    echo "$(python3 -V 2>&1) at $(command -v python3); stand-in Portal output:" >&2
    cat "$portal/portal.log" >&2
    die "the stand-in Portal did not start"
  fi
  KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_API_URL="http://127.0.0.1:$(cat "$portal/port")/api/v1" \
    KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_USERNAME=dry-run KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_PASSWORD=dry-run \
    KOTLIN_TOOLCHAIN_SIGNING_KEY="$(cat "$key")" ./kotlin publish mavenCentral 2>&1 | tee "$log"
  status="${PIPESTATUS[0]}"
  [ "$status" = 0 ] || die "./kotlin publish mavenCentral failed against the stand-in Portal"
  uploads="$(find "$portal" -name 'upload-*.zip' | wc -l | tr -d ' ')"
  [ "$uploads" = $# ] || die "the stand-in Portal received $uploads uploads, not $#"
  # Each module uploads its own bundle, in no fixed order.
  for zip in "$@"; do
    matched=""
    for upload in "$portal"/upload-*.zip; do
      if cmp -s "$upload" "$zip"; then matched="$upload"; break; fi
    done
    [ -n "$matched" ] || die "no upload equals the bundle at $zip"
  done
  local ids=()
  read -r -a ids <<<"$(deployment_id "$log" | tr '\n' ' ')"
  KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_API_URL="http://127.0.0.1:$(cat "$portal/port")/api/v1" \
    KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_USERNAME=dry-run KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_PASSWORD=dry-run PUBLISH_POLL=0.2 \
    publish_deployments "${ids[@]}" || die "publishing the rehearsed deployments failed"
  kill "$portal_pid" 2>/dev/null || true
  [ "$(find "$portal" -name 'published-*' | wc -l | tr -d ' ')" = $# ] || die "not every rehearsed deployment was published"
  logged="$(deployment_id "$log" | sort | tr '\n' ' ')"
  made="$(for id in "$portal"/upload-*.id; do cat "$id"; echo; done | sort | tr '\n' ' ')"
  [ "$logged" = "$made" ] || die "the publish log names deployments '$logged', but the stand-in Portal made '$made'"
  echo "ok   $# upload(s), equal to the checked bundles, logged as deployment(s) ${logged% }"
}

# The Toolchain quotes each module's deployment id in backticks.
deployment_id() {
  # shellcheck disable=SC2016
  grep -o 'as deployment `[^`]*`' "$1" | tr -d '`' | awk '{print $3}' || true
}

[ $# -ge 1 ] || usage
cmd="$1"
shift
case "$cmd" in
  green-ci) [ $# -ge 1 ] || usage; green_ci "$@" ;;
  no-snapshots) no_snapshots "${1#v}" ;;
  wasm-ids) v="${1#v}"; shift; wasm_ids "$v" "$@" ;;
  bundle) v="${1#v}"; shift; bundle "$v" "$@" ;;
  bundle-digest) bundle_digest "$@" ;;
  uploaded) [ $# -ge 2 ] || usage; uploaded "${1#v}" "$2" "${3:-}" ;;
  deployment-id) deployment_id "$1" ;;
  rehearse) [ $# -ge 2 ] || usage; rehearse "$@" ;;
  publish-deployments) [ $# -ge 1 ] || usage; publish_deployments "$@" ;;
  *) usage ;;
esac
