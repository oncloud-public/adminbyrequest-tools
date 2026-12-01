# ABR Seat Reclaim

License-aware cleanup for Admin By Request. It reads your **license usage** and,
**only when a seat pool is near its limit**, frees just enough seats by removing
the oldest devices that are genuinely offline — confirmed against the Events and
Audit log before anything is deleted.

> **Not an official Admin By Request product.** Built and maintained by
> [OnCloud](https://www.oncld.io), an Admin By Request partner.

## Why

ABR already auto-removes devices after ~60 days, so deleting devices for tidiness
is pointless. The one real reason to remove a stale device early is to **free a
license seat** when you're close to the cap. This tool does that — and nothing
when you have headroom.

## What it does

1. **`GET /whoami`** → workstation & server **seats, usage and expiry**.
2. For each pool, if **usage ≥ `-ThresholdPercent`** (default 85%), works out how
   many seats to free to get back under the threshold — **only as needed**.
3. For a pool that's over, lists that pool's devices (by OS type) whose inventory
   date is older than `-Days`, **oldest first**, and confirms each is really
   offline: **no Events and no Audit log** entries in the last `-Days` days.
4. Selects **just enough** confirmed-offline devices to get back under threshold.
5. With `-Delete`, removes them oldest-first (`DELETE /inventory/{id}`).

It also warns if a license expires within `-ExpiryWarnDays` (default 60).

If every pool is under the threshold, it prints the license status and stops —
**nothing is deleted**.

## Safety

- **Dry run by default** — reports only until you add `-Delete`.
- **Only as needed** — frees the minimum seats to drop under the threshold, no more.
- **Per pool** — workstation vs server are counted and reclaimed separately, so a
  full workstation pool never deletes a server (and vice-versa).
- **Cross-reference gate** — stale inventory alone never deletes; events *and*
  audit must also be quiet. A cross-check error keeps the device.
- **`-MaxDelete`** cap (default 25) unless `-Force`; `SupportsShouldProcess`
  (`-WhatIf` / per-device `-Confirm`).
- API key is never written to disk.

## Permissions

ABR tenant **API key** (portal: **Settings → Tenant Settings → Data → API Keys**;
that page also shows your regional prefix `dc1api`…`dc6api`). Needs Inventory,
Events, Audit log, and — for `-Delete` — inventory delete.

## Usage

```powershell
# License status + what WOULD be reclaimed if any pool is over 85%. Deletes nothing.
.\ABR-Seat-Reclaim.ps1 -ApiKey "$(pbpaste)"

# Env var instead of a prompt (handy, and avoids pasting into a hidden field)
$env:ABR_API_KEY = '<key>'; .\ABR-Seat-Reclaim.ps1

# Free just enough to get each pool under 90%, deleting oldest offline first
.\ABR-Seat-Reclaim.ps1 -ApiKey $key -ThresholdPercent 90 -Delete
```

### Key input (macOS/Linux)

The hidden prompt can be awkward to paste into. Easiest options:
- `-ApiKey "$(pbpaste)"` — copy the key first, it's read from the clipboard.
- `$env:ABR_API_KEY = '<key>'` once per shell, then run with no `-ApiKey`.

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-ApiKey` | prompt / `$env:ABR_API_KEY` | ABR tenant API key. |
| `-ApiPrefix` | `dc1api` | Regional host (dc1=EU/NL, dc2=US East, dc3=UK, dc4=EU/DE, dc5=US West, dc6=Asia). |
| `-ThresholdPercent` | `85` | Reclaim kicks in when a pool's usage reaches this %. |
| `-Days` | `30` | Must be quiet this long (inventory + events + audit) to be eligible. Min 7. |
| `-ExpiryWarnDays` | `60` | Warn if a license expires within this many days. |
| `-Delete` | off | Actually free the seats. Omit for a dry run. |
| `-MaxDelete` | `25` | Refuse to delete more than this unless `-Force`. |
| `-Force` | off | Skip per-device prompt and the cap. |
| `-OutputCsv` | auto | CSV path. |

## Output

- A **license status** line per pool: `used/seats (%)`, expiry and days remaining.
- When a pool is over threshold: the devices selected to reclaim (pool, id, name,
  last inventory date, days, reason), a CSV, and an on-screen plan.

## API reference

Auth header `apikey: <GUID>`. Verified against the ABR public API and the
community module [`colombeen/AdminByRequest`](https://github.com/colombeen/AdminByRequest).

| Call | Purpose |
|------|---------|
| `GET /whoami` | `workstationSeats/Usage/ExpiryDate`, `serverSeats/Usage/ExpiryDate`, `tenantName` |
| `GET /inventory` | devices (+ `operatingSystem.type` → pool) |
| `GET /computers/{name}/events` | recent events |
| `GET /computers/{name}/auditlog` | recent audit entries |
| `DELETE /inventory/{id}` | remove one device |

## License

[MIT](../LICENSE) © OnCloud Ltd. Provided as is, without warranty of any kind.
