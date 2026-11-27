#!/usr/bin/env bash
set -euo pipefail

log() { printf 'skarn-action: %s\n' "$1" >&2; }
fail() { log "$1"; exit 1; }

SUMS_SIGNER_IDENTITY_PREFIX='^https://github\.com/skarn-security/skarn/\.github/workflows/(release|publish-npm)\.yml@refs/tags/v'
SUMS_UNVERIFIED_CONSEQUENCE="SHA256SUMS itself was not checked against its Sigstore signature, so it is trusted only because GitHub served it; the binary is still compared against SHA256SUMS and still fails closed on a mismatch"

PROVENANCE_MODE="${INPUT_VERIFY_PROVENANCE:-auto}"
case "$PROVENANCE_MODE" in
  auto | require | off) ;;
  *) fail "verify-provenance must be auto, require or off (got '$PROVENANCE_MODE')" ;;
esac

DEFERRED_PROVENANCE_WARNING="${RUNNER_TEMP:-/tmp}/skarn-provenance-warning"
rm -f "$DEFERRED_PROVENANCE_WARNING"

defer_unverified_warning() {
  log "$1"
  printf '%s' "$1" >"$DEFERRED_PROVENANCE_WARNING"
}

emit_deferred_provenance_warning() {
  [ -f "$DEFERRED_PROVENANCE_WARNING" ] || return 0
  printf '::warning title=Skarn provenance unverified::%s\n' "$(cat "$DEFERRED_PROVENANCE_WARNING")"
  rm -f "$DEFERRED_PROVENANCE_WARNING"
}

verify_sums_provenance() {
  local ver="$1" sums="$2" canonical_base="$3" binary="$4"
  local mode="$PROVENANCE_MODE"
  local bundle="${sums}.sigstore.json"

  if [ "$mode" = "off" ]; then
    log "verify-provenance=off: not checking who signed SHA256SUMS. $SUMS_UNVERIFIED_CONSEQUENCE"
    return 0
  fi

  if ! curl -fsSL --retry 3 -o "$bundle" "${canonical_base}/v${ver}/SHA256SUMS.sigstore.json"; then
    rm -f "$bundle"
    if [ "$mode" = "require" ]; then
      rm -f "$sums" "$binary"
      fail "verify-provenance=require but skarn ${ver} publishes no SHA256SUMS.sigstore.json; releases before v0.19.0 carry no signature - pin a newer version or set verify-provenance to auto"
    fi
    defer_unverified_warning "skarn ${ver} publishes no SHA256SUMS.sigstore.json, so $SUMS_UNVERIFIED_CONSEQUENCE."
    return 0
  fi

  if ! command -v cosign >/dev/null 2>&1; then
    rm -f "$bundle"
    if [ "$mode" = "require" ]; then
      rm -f "$sums" "$binary"
      fail "verify-provenance=require but cosign is not on PATH; add a step using sigstore/cosign-installer before this Action, or set verify-provenance to auto"
    fi
    defer_unverified_warning "cosign is not on PATH, so $SUMS_UNVERIFIED_CONSEQUENCE. Add a sigstore/cosign-installer step before this one to verify it."
    return 0
  fi

  local escaped_ver identity
  escaped_ver="${ver//./\\.}"
  identity="${SUMS_SIGNER_IDENTITY_PREFIX}${escaped_ver}\$"
  if ! cosign verify-blob "$sums" --bundle "$bundle" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    --certificate-identity-regexp "$identity" >/dev/null 2>&1; then
    rm -f "$bundle" "$sums" "$binary"
    fail "SHA256SUMS for skarn ${ver} is not signed by the skarn release workflow at tag v${ver}; expected a Sigstore keyless signature whose certificate identity matches ${identity}. Refusing to install: the checksums could have been substituted by anything with write access to the release"
  fi
  rm -f "$bundle"
  log "provenance verified: SHA256SUMS for ${ver} carries a Sigstore keyless signature from the skarn release workflow at tag v${ver}"
}

resolve_binary() {
  if [ -n "${INPUT_SKARN_PATH:-}" ]; then
    [ -x "$INPUT_SKARN_PATH" ] || fail "skarn-path '$INPUT_SKARN_PATH' is not an executable file"
    printf '%s' "$INPUT_SKARN_PATH"
    return
  fi
  if command -v skarn >/dev/null 2>&1; then
    command -v skarn
    return
  fi

  local os arch uname_s uname_m
  uname_s=$(uname -s)
  uname_m=$(uname -m)
  case "$uname_s" in
    Linux) os=linux ;;
    Darwin) os=macos ;;
    *) fail "unsupported runner OS '$uname_s'; provide skarn-path or install skarn on PATH" ;;
  esac
  case "$uname_m" in
    x86_64 | amd64) arch=x86_64 ;;
    arm64 | aarch64) arch=aarch64 ;;
    *) fail "unsupported runner architecture '$uname_m'" ;;
  esac

  local ver="${INPUT_VERSION:-latest}"
  [ "$ver" = "latest" ] && fail "no skarn on PATH and version is 'latest'; pin a concrete version (for example 0.15.0) or set skarn-path"
  ver="${ver#v}"
  if ! [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "version '${INPUT_VERSION:-}' is not a release version; pass X.Y.Z or vX.Y.Z (for example 0.19.0 or v0.19.0). It is interpolated into a download URL and into the signer-identity pattern, so anything else is refused rather than escaped"
  fi

  local canonical_base base asset url canonical_url dest sums
  canonical_base="${SKARN_CANONICAL_BASE_URL:-https://github.com/skarn-security/skarn-dist/releases/download}"
  canonical_base="${canonical_base%/}"
  base="${INPUT_DOWNLOAD_BASE_URL:-$canonical_base}"
  base="${base%/}"
  asset="skarn-${arch}-${os}"
  url="${base}/v${ver}/${asset}"
  canonical_url="${canonical_base}/v${ver}/${asset}"
  dest="${RUNNER_TEMP:-/tmp}/skarn"
  sums="${RUNNER_TEMP:-/tmp}/skarn-SHA256SUMS"

  log "downloading skarn ${ver} from ${url}"
  if ! curl -fsSL --retry 3 -o "$dest" "$url"; then
    [ "$base" = "$canonical_base" ] && { rm -f "$dest"; fail "download failed from ${url}"; }
    log "download from ${url} failed; falling back to the canonical ${canonical_url}"
    curl -fsSL --retry 3 -o "$dest" "$canonical_url" || { rm -f "$dest"; fail "download failed from ${url} and from the canonical ${canonical_url}"; }
  fi

  if ! curl -fsSL --retry 3 -o "$sums" "${canonical_base}/v${ver}/SHA256SUMS"; then
    rm -f "$dest" "$sums"
    fail "no SHA256SUMS for skarn ${ver} at the canonical release; versions published before checksums cannot be verified - pin a newer version or preinstall skarn and pass skarn-path"
  fi

  verify_sums_provenance "$ver" "$sums" "$canonical_base" "$dest"

  local expected actual
  expected=$(awk -v f="$asset" '$2 == f { print $1; exit }' "$sums")
  if [ -z "$expected" ]; then
    rm -f "$dest" "$sums"
    fail "SHA256SUMS for skarn ${ver} has no entry for ${asset}; pin a version whose release carries this asset or preinstall skarn and pass skarn-path"
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$dest" | awk '{ print $1 }')
  else
    actual=$(shasum -a 256 "$dest" | awk '{ print $1 }')
  fi
  if [ "$actual" != "$expected" ]; then
    rm -f "$dest" "$sums"
    fail "checksum mismatch for ${asset}: SHA256SUMS has ${expected:0:12} but the download is ${actual:0:12}; if download-base-url is set, remove it to use the canonical release; a freshly published release can mismatch until signing finishes, so re-run once, then report if it persists"
  fi
  rm -f "$sums"
  chmod +x "$dest"
  printf '%s' "$dest"
}

BIN=$(resolve_binary)
BIN_EOF="skarn_bin_${RANDOM}${RANDOM}${RANDOM}${RANDOM}"; printf 'skarn-bin<<%s\n%s\n%s\n' "$BIN_EOF" "$BIN" "$BIN_EOF" >>"${GITHUB_OUTPUT:-/dev/null}"
emit_deferred_provenance_warning
log "using $("$BIN" --version 2>/dev/null || echo skarn)"

SARIF_FILE="${INPUT_SARIF_FILE:-skarn-results.sarif}"
[ ! -L "$SARIF_FILE" ] || fail "sarif-file is a symlink ($SARIF_FILE); name a regular file path, so the report is never written through a link into another file"
[ ! -d "$SARIF_FILE" ] || fail "sarif-file names a directory ($SARIF_FILE)"
CHECK_REPORT="$(mktemp "${RUNNER_TEMP:-/tmp}/skarn-check-report.XXXXXX")"
trap 'rm -f "$CHECK_REPORT"' EXIT

ARGS=(check --format sarif)
[ -n "${INPUT_HOURS:-}" ] && ARGS+=(--hours "$INPUT_HOURS")
[ -n "${INPUT_CLI:-}" ] && ARGS+=(--cli "$INPUT_CLI")
[ -n "${INPUT_PROJECT:-}" ] && ARGS+=(--project "$INPUT_PROJECT")
[ -n "${INPUT_SEVERITY:-}" ] && ARGS+=(--severity "$INPUT_SEVERITY")
[ -n "${INPUT_FAIL_ON_SEVERITY:-}" ] && ARGS+=(--fail-on-severity "$INPUT_FAIL_ON_SEVERITY")
[ -n "${INPUT_FAIL_ON_RISK:-}" ] && ARGS+=(--fail-on-risk "$INPUT_FAIL_ON_RISK")
if [ -n "${INPUT_EXTRA_ARGS:-}" ]; then
  read -r -a extra <<<"$INPUT_EXTRA_ARGS"
  ARGS+=("${extra[@]}")
fi

log "running: skarn ${ARGS[*]}"
set +e
"$BIN" "${ARGS[@]}" >"$CHECK_REPORT"
CODE=$?
set -e

if [ "$CODE" = "7" ]; then
  license_skip=false
  skip_reason=""
  if [ "${GITHUB_ACTOR:-}" = "dependabot[bot]" ]; then
    license_skip=true
    skip_reason=dependabot
  elif [ "${GITHUB_EVENT_NAME:-}" = "pull_request" ] && [ -f "${GITHUB_EVENT_PATH:-}" ]; then
    HEAD_REPO=$(jq -r '.pull_request.head.repo.full_name // ""' "$GITHUB_EVENT_PATH" 2>/dev/null || echo "")
    if [ -n "$HEAD_REPO" ] && [ "$HEAD_REPO" != "${GITHUB_REPOSITORY:-}" ]; then
      license_skip=true
      skip_reason=fork
    fi
  fi

  rm -f "$CHECK_REPORT"

  if [ "$license_skip" = "true" ]; then
    if [ "$skip_reason" = "dependabot" ]; then
      skip_msg="A Dependabot pull request runs against Dependabot's own secrets store, so this repository's Actions secrets - including the Skarn license - were not available, and the AI-session scan did not run. This is expected and it is not a failure: the same scan runs on the base branch, where the secret is readable."
    else
      skip_msg="A pull request from a fork cannot read this repository's secrets, so the Skarn license was not available and the AI-session scan did not run. This is expected and it is not a failure: the same scan runs on the base branch, where the secret is readable. Nothing was blocked and nothing was suppressed."
    fi
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      {
        echo "## Skarn AI-session scan skipped"
        echo
        echo "Skarn skipped this pull request. $skip_msg"
      } >>"$GITHUB_STEP_SUMMARY"
    fi
    printf '::warning title=Skarn scan skipped::%s\n' "Skarn skipped this pull request. $skip_msg"
    {
      echo "skipped=true"
      echo "exit-code=$CODE"
    } >>"${GITHUB_OUTPUT:-/dev/null}"
    log "no license available on this pull request ($skip_reason); skipping the scan without failing the job"
    exit 0
  fi

  # shellcheck disable=SC2016
  no_license_summary='Skarn did not scan: no license was found. `skarn check` needs a license, and the free one is issued at https://getskarn.com/free after a quick email confirmation. Add it as a repository secret and pass it: `with: { license: ${{ secrets.SKARN_LICENSE }} }`.'
  # shellcheck disable=SC2016
  no_license_note='No license found. skarn check needs a license; the free one is issued at https://getskarn.com/free after a quick email confirmation. Add it as a repository secret and pass license: ${{ secrets.SKARN_LICENSE }}.'
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      echo "## Skarn AI-session scan"
      echo
      echo "$no_license_summary"
    } >>"$GITHUB_STEP_SUMMARY"
  fi
  {
    echo "skipped=true"
    echo "exit-code=$CODE"
  } >>"${GITHUB_OUTPUT:-/dev/null}"
  if [ "${INPUT_SOFT_FAIL:-false}" = "true" ] || [ "${INPUT_ON_MISSING_LICENSE:-fail}" = "warn" ]; then
    printf '::warning title=Skarn::%s\n' "$no_license_note"
    log "no license found; soft-fail or on-missing-license=warn is set, not failing the job"
    exit 0
  fi
  printf '::error title=Skarn::%s\n' "$no_license_note"
  log "no license found; skarn check needs one - register free at https://getskarn.com/free (exit $CODE)"
  exit "$CODE"
fi

if ! jq empty "$CHECK_REPORT" >/dev/null 2>&1; then
  cat "$CHECK_REPORT" >&2 || true
  rm -f "$CHECK_REPORT"
  fail "skarn check did not produce valid SARIF (exit ${CODE})"
fi
cp "$CHECK_REPORT" "$SARIF_FILE" || fail "could not write the check report to $SARIF_FILE"
chmod 644 "$SARIF_FILE"
rm -f "$CHECK_REPORT"

RESULTS="${RUNNER_TEMP:-/tmp}/skarn-results.json"
jq '[.runs[0].results[] | select(has("suppressions") | not)]' "$SARIF_FILE" >"$RESULTS"

RISK=$(jq -r '.runs[0].properties.riskScore // 0' "$SARIF_FILE")
SESSIONS=$(jq -r '.runs[0].properties.sessionsScanned // 0' "$SARIF_FILE")
COUNT=$(jq -r 'length' "$RESULTS")
ERRORS=$(jq -r '[.[] | select(.level == "error")] | length' "$RESULTS")
WARNINGS=$(jq -r '[.[] | select(.level == "warning")] | length' "$RESULTS")
NOTES=$(jq -r '[.[] | select(.level == "note")] | length' "$RESULTS")

{
  echo "sarif-file=$SARIF_FILE"
  echo "exit-code=$CODE"
  echo "risk-score=$RISK"
  echo "findings-count=$COUNT"
  echo "skipped=false"
} >>"${GITHUB_OUTPUT:-/dev/null}"

if [ "${INPUT_JOB_SUMMARY:-true}" = "true" ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## Skarn AI-session scan"
    echo
    echo "Scanned **${SESSIONS}** AI coding-assistant session(s). Risk score **${RISK}/100**."
    echo
    echo "| Severity | Findings |"
    echo "| --- | --- |"
    echo "| error (high/critical) | ${ERRORS} |"
    echo "| warning (medium) | ${WARNINGS} |"
    echo "| note (low) | ${NOTES} |"
    echo
    if [ "$COUNT" -gt 0 ]; then
      SUMMARY_CAP=100
      echo "| Level | Rule | Finding | Session |"
      echo "| --- | --- | --- | --- |"
      jq -r --argjson cap "$SUMMARY_CAP" '
        .[:$cap][]
        | [.level, .ruleId, (.message.text | gsub("[|\r\n\t]"; " ")), (.locations[0].physicalLocation.artifactLocation.uri // "")]
        | @tsv' "$RESULTS" |
        while IFS=$'\t' read -r level rule msg uri; do
          echo "| ${level} | ${rule} | ${msg} | \`${uri##*/}\` |"
        done
      if [ "$COUNT" -gt "$SUMMARY_CAP" ]; then
        echo
        echo "_Showing the first ${SUMMARY_CAP} of ${COUNT} findings; the full set is in the SARIF report (\`${SARIF_FILE}\`)._"
      fi
    else
      echo "No findings."
    fi
  } >>"$GITHUB_STEP_SUMMARY"
fi

if [ "${INPUT_ANNOTATIONS:-true}" = "true" ] && [ "$COUNT" -gt 0 ]; then
  ANNOTATE_CAP=50
  emitted=0
  while IFS=$'\t' read -r level rule msg; do
    if [ "$emitted" -ge "$ANNOTATE_CAP" ]; then
      log "annotation cap ${ANNOTATE_CAP} reached; $((COUNT - ANNOTATE_CAP)) further finding(s) are in the SARIF report and job summary only"
      break
    fi
    case "$level" in
      error) cmd=error ;;
      warning) cmd=warning ;;
      *) cmd=notice ;;
    esac
    printf '::%s title=Skarn %s::%s\n' "$cmd" "$rule" "$msg"
    emitted=$((emitted + 1))
  done < <(jq -r '.[] | [.level, .ruleId, (.message.text | gsub("[\r\n]"; " ") | gsub("::"; ":"))] | @tsv' "$RESULTS")
fi

log "risk ${RISK}/100, ${COUNT} finding(s) (${ERRORS} error, ${WARNINGS} warning, ${NOTES} note); SARIF at ${SARIF_FILE}"

if [ "${INPUT_SOFT_FAIL:-false}" = "true" ]; then
  log "soft-fail is on; not failing the job (scan exit code ${CODE})"
  exit 0
fi
exit "$CODE"
