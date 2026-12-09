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
#   release-checks.sh bundle <version> <zip>
#       Fail unless the Central bundle <zip> holds exactly the files $MAVEN_LOCAL stages for <version>, byte for byte,
#       apart from signatures and checksums. What is attested from Maven Local is then what Central receives.
#   release-checks.sh bundle-digest <zip>
#       Print the SHA-256 of every file in <zip> apart from signatures and checksums. Every publish re-signs, so this
#       is what stays equal between the checked bundle and the one uploaded.
#   release-checks.sh uploaded <version> <jvm artifactId> [--repo1-only]
#       Print true if this version was uploaded: its GitHub Release exists (made only after an upload, so it marks
#       one still waiting in the Portal under publishingMode manual), or repo1 serves the artifact's POM. Print false
#       on a 404 from repo1 and fail on anything else. --repo1-only skips the Release, for a repo that makes its
#       Release before uploading.
#   release-checks.sh rehearse <zip> <signing key file> [<publish args>...]
#       Run ./kotlin publish mavenCentral against a local stand-in Portal, signed with the given throwaway key, and
#       fail unless it received exactly one upload equal to <zip> and the log names that deployment as
#       deployment-id reads it. Run it in the directory holding ./kotlin.
#   release-checks.sh deployment-id <publish log>
#       Print the deployment id ./kotlin publish mavenCentral logged, or nothing.
#
# MAVEN_LOCAL defaults to ~/.m2/repository and MAVEN_GROUP_PATH to org/meshtastic.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"

die() {
  echo "::error::$*" >&2
  exit 1
}

usage() {
  sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//' >&2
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
  branch="$(gh api "repos/$repo" --jq .default_branch)"
  while IFS=$'\t' read -r name app; do
    [ -n "$name" ] || continue
    checks+=("$name")
    apps+=("$app")
  done < <(gh api "repos/$repo/rules/branches/$branch" \
    --jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | "\(.context)\t\(.integration_id // "")"')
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
      # A re-run adds a run under the same name, so the newest one decides.
      if ! conclusion="$(gh api -X GET "repos/$repo/commits/$sha/check-runs" "${filter[@]}" \
        --jq '.check_runs | sort_by(.started_at) | last | if . == null then "" else (.conclusion // "pending") end')"; then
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

unzipped() {
  local dir
  dir="$(mktemp -d)"
  unzip -q "$1" -d "$dir" || die "cannot unzip $1"
  echo "$dir"
}

bundle() {
  local version="$1" zip="${2:-}"
  [ -f "$zip" ] || die "no Central bundle at '$zip'"
  local root group dir bundled staged path
  root="$(maven_local)"
  group="$(group_path)"
  dir="$(unzipped "$zip")"
  bundled="$(cd "$dir" && find . -type f | sed 's|^\./||' | unsigned | sort)"
  staged="$( (cd "$root" && find "$group" -path "*/$version/*" -type f 2>/dev/null) | unsigned |
    grep -v '/_remote\.repositories$' | sort)"
  [ -n "$bundled" ] || die "the Central bundle holds no artifacts"
  [ "$bundled" = "$staged" ] ||
    die "the Central bundle and Maven Local stage different files for $version (< staged, > bundled):"$'\n'"$(diff <(echo "$staged") <(echo "$bundled") || true)"
  while IFS= read -r path; do
    cmp -s "$dir/$path" "$root/$path" || die "$path differs between the Central bundle and Maven Local"
  done <<<"$bundled"
  echo "ok   the Central bundle holds the $(echo "$bundled" | wc -l | tr -d ' ') files staged for $version, byte for byte"
}

bundle_digest() {
  local zip="$1" dir
  [ -f "$zip" ] || die "no Central bundle at '$zip'"
  dir="$(unzipped "$zip")"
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
  local url code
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

rehearse() {
  local zip="$1" key="$2"
  shift 2
  [ -f "$zip" ] || die "no Central bundle at '$zip'"
  [ -f "$key" ] || die "no signing key at '$key'"
  local portal uploads log logged status
  portal="$(mktemp -d)"
  log="$portal/publish.log"
  # Its own output goes to a file, so it never holds the caller's pipe open.
  python3 -I "$here/fake-central-portal.py" "$portal" >"$portal/portal.log" 2>&1 &
  portal_pid=$!
  trap 'kill "$portal_pid" 2>/dev/null || true' EXIT
  for _ in $(seq 50); do [ -s "$portal/port" ] && break; sleep 0.2; done
  [ -s "$portal/port" ] || die "the stand-in Portal did not start"
  KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_API_URL="http://127.0.0.1:$(cat "$portal/port")/api/v1" \
    KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_USERNAME=dry-run KOTLIN_TOOLCHAIN_MAVEN_CENTRAL_PASSWORD=dry-run \
    KOTLIN_TOOLCHAIN_SIGNING_KEY="$(cat "$key")" ./kotlin publish mavenCentral "$@" 2>&1 | tee "$log"
  status="${PIPESTATUS[0]}"
  kill "$portal_pid" 2>/dev/null || true
  [ "$status" = 0 ] || die "./kotlin publish mavenCentral failed against the stand-in Portal"
  uploads="$(find "$portal" -name 'upload-*.zip' | wc -l | tr -d ' ')"
  [ "$uploads" = 1 ] || die "the stand-in Portal received $uploads uploads, not 1"
  cmp -s "$portal/upload-1.zip" "$zip" || die "the upload is not the bundle at $zip"
  logged="$(deployment_id "$log")"
  [ "$logged" = "$(cat "$portal/upload-1.id")" ] ||
    die "the publish log names deployment '$logged', but the stand-in Portal made $(cat "$portal/upload-1.id")"
  echo "ok   one upload, equal to the checked bundle, logged as deployment $logged"
}

# The Toolchain quotes the deployment id in backticks.
deployment_id() {
  # shellcheck disable=SC2016
  grep -o 'as deployment `[^`]*`' "$1" | tr -d '`' | awk '{print $3}' | tail -1 || true
}

[ $# -ge 1 ] || usage
cmd="$1"
shift
case "$cmd" in
  green-ci) [ $# -ge 1 ] || usage; green_ci "$@" ;;
  no-snapshots) no_snapshots "${1#v}" ;;
  wasm-ids) v="${1#v}"; shift; wasm_ids "$v" "$@" ;;
  bundle) bundle "${1#v}" "${2:-}" ;;
  bundle-digest) bundle_digest "$1" ;;
  uploaded) [ $# -ge 2 ] || usage; uploaded "${1#v}" "$2" "${3:-}" ;;
  deployment-id) deployment_id "$1" ;;
  rehearse) [ $# -ge 2 ] || usage; rehearse "$@" ;;
  *) usage ;;
esac
