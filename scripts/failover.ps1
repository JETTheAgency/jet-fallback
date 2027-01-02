# JET emergency page switch. Cloudflare serves the page on the site's own address, so there is
# no certificate wait. Any laptop or session can undo it. failover.sh is the same switch for bash
# (cloud sessions): change both together, and run scripts/test-failover.sh after.
#
#   ON     : .\failover.ps1 -Domain jettheagency.com -Mode on
#   OFF    : .\failover.ps1 -Domain jettheagency.com -Mode off
#   STATUS : .\failover.ps1 -Domain jettheagency.com -Mode status
#   TEST   : .\failover.ps1 -Domain jettheagency.com -Mode test   (only https://<domain>/outage-page-test)
#   Add -DryRun to see what would happen without changing anything. "off" also ends a test.
#
# How: "on" adds Cloudflare Worker routes for <domain> and www.<domain> to the worker
# "jet-outage-page", uploaded by deploy-page.sh. "off" removes only routes to that worker.
# The patterns start with https:// and http:// on purpose. Cloudflare prefers them over the same
# pattern without a scheme (proven 2027-01-01), so the page wins over the security-headers worker
# "holy-pine-794f" on jettheagency.com without touching its routes.
#
# jetexhibits.com is different. Day to day its two names are "DNS only" (grey cloud), so visitors go
# straight to Vercel and the page cannot answer. "on" adds the routes FIRST and then turns the cloud
# orange, so nobody reaches the broken site through Cloudflare. "off" removes the routes first, then
# turns the cloud grey with a 60 second TTL. Grey is its known normal state, so "off" needs no saved
# file and is safe to run twice, after a half-finished "on", or from another machine. Its "test" uses
# a spare name, https://outage-test.jetexhibits.com, and "off" removes that again.
#
# Until 2027-01-01 this moved DNS to Vercel. The first live test failed: Vercel can only issue a
# certificate after the domain points at it, and had not after 6 minutes.
#
# Needs a Cloudflare API token at $env:USERPROFILE\.claude\secrets\cloudflare-jet-dns-token.txt
# with Zone Read, DNS Read and Workers Routes Edit on the zone (DNS Edit too for jetexhibits.com).

param(
    [Parameter(Mandatory = $true)][ValidateSet("jettheagency.com", "jet.furniture", "jetexhibits.com")][string]$Domain,
    [Parameter(Mandatory = $true)][ValidateSet("on", "off", "status", "test")][string]$Mode,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$Worker = "jet-outage-page"
$GreyDomain = ($Domain -eq "jetexhibits.com")
$TestName = "outage-test.$Domain"
$TestComment = "jet-outage-page test"
$TokenPath = Join-Path $env:USERPROFILE ".claude\secrets\cloudflare-jet-dns-token.txt"
if (-not (Test-Path $TokenPath)) { throw "Token file not found: $TokenPath" }
$Token = (Get-Content $TokenPath -Raw).Trim()
$Headers = @{ Authorization = "Bearer $Token"; "Content-Type" = "application/json" }
$Api = "https://api.cloudflare.com/client/v4"

function Invoke-CF($Method, $Path, $Body = $null) {
    $req = @{ Method = $Method; Uri = "$Api$Path"; Headers = $Headers }
    if ($Body) { $req.Body = ($Body | ConvertTo-Json -Depth 10) }
    $resp = Invoke-RestMethod @req
    if (-not $resp.success) { throw "Cloudflare API error on $Method $Path : $($resp.errors | ConvertTo-Json -Compress)" }
    return $resp.result
}

$verify = Invoke-CF GET "/user/tokens/verify"
if ($verify.status -ne "active") { throw "Cloudflare token status is '$($verify.status)', not active." }
$zone = @(Invoke-CF GET "/zones?name=$Domain")
if ($zone.Count -eq 0) { throw "Zone $Domain not visible to this token. Check the token's zone scope." }
$zoneId = $zone[0].id

function Get-Routes { return @(Invoke-CF GET "/zones/$zoneId/workers/routes") }
function Show-State($routes) {
    $ours = @($routes | Where-Object { $_.script -eq $Worker })
    if ($ours.Count -eq 0) { Write-Host "$Domain : emergency page is OFF, visitors get the real site." }
    foreach ($r in $ours) { Write-Host "$Domain : emergency page answers on $($r.pattern)" }
    if ($GreyDomain) {
        foreach ($n in @($Domain, "www.$Domain")) {
            foreach ($d in @(Get-SiteRecords $n)) {
                if ($d.proxied) { $c = "orange (through Cloudflare)" } else { $c = "grey (straight to Vercel)" }
                Write-Host "$n : cloud is $c, $($d.type) $($d.content)"
            }
        }
    }
}
function Get-SiteRecords($Name) {
    return @(Invoke-CF GET "/zones/$zoneId/dns_records?name=$Name" | Where-Object { @("A", "AAAA", "CNAME") -contains $_.type })
}
function Set-Cloud([bool]$Orange) {
    foreach ($n in @($Domain, "www.$Domain")) {
        foreach ($d in @(Get-SiteRecords $n)) {
            if ($Orange) { $word = "orange"; $body = @{ proxied = $true } } else { $word = "grey"; $body = @{ proxied = $false; ttl = 60 } }
            if ($d.proxied -eq $Orange) { Write-Host "Cloud already $word : $n"; continue }
            if ($DryRun) { Write-Host "[DryRun] Would turn the cloud $word : $n ($($d.type) $($d.content))"; continue }
            Invoke-CF PATCH "/zones/$zoneId/dns_records/$($d.id)" $body | Out-Null
            Write-Host "Cloud turned $word : $n"
        }
    }
}

$routes = @(Get-Routes)
if ($Mode -eq "status") { Show-State $routes; exit 0 }

if ($Mode -eq "off") {
    $ours = @($routes | Where-Object { $_.script -eq $Worker })
    foreach ($r in $ours) {
        if ($DryRun) { Write-Host "[DryRun] Would remove $($r.pattern)"; continue }
        Invoke-CF DELETE "/zones/$zoneId/workers/routes/$($r.id)" | Out-Null
        Write-Host "Removed $($r.pattern)"
    }
    if ($GreyDomain) {
        Set-Cloud $false
        foreach ($d in @(Get-SiteRecords $TestName | Where-Object { $_.comment -eq $TestComment })) {
            if ($DryRun) { Write-Host "[DryRun] Would remove the spare name $TestName"; continue }
            Invoke-CF DELETE "/zones/$zoneId/dns_records/$($d.id)" | Out-Null
            Write-Host "Removed the spare name $TestName"
        }
    }
    if (-not $DryRun) { Show-State @(Get-Routes) }
    exit 0
}

# Look at everything before changing anything, so a clash never leaves the switch half on.
$before = @()
foreach ($n in @($Domain, "www.$Domain")) {
    $rec = @(Get-SiteRecords $n)
    $before += $rec
    if ($rec.Count -eq 0) { throw "$n has no A, AAAA or CNAME record in Cloudflare. Nothing was changed." }
    # The page can only answer on names that go through Cloudflare (orange cloud).
    if (-not $GreyDomain -and @($rec | Where-Object { -not $_.proxied }).Count -gt 0) {
        throw "$n is not behind Cloudflare's orange cloud, so the page cannot answer there. Turn the cloud on in Cloudflare DNS first."
    }
}
if ($Mode -eq "test" -and $GreyDomain) { $want = @("https://$TestName/*") }
elseif ($Mode -eq "test") { $want = @("https://$Domain/outage-page-test*") }
else { $want = @("https://$Domain/*", "https://www.$Domain/*", "http://$Domain/*", "http://www.$Domain/*") }
foreach ($r in $routes) {
    if ($want -contains $r.pattern -and $r.script -ne $Worker) { throw "$($r.pattern) is already used by worker '$($r.script)'. Nothing was changed." }
}
$spare = @()
if ($Mode -eq "test" -and $GreyDomain) {
    $spare = @(Get-SiteRecords $TestName)
    if (@($spare | Where-Object { $_.comment -ne $TestComment }).Count -gt 0) { throw "$TestName already exists and is not ours. Nothing was changed." }
}

if ($GreyDomain -and -not $DryRun) {
    # A record of how things were, for a person to read. "off" does not need it.
    $dir = Join-Path $env:USERPROFILE ".claude\outage-switch"
    New-Item -ItemType Directory -Force $dir | Out-Null
    $file = Join-Path $dir "$Domain-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
    @{ records = $before; routes = $routes } | ConvertTo-Json -Depth 10 | Set-Content $file
    Write-Host "Saved how it was: $file"
}

try {
    foreach ($p in $want) {
        if (@($routes | Where-Object { $_.pattern -eq $p }).Count -gt 0) { Write-Host "Already on: $p"; continue }
        if ($DryRun) { Write-Host "[DryRun] Would add $p"; continue }
        Invoke-CF POST "/zones/$zoneId/workers/routes" @{ pattern = $p; script = $Worker } | Out-Null
        Write-Host "Added $p"
    }
    if ($GreyDomain -and $Mode -eq "on") { Set-Cloud $true }
    if ($GreyDomain -and $Mode -eq "test" -and $spare.Count -eq 0) {
        # 192.0.2.1 is a reserved dummy address. The worker answers, so nothing ever connects to it.
        if ($DryRun) { Write-Host "[DryRun] Would add the spare name $TestName" }
        else {
            Invoke-CF POST "/zones/$zoneId/dns_records" @{ type = "A"; name = $TestName; content = "192.0.2.1"; proxied = $true; comment = $TestComment } | Out-Null
            Write-Host "Added the spare name $TestName"
        }
    }
}
catch {
    Write-Host "STOPPED HALF WAY. Run the same command again to finish, or -Mode off to undo. Both are safe."
    throw
}
if (-not $DryRun) { Show-State @(Get-Routes) }
