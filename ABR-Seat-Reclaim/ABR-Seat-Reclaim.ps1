#Requires -Version 5.1
<#
.SYNOPSIS
  Admin By Request (ABR) license-aware seat reclaim. Reads license usage, and
  ONLY when a seat pool is near its limit, frees just enough seats by removing
  the oldest genuinely-offline devices - confirmed against Events and Audit log.

.DESCRIPTION
  Community tool by OnCloud (https://www.oncld.io). Not an official Admin By
  Request product.

  Why this exists: ABR already auto-removes devices after 60 days, so there is
  no reason to delete devices for tidiness. The only real reason to remove a
  stale device early is to FREE A LICENSE SEAT when you are close to the cap.
  This tool does exactly that, and nothing when you have headroom.

  Flow:
    1. GET /whoami -> workstation/server seats, usage and expiry.
    2. For each pool, if usage % >= -ThresholdPercent, work out how many seats
       to free to get back under the threshold ("only as needed").
    3. For a pool that needs reclaim, list that pool's devices whose inventory
       date is older than -Days, oldest first, and confirm each is really
       offline (no Events AND no Audit log entries in the last -Days days).
    4. Select just enough confirmed-offline devices to get back under threshold.
    5. With -Delete, remove them (oldest first), honouring -WhatIf/-Confirm,
       -MaxDelete and -Force.

  If no pool is over the threshold, it reports the license status and stops -
  nothing is deleted. Read-only by default (dry run) until you add -Delete.

  API basis (verified against the ABR public API + community module
  github.com/colombeen/AdminByRequest). Auth header: apikey: <GUID>.
    GET    /whoami                                  - seats, usage, expiry
    GET    /inventory          (take, startid)      - devices (+ OS type -> pool)
    GET    /computers/{name}/events   (startdate)   - recent events
    GET    /computers/{name}/auditlog (startdate)   - recent audit entries
    DELETE /inventory/{id}                          - remove one device

.PARAMETER ApiKey
  ABR tenant API key. If omitted, the script uses $env:ABR_API_KEY, else prompts
  (masked). Never hard-code or commit it. Tip on macOS/Linux you can pass
  -ApiKey "$(pbpaste)" to read it from the clipboard.

.PARAMETER ApiPrefix
  Regional host prefix: dc1api=EU/NL, dc2api=US East, dc3api=UK, dc4api=EU/DE,
  dc5api=US West, dc6api=Asia. Shown on the portal's API Keys page. Default dc1api.

.PARAMETER ThresholdPercent
  Reclaim kicks in for a pool only when its usage reaches this percent of seats.
  Default 85.

.PARAMETER Days
  A device must have no inventory, events or audit activity for at least this
  many days to be eligible for reclaim. Minimum 7, default 30 (comfortably
  before ABR's own 60-day auto-removal).

.PARAMETER ExpiryWarnDays
  Warn if a pool's license expires within this many days. Default 60.

.PARAMETER Delete
  Actually remove the selected devices. Without it, the script only reports.

.PARAMETER MaxDelete
  Safety cap on deletions per run unless -Force. Default 25.

.PARAMETER Force
  Skip the per-device prompt and the -MaxDelete cap.

.PARAMETER OutputCsv
  CSV report path. Default .\ABR-SeatReclaim-<tenant>-<timestamp>.csv

.EXAMPLE
  PS> .\ABR-Seat-Reclaim.ps1 -ApiKey "$(pbpaste)"
  License status + what WOULD be reclaimed if any pool is over 85%. Deletes nothing.

.EXAMPLE
  PS> .\ABR-Seat-Reclaim.ps1 -ApiKey $key -ThresholdPercent 90 -Delete
  Free just enough seats to drop each pool back under 90%, deleting oldest
  confirmed-offline devices first (prompts per device, capped at 25).

.NOTES
  Test on a test tenant first. OnCloud Ltd - MIT License. Provided as is.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
Param
(
    [string] $ApiKey,

    [ValidateSet('dc1api', 'dc2api', 'dc3api', 'dc4api', 'dc5api', 'dc6api')]
    [string] $ApiPrefix = 'dc1api',

    [ValidateRange(1, 100)]
    [int] $ThresholdPercent = 85,

    [ValidateRange(7, 3650)]
    [int] $Days = 30,

    [ValidateRange(1, 3650)]
    [int] $ExpiryWarnDays = 60,

    [switch] $Delete,

    [ValidateRange(1, 100000)]
    [int] $MaxDelete = 25,

    [switch] $Force,

    [string] $OutputCsv
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ApiKey) -and $env:ABR_API_KEY) { $ApiKey = $env:ABR_API_KEY }
if ([string]::IsNullOrWhiteSpace($ApiKey))
{
    $secureKey = Read-Host -Prompt 'ABR API key (input hidden)' -AsSecureString
    $ApiKey = [System.Net.NetworkCredential]::new('', $secureKey).Password
}
if ([string]::IsNullOrWhiteSpace($ApiKey)) { throw 'No API key provided.' }

$BaseUrl   = 'https://{0}.adminbyrequest.com' -f $ApiPrefix
$Cutoff    = (Get-Date).Date.AddDays(-$Days)
$CutoffStr = $Cutoff.ToString('yyyy-MM-dd')
$now       = Get-Date

function Invoke-Abr
{
    param(
        [Parameter(Mandatory)][string] $Path,
        [string] $Method = 'Get',
        [hashtable] $Filters
    )
    $headers = @{ apikey = $ApiKey }
    if ($Filters) { foreach ($fk in $Filters.Keys) { $headers[$fk] = [string]$Filters[$fk] } }
    # Assign then return, so callers can @()-wrap without collapsing arrays.
    $r = Invoke-RestMethod -Uri ($BaseUrl + $Path) -Headers $headers -Method $Method
    return $r
}

function Get-RecordDate
{
    param($Record)
    if ($null -eq $Record) { return $null }
    foreach ($p in 'inventoryDate', 'eventTimeUTC', 'eventTime', 'startTimeUTC', 'startTime', 'requestTime', 'time', 'date')
    {
        if ($Record.PSObject.Properties.Name -contains $p -and $Record.$p)
        {
            try { return [datetime]$Record.$p } catch { }
        }
    }
    return $null
}

function Get-DevicePool
{
    # Workstation | Server | Unknown, from the device's OS type/name.
    param($Device)
    $text = $null
    if ($Device.PSObject.Properties.Name -contains 'operatingSystem' -and $Device.operatingSystem)
    {
        $os = $Device.operatingSystem
        foreach ($p in 'type', 'name', 'platform')
        {
            if ($os.PSObject.Properties.Name -contains $p -and $os.$p) { $text = [string]$os.$p; break }
        }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return 'Unknown' }
    if ($text -match '(?i)server') { return 'Server' }
    return 'Workstation'
}

function Test-RecentActivity
{
    # $true if the device has >=1 record after the cutoff; $null on error.
    param([string] $ComputerName, [string] $Kind)  # 'events' | 'auditlog'
    $escaped = [System.Uri]::EscapeDataString($ComputerName)
    try
    {
        $res = Invoke-Abr -Path "/computers/$escaped/$Kind" -Filters @{ startdate = $CutoffStr; take = 1 }
        return (@($res).Count -gt 0)
    }
    catch
    {
        Write-Warning ("  cross-check '{0}' failed for '{1}': {2}" -f $Kind, $ComputerName, $_.Exception.Message)
        return $null
    }
}

Write-Host ''
Write-Host '=== Admin By Request - License Seat Reclaim (OnCloud) ===' -ForegroundColor Cyan
Write-Host ("Host: {0}   Reclaim threshold: {1}%   Staleness: {2} days" -f $BaseUrl, $ThresholdPercent, $Days)
if (-not $Delete) { Write-Host 'Mode: DRY RUN (no deletions). Add -Delete to free seats.' -ForegroundColor Yellow }
else              { Write-Host 'Mode: DELETE enabled.' -ForegroundColor Red }
Write-Host ''

# --- License status from /whoami --------------------------------------------
$who = @(Invoke-Abr -Path '/whoami')[0]
$tenantName = if ($who.PSObject.Properties.Name -contains 'tenantName' -and $who.tenantName) { [string]$who.tenantName } else { 'tenant' }
Write-Host ("Tenant: {0}" -f $tenantName) -ForegroundColor Green

function Get-PoolStatus
{
    param($Who, [string] $SeatsField, [string] $UsageField, [string] $ExpiryField, [string] $Label)
    $seats  = if ($Who.PSObject.Properties.Name -contains $SeatsField) { [int]$Who.$SeatsField } else { 0 }
    $usage  = if ($Who.PSObject.Properties.Name -contains $UsageField) { [int]$Who.$UsageField } else { 0 }
    $expiry = if ($Who.PSObject.Properties.Name -contains $ExpiryField -and $Who.$ExpiryField) { try { [datetime]$Who.$ExpiryField } catch { $null } } else { $null }
    $pct    = if ($seats -gt 0) { [math]::Round($usage * 100.0 / $seats, 1) } else { 0 }
    # Largest usage that is still strictly under the threshold.
    $target    = [int][math]::Ceiling($seats * $ThresholdPercent / 100.0) - 1
    if ($target -lt 0) { $target = 0 }
    $needToFree = [math]::Max(0, $usage - $target)
    $daysToExp  = if ($expiry) { [int][math]::Floor(($expiry - $now).TotalDays) } else { $null }
    [pscustomobject]@{
        Pool = $Label; Seats = $seats; Usage = $usage; Pct = $pct
        Expiry = $expiry; DaysToExpiry = $daysToExp; NeedToFree = $needToFree
    }
}

$pools = @(
    Get-PoolStatus -Who $who -SeatsField 'workstationSeats' -UsageField 'workstationUsage' -ExpiryField 'workstationExpiryDate' -Label 'Workstation'
    Get-PoolStatus -Who $who -SeatsField 'serverSeats'      -UsageField 'serverUsage'      -ExpiryField 'serverExpiryDate'      -Label 'Server'
)

Write-Host ''
Write-Host 'License status:' -ForegroundColor Green
$pools | ForEach-Object {
    $flag = if ($_.NeedToFree -gt 0) { '  <= OVER THRESHOLD' } else { '' }
    $expStr = if ($_.Expiry) { $_.Expiry.ToString('yyyy-MM-dd') } else { 'n/a' }
    $col = if ($_.NeedToFree -gt 0) { 'Yellow' } else { 'Gray' }
    Write-Host ("  {0,-12} {1,3}/{2,-3} ({3,5}%)   expires {4} ({5} days){6}" -f `
        $_.Pool, $_.Usage, $_.Seats, $_.Pct, $expStr, $_.DaysToExpiry, $flag) -ForegroundColor $col
    if ($null -ne $_.DaysToExpiry -and $_.DaysToExpiry -lt $ExpiryWarnDays) {
        Write-Host ("    ! {0} license expires in {1} days - arrange renewal." -f $_.Pool, $_.DaysToExpiry) -ForegroundColor Red
    }
}
Write-Host ''

$poolsNeedingReclaim = @($pools | Where-Object { $_.NeedToFree -gt 0 })
if ($poolsNeedingReclaim.Count -eq 0)
{
    Write-Host ("All pools are under {0}% - plenty of headroom, nothing to reclaim." -f $ThresholdPercent) -ForegroundColor Green
    return
}

# --- A pool is over threshold: pull inventory and find reclaimable seats -----
Write-Host 'At least one pool is over threshold. Fetching inventory...' -ForegroundColor Cyan
$inventory = New-Object System.Collections.Generic.List[object]
$startId = 0
do
{
    $filters = @{ take = 10000 }
    if ($startId -gt 0) { $filters['startid'] = $startId }
    $resp  = Invoke-Abr -Path '/inventory' -Filters $filters
    $batch = @($resp)
    if ($batch.Count -eq 0) { break }
    foreach ($d in $batch) { $inventory.Add($d) }
    if ($batch.Count -lt 10000) { break }
    $maxId = 0
    foreach ($d in $batch)
    {
        [long]$v = 0
        if ($d.PSObject.Properties.Name -contains 'id' -and [int64]::TryParse([string]$d.id, [ref]$v)) { if ($v -gt $maxId) { $maxId = $v } }
    }
    if ($maxId -le 0) { Write-Warning 'Could not determine next page id; stopping.'; break }
    $startId = $maxId + 1
}
while ($true)
Write-Host ("Devices in inventory: {0}" -f $inventory.Count)
Write-Host ''

$report  = New-Object System.Collections.Generic.List[object]
$toDelete = New-Object System.Collections.Generic.List[object]

foreach ($pool in $poolsNeedingReclaim)
{
    Write-Host ("Pool '{0}': {1}/{2} used ({3}%). Need to free {4} seat(s) to get under {5}%." -f `
        $pool.Pool, $pool.Usage, $pool.Seats, $pool.Pct, $pool.NeedToFree, $ThresholdPercent) -ForegroundColor Yellow

    # Candidates: devices of THIS pool, stale, oldest first.
    $candidates = @(
        $inventory |
        Where-Object { (Get-DevicePool -Device $_) -eq $pool.Pool } |
        ForEach-Object {
            $invDate = Get-RecordDate -Record $_
            [pscustomobject]@{ Device = $_; InvDate = $invDate }
        } |
        Where-Object { (-not $_.InvDate) -or ($_.InvDate -lt $Cutoff) } |
        Sort-Object { if ($_.InvDate) { $_.InvDate } else { [datetime]::MinValue } }
    )

    $freed = 0
    foreach ($c in $candidates)
    {
        if ($freed -ge $pool.NeedToFree) { break }   # only as needed
        $dev = $c.Device
        $name = [string]$dev.name
        $daysSince = if ($c.InvDate) { [int][math]::Floor(($now - $c.InvDate).TotalDays) } else { $null }
        Write-Host ("  checking {0} (last inventory: {1})" -f $name, $(if ($c.InvDate) { $c.InvDate.ToString('yyyy-MM-dd') } else { 'never' }))

        $recentEvent = Test-RecentActivity -ComputerName $name -Kind 'events'
        $recentAudit = Test-RecentActivity -ComputerName $name -Kind 'auditlog'

        $decision = 'KEEP'; $reason = ''
        if ($null -eq $recentEvent -or $null -eq $recentAudit) { $reason = 'cross-check error - kept for safety' }
        elseif ($recentEvent) { $reason = 'recent events - agent alive' }
        elseif ($recentAudit) { $reason = 'recent audit - agent alive' }
        else { $decision = 'RECLAIM'; $reason = ('offline confirmed: no inventory/events/audit in {0}d' -f $Days); $freed++ }

        $row = [pscustomobject]@{
            Pool = $pool.Pool; Id = $dev.id; Name = $name; InventoryDate = $c.InvDate
            DaysSinceInventory = $daysSince
            RecentEvent = $(if ($null -eq $recentEvent) { 'error' } else { [string]$recentEvent })
            RecentAudit = $(if ($null -eq $recentAudit) { 'error' } else { [string]$recentAudit })
            Decision = $decision; Reason = $reason
        }
        $report.Add($row)
        if ($decision -eq 'RECLAIM') { $toDelete.Add($row) }
    }

    if ($freed -lt $pool.NeedToFree)
    {
        Write-Warning ("  Pool '{0}': could only confirm {1} of {2} seats to free. Consider raising -Days, or buying seats." -f $pool.Pool, $freed, $pool.NeedToFree)
    }
    Write-Host ''
}

# --- Report -----------------------------------------------------------------
if (-not $OutputCsv)
{
    $safeTenant = ($tenantName -replace '[^\w\-]', '_')
    $OutputCsv = Join-Path -Path (Get-Location) -ChildPath ("ABR-SeatReclaim-{0}-{1}.csv" -f $safeTenant, (Get-Date -Format 'yyyyMMdd-HHmm'))
}
if ($report.Count -gt 0)
{
    $csvSplat = @{ Path = $OutputCsv; Encoding = 'UTF8' }
    if ($PSVersionTable.PSVersion.Major -lt 6) { $csvSplat['NoTypeInformation'] = $true }
    $report | Export-Csv @csvSplat
}

Write-Host '=== Reclaim plan ===' -ForegroundColor Cyan
Write-Host ("  Seats to free        : {0}" -f ($poolsNeedingReclaim | Measure-Object -Property NeedToFree -Sum).Sum)
Write-Host ("  Confirmed reclaimable : {0}" -f $toDelete.Count) -ForegroundColor $(if ($toDelete.Count) { 'Yellow' } else { 'Green' })
if ($report.Count -gt 0) { Write-Host ("  CSV report            : {0}" -f $OutputCsv) }
Write-Host ''
if ($toDelete.Count -gt 0)
{
    $toDelete | Select-Object Pool, Id, Name, InventoryDate, DaysSinceInventory, Reason | Format-Table -AutoSize
}

# --- Deletion (opt-in) ------------------------------------------------------
if (-not $Delete)
{
    Write-Host 'Dry run complete. Review the list, then re-run with -Delete to free these seats.' -ForegroundColor Cyan
    return
}
if ($toDelete.Count -eq 0) { Write-Host 'Nothing to reclaim.' -ForegroundColor Green; return }

if (($toDelete.Count -gt $MaxDelete) -and (-not $Force))
{
    Write-Error ("Refusing to delete {0} devices: exceeds -MaxDelete ({1}). Re-run with -Force, or raise -MaxDelete." -f $toDelete.Count, $MaxDelete)
    return
}

$deleted = 0; $failed = 0
foreach ($d in $toDelete)
{
    $target = ('{0} [{1}] (Id {2}, last inventory {3})' -f $d.Name, $d.Pool, $d.Id, $(if ($d.InventoryDate) { $d.InventoryDate.ToString('yyyy-MM-dd') } else { 'never' }))
    if ($Force -or $PSCmdlet.ShouldProcess($target, 'Remove from ABR inventory to free a seat'))
    {
        try   { Invoke-Abr -Path ("/inventory/{0}" -f $d.Id) -Method 'Delete' | Out-Null; Write-Host ("  freed: {0}" -f $target) -ForegroundColor Green; $deleted++ }
        catch { Write-Warning ("  FAILED to delete {0}: {1}" -f $target, $_.Exception.Message); $failed++ }
    }
}
Write-Host ''
Write-Host ("Done. Freed {0} seat(s), failed {1}, of {2} reclaimable." -f $deleted, $failed, $toDelete.Count) -ForegroundColor Cyan
if ($report.Count -gt 0) { Write-Host ("CSV report: {0}" -f $OutputCsv) }
