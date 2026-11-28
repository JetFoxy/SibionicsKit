# Hardware validation

**This file is a template until the repository owner fills it in. No row has been run.**
Every cell below reads `Not run`. A variant stays experimental (`isHardwareVerified == false`)
until its own row records a `Pass` in every column. The repository stays a prerelease until
then; do not tag a release on the strength of the simulator suite.

The kit has no hardware verification yet. Nothing in this file is a claim about accuracy,
lifetime in service, or vendor support.

## Matrix

Columns: setup, first reading, 24 h run, airplane-mode reconnect, app restart with state
restoration, sensor end, firmware, runner. A cell records `Pass`, `Fail`, `Not run` or
`Unsupported`, with a one-line note where a failure needs explaining.

| Variant | Setup | First reading | 24 h run | Airplane-mode reconnect | App restart with state restoration | Sensor end | Firmware | Runner |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| GS1 EU (`eu`) | Not run | Not run | Not run | Not run | Not run | Not run | Not run | Not run |
| Hematonix (`hematonix`) | Not run | Not run | Not run | Not run | Not run | Not run | Not run | Not run |
| GS1 CN (`chinese`) | Not run | Not run | Not run | Not run | Not run | Not run | Not run | Not run |
| SiBionics 2 (`sibionics2`) | Not run | Not run | Not run | Not run | Not run | Not run | Not run | Not run |
| GS3 (`gs3`) | Not run | Not run | Not run | Not run | Not run | Not run | Not run | Not run |

`Unsupported` is the record for a variant that cannot resolve its Bluetooth address through
GATT. That is a result, not something to patch with private API.

## How to run a row

Run one variant at a time, on the owner's own sensor and phone, with a working alternative
CGM and a fingerstick meter available. Do not put sensor serials, batch numbers, Bluetooth
addresses or account details in this repository; keep them in a private notebook and record
only the variant, the dates and the pass/fail result here.

Record before starting:

- variant as the kit detects it after scanning, and what the label actually is (GS1 data
  matrix, or the QR/probe-code label for SiBionics 2);
- iOS version, phone model, and the host app build number;
- sensor insertion time.

What each column means:

1. **Setup** — scan the label, confirm the kit selected the expected variant, confirm the
   review screen shows the 120-minute warm-up, confirm no calibration step is offered, and
   confirm the sensor connects to the FF30 service. `Pass` means the sensor is paired and
   the app is waiting for the end of warm-up, not reporting a value.
2. **First reading** — after warm-up ends, a value appears within one reading interval
   (5 minutes) and continues at 5-minute spacing. Nothing is published during warm-up or
   while history is replaying. `Pass` means values arrive and no value arrived early.
3. **24 h run** — leave the app in normal use for 24 hours, including background time. Take
   the diagnostics export at the end. `Pass` means a sample roughly every 5 minutes with no
   gap longer than 10 minutes, no crash, and no repeated sample times in the host's glucose
   history.
4. **Airplane-mode reconnect** — with readings flowing, enable airplane mode for 10 minutes,
   then disable it. `Pass` means the kit reconnects within 5 minutes, replays the missing
   minutes, and does not duplicate the samples that were already delivered.
5. **App restart with state restoration** — force-quit the host app, relaunch it. `Pass`
   means the sensor is kept (no re-pairing, no new sensor record), the stored cursor is
   restored, the missing history is replayed, and the warm-up is not restarted.
6. **Sensor end** — plan the wear to reach the end of the official lifetime (14 days for GS1
   EU, Hematonix, GS1 CN and GS3; 22 days for SiBionics 2). `Pass` means lifetime progress
   reaches 100% / critical at the official lifetime, and no screen presents remaining wear,
   or wear already used, as longer than the official window. Record what the UI showed on the
   day after the official end. A `Fail` here is a release blocker.
   The manager's `hasSensorLife` guard uses the variant's longer `expectedLifetime`
   (23 days for SiBionics 2, plus 36 hours for GS3), so a sensor that keeps streaming is not
   cut off by the driver. That guard is internal and never displayed; the row judges the
   advertising, not the guard.
7. **Firmware** — the kit does not read a firmware string. Record what the sensor or its
   own app reports; if nothing is exposed, write `not exposed` rather than guessing.
8. **Runner** — a role, not a name: `owner`, or `owner + <role>` if someone else watched.
   No personal names, no device names.

Pass means every cell in the row says `Pass`. Anything else leaves the variant experimental.

### Where the evidence lives

- The kit's diagnostics ring: sensor settings → Diagnostics, last 200 lines, with a
  "Share diagnostics" button. Serial numbers and Bluetooth addresses are not logged; lines
  carry a hashed identifier.
- The unified log, same lines:
  `log stream --predicate 'subsystem == "SibionicsKit" && category == "cgm"'`.
- The host app's own CGM history (LoopKit) for duplicate and gap checks.
- The kit's persisted `rawState` and sample journal, if a row needs a deeper look.

Attach nothing from a real sensor to this repository. A support report may quote a
diagnostics export only after removing sensor identifiers and timestamps that identify the
wear.

## Upgrade path check

**Not run.** Steps 2 and 3 of the task brief (running rows on real hardware) were not
performed; no sensor was attached. The owner runs this on a device that already has an
active sensor from the previous SiBionics driver:

1. Install the new build over the old one and open the sensor settings.
2. Confirm the "restoring history" state appears and the cursor from the previous manager is
   present (the new manager keeps `SiBionicsCGMManager` as its identifier).
3. Confirm one live reading arrives after the replay.
4. Confirm the calibration-drop notice appeared once, with the first published reading, and
   that acknowledging it keeps it dismissed for that sensor.

Record the outcome in a dated note below the matrix. Until this is done, the upgrade path is
covered only by unit tests (`SibionicsStateTests`, `SibionicsSettingsViewModelTests`) and by
simulator runs.

## DIY ethics checklist

The checklist is the one from `AndroidAPS/docs/diy-ethics.md`, applied to this repository.
An item is `Pass` only with a file or test as evidence; anything that cannot be evidenced is
`Unverified`. Per the task brief, a `no` blocks release. `Unverified` is also not a pass: the
item must be closed before a public release, but it does not stop the repository from being
published read-only as a prerelease.

Result: **four of six checks pass on the shipped tree; two are `Unverified`.** The capture
origin needs the owner's attestation and the disclosure check is a release blocker. This is
consistent with the prerelease status.

| Check | Result | Evidence | Residual |
| --- | --- | --- | --- |
| Own-device captures only | Unverified | No third-party data is present: the only capture-like artifacts are `SibionicsCore/Tests/SibionicsCoreTests/Fixtures/v116a_startup.json` and `v115g_replay.json`, whose keys are `index`, `raw`, `temp`, `expectedMgdl` only, with no serial, address, account or name. Test files declare their serials and addresses as placeholders, and `SibionicsLogger` forbids serials and addresses by contract (callers log a hashed identifier, `SibionicsKit/SibionicsLogger.swift`). `NOTICE` states no vendor binaries are redistributed. | The tree does not record whose sensor produced the fixture numbers, so "own device" is an owner attestation, not evidence a test can produce. Required before release: the owner confirms in writing that every capture came from their own sensor and phone. |
| No vendor backend use | Pass | No networking in shipped code: no `URLSession`, `URLRequest`, `NWConnection`, `CFStream` or socket reference in `SibionicsKit/`, `SibionicsKitUI/`, `SibionicsKitPlugin/` or `SibionicsCore/Sources/`. All I/O is CoreBluetooth GATT (`SibionicsKit/SibionicsCentralTransport.swift`). There is no account, login or upload path. | None. |
| Honest BLE client | Pass | The kit is a direct GATT client of the sensor's FF30 service (`SibionicsCentralTransport.swift:10-12`); it does not present a user account and never contacts a vendor service. It identifies with the variant's application identifier in the local V120 handshake; those identifiers are protocol constants, documented in `NOTICE` under "Registration keys". | There is no vendor server to be honest to; the check reduces to "no impersonation of a user or cloud session", which holds. |
| Product-line constants only | Pass | Exactly five per-variant constants, no per-sensor values: `SibionicsVariant.appID` and `registrationKeyHex` (`SibionicsCore/Sources/SibionicsCore/Setup/SibionicsVariant.swift:25-48`), pinned by `SibionicsVariantTests.testVariantIDsMatchKotlin` and `testRegistrationKeysAreDistinct`. `NOTICE` records that these are vendor application identifiers, already public, not user secrets. | None. |
| No advertisement of wear extension | Pass | The settings screen shows the variant's **official** lifetime only (`SibionicsKitUI/SibionicsSettingsViewModel.swift:429-430, 568-569`). The reset copy states that wear past the official lifetime is unofficial and unsupported (`SibionicsKitUI/SibionicsSettingsView.swift:232`). Official lifetimes are pinned at 14/22 days by `SibionicsVariantTests.testLifetimes`. Every variant is still `isHardwareVerified == false`, and setup requires explicit confirmation. | `expectedLifetime` (23 days for SiBionics 2, +36 h for GS3) exists as an internal guard in `SibionicsCGMManager.hasSensorLife` and `SibionicsResetPolicy`; it is never displayed and never advertised. Documented here so it is not mistaken for a claim. |
| Coordinated disclosure | Unverified | No `SECURITY.md`, no disclosure address and no record of a vendor contact exists in the repository. | Blocks release. Before a public release, publish a disclosure contact and a stated intent to notify the vendor before publishing details of a protocol flaw. There is no evidence of a past coordinated disclosure, so this cannot be marked `Pass`. |

The checklist is applied to the shipped tree only. It does not validate the vendor
conversion pipeline's licence position; that is recorded separately in `NOTICE` and in
`SibionicsCore/Sources/SibionicsCore/Pipeline/Vendor/NOTICE`.

## Plugin note

The Loop plugin bundle has been load-tested in the iOS simulator only:
`SibionicsKitTests.testPluginAdvertisesSibionicsManager` reads the built `.loopplugin`,
checks the `LoopPluginBundleKey` keys, loads the principal class and asks it for the manager
type. That exercises bundle shape and class loading, not a real host on a device.

A real host load is still required: install the host app on a device, open the CGM picker,
select SiBionics, and confirm the plugin appears, the onboarding screen renders and the
settings screen opens. Record it with the first hardware row; until then the plugin is
simulator-verified only.
