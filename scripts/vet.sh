#!/usr/bin/env bash
set -euo pipefail

log() {
  local line="${1//$'\r'/ }"
  printf 'skarn-action: %s\n' "${line//$'\n'/ }" >&2
}
fail() { log "$1"; exit 1; }

MIN_RELEASE=0.37.0
OUT="${GITHUB_OUTPUT:-/dev/null}"
SOFT_FAIL="${INPUT_SOFT_FAIL:-false}"
THRESHOLD="${INPUT_VET_FAIL_ON_SEVERITY:-}"
VET_SARIF="${INPUT_VET_SARIF_FILE:-skarn-vet-results.sarif}"
CHECK_SARIF="${INPUT_SARIF_FILE:-skarn-results.sarif}"

escape_data() {
  local s="$1"
  s="${s//%/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

annotate() {
  printf '::%s title=Skarn vet::%s\n' "$1" "$(escape_data "$2")"
}

replay_inert() {
  [ -s "$1" ] || return 0
  local token
  token="skarn-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  printf '::stop-commands::%s\n' "$token"
  cat "$1"
  printf '\n::%s::\n' "$token"
}

resolve_links() {
  local path="$1" hops=0 target
  while [ -L "$path" ] && [ "$hops" -lt 16 ]; do
    target="$(readlink -- "$path")"
    case "$target" in
      /*) path="$target" ;;
      *) path="$(dirname -- "$path")/$target" ;;
    esac
    hops=$((hops + 1))
  done
  [ ! -L "$path" ] || return 1
  printf '%s' "$path"
}

inside_checkout() {
  [ "$(git -c safe.directory='*' rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ]
}

physical_path() {
  local dir base
  dir="$(dirname -- "$1")"
  base="$(basename -- "$1")"
  dir="$(cd -P -- "$dir" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s' "$dir" "$base"
}

case "$THRESHOLD" in
  "" | low | medium | high | critical) ;;
  *) fail "vet-fail-on-severity must be low, medium, high, critical or empty (got '$THRESHOLD')" ;;
esac

case "$VET_SARIF" in
  *$'\n'* | *$'\r'*) fail "vet-sarif-file must not contain a line break" ;;
  *.sarif) ;;
  *) fail "vet-sarif-file must name a .sarif file (got '$VET_SARIF')" ;;
esac
if [ -e "$VET_SARIF" ] || [ -L "$VET_SARIF" ]; then
  fail "vet-sarif-file already exists ($VET_SARIF); name a path that does not exist yet, so the report never replaces another file"
fi
DEST="$(physical_path "$VET_SARIF")" || fail "the directory of vet-sarif-file does not exist ($VET_SARIF)"
CHECK_RESOLVED="$(resolve_links "$CHECK_SARIF")" || fail "sarif-file is a chain of more than 16 symlinks ($CHECK_SARIF); the vet step cannot prove its report path differs"
if CHECK_DEST="$(physical_path "$CHECK_RESOLVED")" && [ "$CHECK_DEST" = "$DEST" ]; then
  fail "vet-sarif-file and sarif-file name the same file ($VET_SARIF); give the vet report its own path"
fi

inside_checkout || fail "the vet step runs in $(pwd -P), which is not inside a git checkout, so it would vet no repository; run actions/checkout without a path input before this Action"

BIN="${INPUT_SKARN_BIN:-}"
[ -n "$BIN" ] || fail "the skarn binary was not resolved: the scan step stopped before it found or downloaded skarn, so the vet step cannot run; see the scan step's error above"
[ -x "$BIN" ] || fail "the resolved skarn binary is not executable ($BIN)"

run_skarn() { env -u SKARN_LICENSE "$BIN" "$@"; }

help_status=0
help_text="$(run_skarn vet --help 2>&1)" || help_status=$?
case "$help_status:$help_text" in
  0:*--project-only*) ;;
  *)
    version_text="$(run_skarn --version 2>/dev/null || echo skarn)"
    version_text="${version_text//$'\r'/ }"
    version_text="${version_text//$'\n'/ }"
    msg="this skarn binary ($version_text) has no 'vet --project-only'; the vet step needs skarn ${MIN_RELEASE} or later, so set the version input to ${MIN_RELEASE} or later or install a newer skarn"
    annotate error "$msg"
    fail "$msg"
    ;;
esac

REPORT="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skarn-vet-report.XXXXXX")"
RESULTS="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skarn-vet-results.XXXXXX")"
VET_ERR="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skarn-vet-stderr.XXXXXX")"
SUMMARY_BODY="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skarn-vet-summary.XXXXXX")"
ANNOTATIONS="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skarn-vet-annotations.XXXXXX")"
STAGE=""
trap 'rm -f "$REPORT" "$RESULTS" "$VET_ERR" "$SUMMARY_BODY" "$ANNOTATIONS" ${STAGE:+"$STAGE"}' EXIT

ARGS=(vet --project-only --format sarif --fail-on-scan-error)
[ -n "$THRESHOLD" ] && ARGS+=(--fail-on-severity "$THRESHOLD")

log "running: skarn ${ARGS[*]}"
set +e
run_skarn "${ARGS[@]}" >"$REPORT" 2>"$VET_ERR"
CODE=$?
set -e
echo "vet-exit-code=$CODE" >>"$OUT"
replay_inert "$VET_ERR"

expected=false
case "$CODE" in
  0 | 6) expected=true ;;
  1) [ -n "$THRESHOLD" ] && expected=true ;;
esac
if [ "$expected" != "true" ]; then
  msg="unexpected skarn vet exit $CODE; the vet step fails on it whatever soft-fail says"
  annotate error "$msg"
  fail "$msg"
fi

valid_report() {
  jq -s -e '
    def optional_string: . == null or type == "string";
    def location_ok: type == "object" and ((.physicalLocation.artifactLocation.uri) | optional_string);
    def result_ok: type == "object" and (.ruleId | type == "string") and (.message | type == "object") and (.message.text | type == "string")
      and (.level | optional_string)
      and (.properties == null or (.properties | type == "object" and (.severity | optional_string)))
      and (.locations == null or (.locations | type == "array" and all(.[]; location_ok)));
    try (length == 1 and (.[0] | type == "object" and .version == "2.1.0" and (.runs | type == "array" and length == 1)
      and (.runs[0] | type == "object" and .tool.driver.name == "skarn"
        and (.properties == null or (.properties | type == "object" and ((.configFilesRead == null) or (.configFilesRead | type == "number"))))
        and (.results | type == "array" and all(.[]; result_ok))))) catch false' "$1" >/dev/null 2>&1
}

if valid_report "$REPORT"; then
  :
elif [ "$CODE" = "6" ] && [ ! -s "$REPORT" ]; then
  msg="skarn vet could not complete (exit 6) and wrote no report; its own message above names the cause"
  if [ "$SOFT_FAIL" = "true" ]; then
    annotate warning "$msg"
    log "soft-fail is on; not failing the job (vet exit 6)"
    exit 0
  fi
  annotate error "$msg"
  log "$msg"
  exit 6
else
  fail "skarn vet did not produce a valid SARIF report (exit ${CODE}, $(wc -c <"$REPORT" | tr -d ' ') bytes); the wrapper does not print a report it could not validate"
fi

jq '.runs[0].results' "$REPORT" >"$RESULTS"
COUNT=$(jq -r 'length' "$RESULTS")
ERRORS=$(jq -r '[.[] | select(.level == "error")] | length' "$RESULTS")
WARNINGS=$(jq -r '[.[] | select(.level == "warning")] | length' "$RESULTS")
NOTES=$(jq -r '[.[] | select(.level != "error" and .level != "warning")] | length' "$RESULTS")
FILES=$(jq -r '.runs[0].properties.configFilesRead // 0' "$REPORT")
AT_THRESHOLD=0
if [ -n "$THRESHOLD" ]; then
  AT_THRESHOLD=$(jq -r --arg t "$THRESHOLD" '
    def rank: {"low": 1, "medium": 2, "high": 3, "critical": 4}[ascii_downcase] // 0;
    [.[] | select(((.properties.severity // "") | tostring | rank) >= ($t | rank))] | length' "$RESULTS")
fi

SUMMARY_CAP=100
{
  echo
  echo "## Skarn assistant config vet"
  echo
  if [ "$CODE" = "6" ]; then
    echo "Vetting was incomplete: a config file exists and was not read or not fully scanned, and the step log names it. This report is kept at \`${VET_SARIF}\` and is not offered for upload."
    echo
  fi
  echo "Vetted **${FILES}** assistant config file(s) in this repository."
  echo
  echo "| Severity | Findings |"
  echo "| --- | --- |"
  echo "| error (high/critical) | ${ERRORS} |"
  echo "| warning (medium) | ${WARNINGS} |"
  echo "| note (low) | ${NOTES} |"
  echo
  if [ "$COUNT" -gt 0 ]; then
    echo "| Level | Rule | Finding | File |"
    echo "| --- | --- | --- | --- |"
    jq -r --argjson cap "$SUMMARY_CAP" '
      def cell: tostring | gsub("[|\r\n\t`]"; " ");
      def text: cell | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;") | gsub("(?<c>[\\\\*_\\[\\]()!~#:.@])"; "\\\(.c)");
      .[:$cap][]
      | "| \(.level // "" | cell) | \(.ruleId // "" | cell) | \(.message.text // "" | text) | `\(.locations[0].physicalLocation.artifactLocation.uri // "" | cell)` |"' "$RESULTS"
    if [ "$COUNT" -gt "$SUMMARY_CAP" ]; then
      echo
      echo "_Showing the first ${SUMMARY_CAP} of ${COUNT} findings; the full set is in the SARIF report (\`${VET_SARIF}\`)._"
    fi
  else
    echo "No findings."
  fi
} >"$SUMMARY_BODY"

ANNOTATE_CAP=50
jq -r --argjson cap "$ANNOTATE_CAP" '
  def data: tostring | gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  def prop: data | gsub(":"; "%3A") | gsub(","; "%2C");
  .[:$cap][]
  | (if .level == "error" then "error" elif .level == "warning" then "warning" else "notice" end) as $cmd
  | "::\($cmd) title=\(("Skarn " + (.ruleId // "" | tostring)) | prop)::\(.message.text // "" | data)"' "$RESULTS" >"$ANNOTATIONS"

STAGE="$(mktemp "$(dirname -- "$DEST")/.skarn-vet-report.XXXXXX")" || fail "could not stage the vet report next to $VET_SARIF"
if ! cat "$REPORT" >"$STAGE" || ! chmod 644 "$STAGE" || ! ln -- "$STAGE" "$VET_SARIF" 2>/dev/null; then
  fail "could not write the vet report to $VET_SARIF; a file may have appeared there while vet ran, and it is never replaced"
fi
if [ -L "$VET_SARIF" ] || [ ! -f "$VET_SARIF" ] || ! [ "$STAGE" -ef "$VET_SARIF" ]; then
  stray="$VET_SARIF/$(basename -- "$STAGE")"
  if [ "$stray" -ef "$STAGE" ]; then rm -f -- "$stray"; fi
  fail "could not write the vet report to $VET_SARIF; a directory appeared there while vet ran, and the report is never written into it"
fi
rm -f "$STAGE"
STAGE=""

echo "vet-findings-count=$COUNT" >>"$OUT"
if [ "$CODE" != "6" ]; then
  echo "vet-sarif-file=$VET_SARIF" >>"$OUT"
fi

if [ "${INPUT_JOB_SUMMARY:-true}" = "true" ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$SUMMARY_BODY" >>"$GITHUB_STEP_SUMMARY"
fi

if [ "${INPUT_ANNOTATIONS:-true}" = "true" ] && [ "$COUNT" -gt 0 ]; then
  cat "$ANNOTATIONS"
  if [ "$COUNT" -gt "$ANNOTATE_CAP" ]; then
    log "annotation cap ${ANNOTATE_CAP} reached; $((COUNT - ANNOTATE_CAP)) further finding(s) are in the SARIF report and job summary only"
  fi
fi

log "vetted ${FILES} config file(s): ${COUNT} finding(s) (${ERRORS} error, ${WARNINGS} warning, ${NOTES} note); SARIF at ${VET_SARIF}"

step_level=error
[ "$SOFT_FAIL" = "true" ] && step_level=warning

case "$CODE" in
  0)
    exit 0
    ;;
  1)
    annotate "$step_level" "skarn vet found ${AT_THRESHOLD} finding(s) at or above ${THRESHOLD} in this repository's assistant config"
    if [ "$SOFT_FAIL" = "true" ]; then
      log "soft-fail is on; not failing the job (vet exit 1)"
      exit 0
    fi
    exit 1
    ;;
  6)
    annotate "$step_level" "vetting was incomplete: a config file exists and was not read or not fully scanned (skarn vet names it in the step log); the report at ${VET_SARIF} is not offered for upload"
    if [ "$SOFT_FAIL" = "true" ]; then
      log "soft-fail is on; not failing the job (vet exit 6)"
      exit 0
    fi
    exit 6
    ;;
esac
