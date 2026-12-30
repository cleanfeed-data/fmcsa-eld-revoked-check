#!/usr/bin/env bash
# Check a fleet's ELDs against the official FMCSA registered and revoked lists
# using the Apify actor cleanfeed-data/fmcsa-eld-devices (Fleet ELD check mode).
#
# Needs: APIFY_TOKEN (an Apify API token), curl, jq.
# Optional environment variables:
#   FLEET_FILE        fleet list to read (default: fleet.json)
#   STATE_STORE_NAME  named Apify key-value store used for change tracking
#                     (default: github-fmcsa-eld-revoked-check)
#   FAIL_ON_NOT_FOUND true (default) fails the check when an entry matches nothing
#   APIFY_API_BASE    default https://api.apify.com/v2
#
# Exit codes: 0 = every entry registered and nothing changed,
#             1 = at least one entry needs attention,
#             2 = setup or API error (the check did not complete).
set -euo pipefail

ACTOR="cleanfeed-data~fmcsa-eld-devices"
API="${APIFY_API_BASE:-https://api.apify.com/v2}"
FLEET_FILE="${FLEET_FILE:-fleet.json}"
STATE_STORE_NAME="${STATE_STORE_NAME:-github-fmcsa-eld-revoked-check}"
FAIL_ON_NOT_FOUND="${FAIL_ON_NOT_FOUND:-true}"

die() { echo "ERROR: $*" >&2; exit 2; }

command -v curl >/dev/null || die "curl is not installed"
command -v jq >/dev/null || die "jq is not installed"
[ -n "${APIFY_TOKEN:-}" ] || die "APIFY_TOKEN is not set"
[ -f "$FLEET_FILE" ] || die "$FLEET_FILE not found. Copy fleet.example.json to fleet.json and list your ELDs."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Accept either a plain JSON array of strings, or an object { "checkDevices": [...] }.
jq -e '
  (if type == "array" then . elif type == "object" then .checkDevices else null end) as $d
  | if ($d | type) != "array" then error("expected a JSON array, or an object with a checkDevices array")
    elif ($d | length) == 0 then error("the fleet list is empty")
    elif ($d | length) > 1000 then error("the fleet list has more than 1000 entries")
    elif any($d[]; type != "string" or (gsub("^\\s+|\\s+$"; "") == "")) then error("every entry must be a non-empty string")
    else { checkDevices: $d, trackChanges: true }
    end
' "$FLEET_FILE" > "$work/input.json" 2> "$work/jq.err" \
  || die "$FLEET_FILE is not a valid fleet list: $(tr -d '\n' < "$work/jq.err")"
jq --arg s "$STATE_STORE_NAME" '. + {stateStoreName: $s}' "$work/input.json" > "$work/input2.json"
mv "$work/input2.json" "$work/input.json"
checked="$(jq '.checkDevices | length' "$work/input.json")"

# Send the token in a header read from stdin so it never appears in the process list.
api() { # method url [curl args...]
  local method="$1" url="$2"; shift 2
  printf 'Authorization: Bearer %s\n' "$APIFY_TOKEN" \
    | curl -sS --fail-with-body -X "$method" -H @- -H 'Content-Type: application/json' "$@" "$url"
}

echo "Starting Fleet ELD check for $checked entr$( [ "$checked" = 1 ] && echo y || echo ies ) from $FLEET_FILE ..."
api POST "$API/acts/$ACTOR/runs?waitForFinish=60" --data @"$work/input.json" > "$work/run.json" \
  || die "could not start the actor run: $(jq -r '.error.message // empty' "$work/run.json" 2>/dev/null)"

run_id="$(jq -r '.data.id // empty' "$work/run.json")"
[ -n "$run_id" ] || die "unexpected response when starting the run"
for _ in $(seq 1 20); do
  status="$(jq -r '.data.status' "$work/run.json")"
  case "$status" in READY|RUNNING) ;; *) break ;; esac
  sleep 10
  api GET "$API/actor-runs/$run_id?waitForFinish=60" > "$work/run.json" || die "could not read run $run_id"
done
status="$(jq -r '.data.status' "$work/run.json")"
dataset_id="$(jq -r '.data.defaultDatasetId' "$work/run.json")"
echo "Run $run_id finished with status $status."
[ "$status" = "SUCCEEDED" ] || die "run $run_id did not succeed (status $status)"

api GET "$API/datasets/$dataset_id/items?format=json&clean=true" > "$work/items.json" \
  || die "could not read dataset $dataset_id"
jq -e 'type == "array"' "$work/items.json" >/dev/null || die "unexpected dataset response"
rows="$(jq 'length' "$work/items.json")"
[ "$rows" -gt 0 ] || die "the run returned no rows"

# Classify each checked ELD.
jq --argjson failNotFound "$([ "$FAIL_ON_NOT_FOUND" = true ] && echo true || echo false)" '
  def changed: (.changeStatus // "") | test("(^|\\+)(added|changed|removed)(\\+|$)");
  map(
    . as $r
    | ([
        (if ($r.checkStatus == "revoked" or $r.checkStatus == "self-revoked" or $r.checkStatus == "registered-and-revoked")
           then "on revoked list (" + $r.checkStatus + ")" else empty end),
        (if ($r.checkStatus == "not-found" and $failNotFound) then "not found on either list" else empty end),
        (if ($r | changed) then "listing changed since previous run (" + $r.changeStatus + ")" else empty end),
        (if ($r.dataSource // "live") != "live" then "saved copy used, not live FMCSA data" else empty end),
        (if ($r.changeStatus // "") == "not-compared" then "changes not compared" else empty end)
      ]) as $reasons
    | {
        query: $r.checkQuery,
        status: $r.checkStatus,
        matchType: ($r.matchType // ""),
        changeStatus: ($r.changeStatus // ""),
        latestRevocationDate: ($r.latestRevocationDate // ""),
        dataSource: ($r.dataSource // ""),
        reasons: $reasons
      }
  )
' "$work/items.json" > "$work/classified.json"

attention="$(jq '[.[] | select(.reasons | length > 0)] | length' "$work/classified.json")"
baseline="$(jq '[.[] | select(.changeStatus == "baseline")] | length' "$work/classified.json")"

table() {
  echo "| ELD entered | Status | Match | Change since previous run | Latest revocation date | Needs attention |"
  echo "|---|---|---|---|---|---|"
  jq -r '.[] | "| \(.query) | \(.status) | \(.matchType) | \(if .changeStatus == "" then "-" else .changeStatus end) | \(if .latestRevocationDate == "" then "-" else .latestRevocationDate end) | \(if (.reasons | length) > 0 then (.reasons | join("; ")) else "no" end) |"' "$work/classified.json"
}

echo
table
echo
if [ "$baseline" -gt 0 ]; then
  echo "Note: this was the first change-tracking run for state store '$STATE_STORE_NAME' (baseline). Changes are reported from the next run."
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "## FMCSA ELD fleet check"
    echo
    if [ "$attention" -gt 0 ]; then
      echo "**$attention of $rows checked ELD(s) need attention.**"
    else
      echo "**All $rows checked ELD(s) are registered and unchanged.**"
    fi
    echo
    table
    echo
    if [ "$baseline" -gt 0 ]; then
      echo "First change-tracking run for this state store (baseline); changes are reported from the next run."
      echo
    fi
    echo "Apify run: \`$run_id\`. Source: [FMCSA registered ELDs](https://eld.fmcsa.dot.gov/List) and [FMCSA revoked ELDs](https://eld.fmcsa.dot.gov/List/Revoked). Always confirm on the official lists."
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "run_id=$run_id"
    echo "attention=$attention"
  } >> "$GITHUB_OUTPUT"
fi

if [ "$attention" -gt 0 ]; then
  echo "$attention of $rows checked ELD(s) need attention. Confirm on https://eld.fmcsa.dot.gov/List and https://eld.fmcsa.dot.gov/List/Revoked."
  exit 1
fi
echo "All $rows checked ELD(s) are registered and unchanged."
