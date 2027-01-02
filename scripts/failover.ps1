# JET emergency page switch. Cloudflare serves the page on the site's own address, so there is
# no DNS change, no certificate wait, and nothing to back up. Any laptop or session can undo it.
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
# Until 2027-01-01 this moved DNS to Vercel. The first live test failed: Vercel can only issue a
# certificate after the domain points at it, and had not after 6 minutes.
#
# Needs a Cloudflare API token at $env:USERPROFILE\.claude\secrets\cloudflare-jet-dns-token.txt
# with Zone Read, DNS Read and Workers Routes Edit on the zone.

param(
    [Parameter(Mandatory = $true)][ValidateSet("jettheagency.com", "jet.furniture")][string]$Domain,
    [Parameter(Mandatory = $true)][ValidateSet("on", "off", "status", "test")][string]$Mode,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$Worker = "jet-outage-page"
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
    if (-not $DryRun) { Show-State @(Get-Routes) }
    exit 0
}

# The page can only answer on names that go through Cloudflare (orange cloud).
foreach ($n in @($Domain, "www.$Domain")) {
    $rec = @(Invoke-CF GET "/zones/$zoneId/dns_records?name=$n" | Where-Object { @("A", "AAAA", "CNAME") -contains $_.type })
    if ($rec.Count -eq 0 -or @($rec | Where-Object { -not $_.proxied }).Count -gt 0) {
        throw "$n is not behind Cloudflare's orange cloud, so the page cannot answer there. Turn the cloud on in Cloudflare DNS first."
    }
}

if ($Mode -eq "test") { $want = @("https://$Domain/outage-page-test*") }
else { $want = @("https://$Domain/*", "https://www.$Domain/*", "http://$Domain/*", "http://www.$Domain/*") }

# Look for clashes before changing anything, so the switch is never left half on.
foreach ($r in $routes) {
    if ($want -contains $r.pattern -and $r.script -ne $Worker) { throw "$($r.pattern) is already used by worker '$($r.script)'. Nothing was changed." }
}
foreach ($p in $want) {
    if (@($routes | Where-Object { $_.pattern -eq $p }).Count -gt 0) { Write-Host "Already on: $p"; continue }
    if ($DryRun) { Write-Host "[DryRun] Would add $p"; continue }
    Invoke-CF POST "/zones/$zoneId/workers/routes" @{ pattern = $p; script = $Worker } | Out-Null
    Write-Host "Added $p"
}
if (-not $DryRun) { Show-State @(Get-Routes) }
