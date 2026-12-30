# How to check if your fleet's ELDs are on the FMCSA revoked list

If an ELD model is removed from FMCSA's registered list, carriers using it have to switch to a compliant device. FMCSA publishes two official lists:

- Registered ELDs: https://eld.fmcsa.dot.gov/List
- Revoked ELDs: https://eld.fmcsa.dot.gov/List/Revoked

Both pages have a spreadsheet download. Checking a whole fleet by hand against them is slow, and the lists change, so a check done once can go out of date. This repository shows how to check a fleet with the Apify actor [FMCSA ELD List](https://apify.com/cleanfeed-data/fmcsa-eld-devices), and includes a GitHub Actions workflow that repeats the check every week.

Disclosure: CleanFeed Data built this actor. It only reads FMCSA's own public spreadsheet downloads (one request per list). It needs no FMCSA API key and no login. This repository is not affiliated with or endorsed by FMCSA or the U.S. Department of Transportation.

## How often do the lists change?

The official downloads dated Dec 29, 2026 contained:

- Registered list (`ELD_RegisteredDevice_List_Dec_29_2026.xls`): 808 devices
- Revoked list (`ELD_RevokedDevice_List_Dec_29_2026.xls`): 515 devices, 262 revoked by FMCSA and 253 self-revoked by the maker
- 11 devices on the revoked list have a revocation date in December 2026: 10 revoked by FMCSA on Dec 15, and 1 self-revoked on Dec 1

On Dec 15, 2026, FMCSA announced that it had removed 10 devices from the registered list. The announcement says motor carriers have up to 60 days to replace those revoked ELDs with a compliant ELD, and that they must replace them "before February 14, 2027" ([FMCSA safety bulletin, Dec 15, 2026](https://www.fmcsa.dot.gov/newsroom/fmcsa-removes-10-devices-list-registered-electronic-logging-devices-0)). That date applies to the devices named in that announcement. Check FMCSA's notices for the deadline that applies to any other revoked device.

Because devices are added, revoked and edited over time, it is worth checking more than once.

## Step 1: list your devices

Write down the ELD identifier for each device in your fleet. It is the 6-character code shown on the registered list. A model number or device name also works, but the identifier gives an exact match.

## Step 2: run the Fleet ELD check

Open the actor, put your devices in "Fleet ELD check", one per line, and start it. As JSON input:

```json
{
  "checkDevices": ["SPE777", "MGNHOS", "EXAMPLE-ELD-ID-001"]
}
```

The actor downloads both official lists and returns one row per entry. To also see whether a checked device's listing changed since the previous run, add change tracking and a state store name of your choice:

```json
{
  "checkDevices": ["SPE777", "MGNHOS", "EXAMPLE-ELD-ID-001"],
  "trackChanges": true,
  "stateStoreName": "my-fleet-eld-check"
}
```

## Step 3: read the result

This is what that input returned on Dec 29, 2026 (live FMCSA data, actor build 1.1.3):

| checkQuery | checkStatus | matchType | registeredMatches | revokedMatches | latestRevocationDate | changeStatus |
|---|---|---|---|---|---|---|
| SPE777 | revoked | exact | 0 | 1 | 2026-12-15 | baseline |
| MGNHOS | registered | exact | 2 | 0 | | baseline |
| EXAMPLE-ELD-ID-001 | not-found | none | 0 | 0 | | baseline |

Each row also has a "matches" array with the official details. For SPE777:

```json
{
  "companyName": "Secure Path INC",
  "deviceName": "SECURE PATH ELD",
  "modelNumber": "SECURE1",
  "eldIdentifier": "SPE777",
  "revocationDate": "2026-12-15",
  "revocationType": "fmcsa-revoked"
}
```

Fields on each fleet-check row:

| Field | Meaning |
|---|---|
| `checkQuery` | What you entered |
| `checkStatus` | `registered`, `revoked` (removed by FMCSA), `self-revoked` (withdrawn by the maker), `registered-and-revoked` (some matching versions are on each list), or `not-found` |
| `matchType` | `exact` (ELD identifier or model number), `text` (name contains your text), or `none` |
| `registeredMatches`, `revokedMatches` | How many official rows matched on each list |
| `latestRevocationDate`, `daysSinceLatestRevocation` | Most recent revocation date among matching revoked rows |
| `matches` | Up to 20 matching official rows |
| `changeStatus` | Only when `trackChanges` is on: `baseline` on the first run, then `unchanged`, `added`, `changed`, `removed`, a combination such as `changed+removed`, `not-found`, or `not-compared` |
| `dataSource` | `live`, or a saved-copy value if the FMCSA site was unavailable |

`EXAMPLE-ELD-ID-001` is a placeholder, not a real device. A `not-found` result usually means a typo or a name that does not match the published text, so check that entry on the official page. `baseline` means this was the first change-tracking run for that state store; later runs compare against it.

## Step 4: run it every week with GitHub Actions

This repository includes `.github/workflows/weekly-eld-check.yml`. It runs every Monday and can also be started by hand. It reads your fleet from `fleet.json`, calls the actor through the Apify API with change tracking on, writes a table to the workflow run's summary, and fails the job if any entry is on the revoked list, is not found, has a changed listing, or was checked against a saved copy instead of live FMCSA data.

1. Choose "Use this template" to create your own copy (or copy `scripts/check-fleet.sh` and the workflow into your own repository). Make the copy private if you do not want your fleet list and results to be public.
2. Copy `fleet.example.json` to `fleet.json` and replace the placeholder entries with your ELD identifiers:

   ```json
   [
     "EXAMPLE-ELD-ID-001",
     "EXAMPLE-MODEL-XYZ",
     "Example ELD Device Name"
   ]
   ```

   A `fleet.json` that is an object with a `checkDevices` array, like the actor input above, also works.
3. In the repository settings, add an Actions secret named `APIFY_TOKEN` with your Apify API token. Do not put the token in any file.
4. Open the Actions tab, choose "Weekly FMCSA ELD check", and run it once. The first run saves a baseline for change tracking.

The script can also run on your own computer:

```bash
cp fleet.example.json fleet.json   # then edit fleet.json
bash scripts/check-fleet.sh
```

(Set `APIFY_TOKEN` in your shell environment first. The script needs `curl` and `jq`.)

Exit codes: `0` means every entry is registered and unchanged, `1` means at least one entry needs attention, and `2` means the check could not run (missing file, bad input, or API error). Set `FAIL_ON_NOT_FOUND=false` if entries that match nothing should be listed but not fail the job.

Change tracking compares against the lists saved by the previous live run that used the same state store. The workflow uses the store name `github-fmcsa-eld-revoked-check`; change `STATE_STORE_NAME` if you run other change-tracking jobs on the same Apify account.

You can also schedule the actor inside Apify and connect the run to an email, Slack or webhook integration.

## Cost

The actor charges $0.005 per run plus $0.0005 per row, so a 10-device check is about $0.01. Check the actor page for current pricing.

## Caveats

- FMCSA's spreadsheets do not include device images, manuals or registration dates, so the actor leaves those blank.
- The official FMCSA pages are the source of truth. The output is a snapshot from the moment of the run.
- This is not legal advice. If a device you use is revoked, follow FMCSA's guidance on the revoked list page and in FMCSA's notices.

## License

MIT. See [LICENSE](LICENSE).
