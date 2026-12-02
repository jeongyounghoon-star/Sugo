# Shared helpers for setup.ps1 / update.ps1 / restore.ps1 (dot-source: . "$PSScriptRoot\lib.ps1").
# Works on Windows PowerShell 5.1 and PowerShell 7 (CI runs the same code on Linux).
# Kept ASCII-only on purpose (no encoding surprises when dot-sourced).

# ---------------------------------------------------------------- trust settings
# Image that the home PC runs. update.ps1 only ever runs "<repo>@sha256:<digest>" after the
# signature check below passes; the digest is then pinned in .env (SUGO_IMAGE).
$script:SugoDefaultRepo = "ghcr.io/jeongyounghoon-star/sugo"

# Keyless (Sigstore) signature made by .github/workflows/docker.yml running on main.
# Anything else (another workflow, another branch, a PR, a fork, a laptop) does not match.
$script:SugoSignerIdentityRegex = '^https://github\.com/jeongyounghoon-star/Sugo/\.github/workflows/docker\.yml@refs/heads/main$'
$script:SugoSignerIssuer = "https://token.actions.githubusercontent.com"

# cosign runs in a throwaway container (nothing to install on the PC). Pinned by digest.
$script:CosignImage = "ghcr.io/sigstore/cosign/cosign:v3.1.4@sha256:0f06154836d2de34f887a5c273506d52ca43edaa1d9e53e6510fa78a48f69c2d"

$script:DeployMutexName = "Global\SugoDeploy"
$script:MaintenanceLockMaxAge = [TimeSpan]::FromHours(6)
# A lock stamped further in the future than this (clock skew allowance) cannot be trusted.
$script:MaintenanceLockMaxFuture = [TimeSpan]::FromMinutes(5)

# ---------------------------------------------------------------- helpers
function Invoke-Native {
  <# Runs a native command; returns @{ Code; Lines } with stdout+stderr as strings (PS 5.1 safe). #>
  param([Parameter(Mandatory)][string]$Exe, [string[]]$ArgList = @())
  $prev = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
    $lines = @(& $Exe @ArgList 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prev
  }
  return [pscustomobject]@{ Code = $code; Lines = $lines; Text = ($lines -join " | ") }
}

function Read-EnvFile {
  param([Parameter(Mandatory)][string]$Path)
  $map = @{}
  if (-not (Test-Path -LiteralPath $Path)) { return $map }
  foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $map[$Matches[1]] = $Matches[2].Trim() }
  }
  return $map
}

function Set-EnvValue {
  <# Sets KEY=value in the .env file (keeps other lines, UTF-8 without BOM, keeps the file's ACL). #>
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][AllowEmptyString()][string]$Value)
  if ($Value -match '[\r\n]') { throw "invalid value for $Key" }
  $lines = New-Object System.Collections.Generic.List[string]
  if (Test-Path -LiteralPath $Path) { $lines.AddRange([string[]][System.IO.File]::ReadAllLines($Path)) }
  $found = $false
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match "^\s*$([regex]::Escape($Key))=") { $lines[$i] = "$Key=$Value"; $found = $true }
  }
  if (-not $found) { $lines.Add("$Key=$Value") }
  # WriteAllText on the existing file truncates in place, so the restricted ACL stays.
  [System.IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function Format-AllowedHosts {
  <# Validates and normalizes an ALLOWED_HOSTS list ("a.example, .tailnet.ts.net"). Throws on anything but host names. #>
  param([AllowEmptyString()][string]$Value = "")
  $items = @($Value -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
  foreach ($h in $items) {
    if ($h -notmatch '^\.?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$') {
      throw "invalid host name in AllowedHosts: '$h' (use names like pc.my-tailnet.ts.net, or .my-tailnet.ts.net for everything below it)"
    }
  }
  return ($items -join ",")
}

function Test-ImageRef {
  param([string]$Ref)
  return ($Ref -match '^[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}$')
}

function Resolve-LatestDigest {
  <# Pulls <repo>:latest (download only, nothing runs) and returns "<repo>@sha256:..." or throws. #>
  param([Parameter(Mandatory)][string]$Repo, [string]$Tag = "latest")
  $pull = Invoke-Native docker @("pull", "--quiet", "$($Repo):$Tag")
  if ($pull.Code -ne 0) { throw "pull $($Repo):$Tag failed: $($pull.Text)" }
  $insp = Invoke-Native docker @("image", "inspect", "--format", "{{json .RepoDigests}}", "$($Repo):$Tag")
  if ($insp.Code -ne 0) { throw "inspect failed: $($insp.Text)" }
  $parsed = ($insp.Lines -join "") | ConvertFrom-Json
  $digests = @($parsed | ForEach-Object { $_ })   # PS 5.1 returns a JSON array as one object
  $match = @($digests | Where-Object { $_ -like "$Repo@sha256:*" })
  if ($match.Count -lt 1) { throw "no digest for $Repo in $($insp.Text)" }
  $ref = [string]$match[0]
  if (-not (Test-ImageRef $ref)) { throw "unexpected digest ref: $ref" }
  return $ref
}

function Test-SugoImageSignature {
  <#
    Verifies the keyless cosign signature of an image *by digest*.
    Returns @{ Ok = $true/$false; Reason = "..." }. Never throws for a bad signature.
    CI-only overrides (GitHub Actions process environment, not .env):
    SUGO_SIGNER_IDENTITY_REGEX, SUGO_COSIGN_DOCKER_ARGS.
  #>
  param(
    [Parameter(Mandatory)][string]$Ref,
    [string]$IdentityRegex = $(
      $override = Get-CiTestOverride "SUGO_SIGNER_IDENTITY_REGEX"
      if ($override) { $override } else { $script:SugoSignerIdentityRegex }
    ),
    [string]$Issuer = $script:SugoSignerIssuer
  )
  if (-not (Test-ImageRef $Ref)) { return [pscustomobject]@{ Ok = $false; Reason = "not a digest reference: $Ref" } }
  $digest = $Ref.Substring($Ref.IndexOf("@") + 1)
  $dockerArgs = @("run", "--rm", "--read-only", "--tmpfs", "/tmp:size=64m", "--cap-drop", "ALL",
    "--security-opt", "no-new-privileges", "-e", "HOME=/tmp")
  $extraDockerArgs = Get-CiTestOverride "SUGO_COSIGN_DOCKER_ARGS"
  if ($extraDockerArgs) { $dockerArgs += ($extraDockerArgs -split '\s+' | Where-Object { $_ }) }
  $dockerArgs += @($script:CosignImage, "verify", $Ref,
    "--certificate-identity-regexp", $IdentityRegex,
    "--certificate-oidc-issuer", $Issuer,
    "--output", "json")
  $r = Invoke-Native docker $dockerArgs
  if ($r.Code -ne 0) { return [pscustomobject]@{ Ok = $false; Reason = "cosign verify failed (exit $($r.Code)): $($r.Text)" } }
  $jsonLine = $r.Lines | Where-Object { $_.TrimStart().StartsWith("[") } | Select-Object -Last 1
  if (-not $jsonLine) { return [pscustomobject]@{ Ok = $false; Reason = "cosign printed no result" } }
  try { $parsed = $jsonLine | ConvertFrom-Json; $items = @($parsed | ForEach-Object { $_ }) } catch { return [pscustomobject]@{ Ok = $false; Reason = "cosign output is not JSON" } }
  $signed = @($items | ForEach-Object { $_.critical.image.'docker-manifest-digest' })
  if ($signed.Count -lt 1) { return [pscustomobject]@{ Ok = $false; Reason = "no signed digest in cosign output" } }
  foreach ($d in $signed) {
    if ($d -ne $digest) { return [pscustomobject]@{ Ok = $false; Reason = "signature is for $d, not $digest" } }
  }
  return [pscustomobject]@{ Ok = $true; Reason = "signed by $IdentityRegex" }
}

function Get-CiTestOverride {
  <# Test overrides must never weaken a normal or production host. #>
  param([Parameter(Mandatory)][string]$Name)
  $value = [Environment]::GetEnvironmentVariable($Name, "Process")
  if (-not $value) { return $null }
  if ($env:GITHUB_ACTIONS -eq "true") { return $value }
  Write-Warning "$Name is set but ignored outside GitHub Actions."
  return $null
}

function Enter-DeployLock {
  <# One deploy action at a time (update.ps1 vs restore.ps1). Returns the mutex or $null on timeout. #>
  param([int]$TimeoutSeconds = 0)
  $m = New-Object System.Threading.Mutex($false, $script:DeployMutexName)
  try {
    if ($m.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))) { return $m }
  } catch [System.Threading.AbandonedMutexException] {
    return $m # previous holder died; we own it now
  }
  $m.Dispose()
  return $null
}

function Exit-DeployLock {
  param($Mutex)
  if ($Mutex) { try { $Mutex.ReleaseMutex() } catch {} ; $Mutex.Dispose() }
}

function Get-ServiceContainer {
  param([Parameter(Mandatory)][string]$Service)
  $r = Invoke-Native docker @("compose", "ps", "-q", $Service)
  if ($r.Code -ne 0) { return $null }
  $id = ($r.Lines | Where-Object { $_ -match '^[0-9a-f]{12,64}$' } | Select-Object -First 1)
  return $id
}

function Wait-WebHealthy {
  param([int]$TimeoutSeconds = 240)
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    $cid = Get-ServiceContainer "web"
    if ($cid) {
      $h = Invoke-Native docker @("inspect", "--format", "{{.State.Health.Status}}", $cid)
      if (($h.Lines -join "").Trim() -eq "healthy") { return $true }
    }
    Start-Sleep -Seconds 5
  }
  return $false
}

function New-MaintenanceLock {
  param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$Operation
  )
  $path = Join-Path $Root "maintenance.lock"
  $record = [ordered]@{
    version = 1
    operation = $Operation
    createdAt = [DateTimeOffset]::UtcNow.ToString("o")
    processId = $PID
  }
  Set-Content -LiteralPath $path -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  return $path
}

function Test-ProcessAlive {
  param([int]$ProcessId)
  if ($ProcessId -le 0) { return $false }
  return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Get-MaintenanceLockStatus {
  <#
    Stale (safe to reclaim) when ANY of:
      - older than MaintenanceLockMaxAge
      - stamped in the future (beyond a small clock-skew allowance): a bad clock must not pin updates off forever
      - the recorded PID is no longer running (the restore died without cleaning up)
    A lock with no readable PID falls back to the age rule only.
  #>
  param([Parameter(Mandatory)][string]$Root)
  $path = Join-Path $Root "maintenance.lock"
  if (-not (Test-Path -LiteralPath $path)) {
    return [pscustomobject]@{ Exists = $false; Stale = $false; StaleReason = $null; Path = $path; Age = [TimeSpan]::Zero; ProcessId = $null; Operation = $null }
  }

  $item = Get-Item -LiteralPath $path
  $created = [DateTimeOffset]$item.LastWriteTimeUtc
  $processId = $null
  $operation = $null
  try {
    $record = (Get-Content -LiteralPath $path -Raw) | ConvertFrom-Json
    if ($record.createdAt) { $created = [DateTimeOffset]::Parse([string]$record.createdAt) }
    if ($record.processId -as [int]) { $processId = [int]$record.processId }
    if ($record.operation) { $operation = [string]$record.operation }
  } catch {
    # Legacy/corrupt locks use the file timestamp so they can still age out safely.
  }
  $age = [DateTimeOffset]::UtcNow - $created.ToUniversalTime()
  $reason = $null
  if ($age -ge $script:MaintenanceLockMaxAge) { $reason = "too old" }
  elseif ($age -lt $script:MaintenanceLockMaxFuture.Negate()) { $reason = "timestamp in the future" }
  elseif ($null -ne $processId -and -not (Test-ProcessAlive $processId)) { $reason = "process $processId is not running" }
  return [pscustomobject]@{
    Exists = $true
    Stale = ($null -ne $reason)
    StaleReason = $reason
    Path = $path
    Age = $age
    ProcessId = $processId
    Operation = $operation
  }
}

function Backup-EnvFile {
  <#
    Copies .env to ".env.bak-<timestamp>" next to it before it is overwritten. Never prints values.
    On Windows the copy gets the same restricted ACL as .env (this user + SYSTEM + Administrators);
    elsewhere (CI) it is chmod 600. Returns the backup path, or $null if there was no .env.
  #>
  param([Parameter(Mandatory)][string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss")
  $backup = "$Path.bak-$stamp"
  $n = 1
  while (Test-Path -LiteralPath $backup) { $backup = "$Path.bak-$stamp-$n"; $n++ }
  Copy-Item -LiteralPath $Path -Destination $backup
  if ([System.Environment]::OSVersion.Platform -eq "Win32NT") {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $r = Invoke-Native icacls @($backup, "/inheritance:r", "/grant:r", "*$($sid):(R,W)", "*S-1-5-18:(F)", "*S-1-5-32-544:(F)")
  } else {
    $r = Invoke-Native chmod @("600", $backup)
  }
  if ($r.Code -ne 0) { Remove-Item -LiteralPath $backup -Force; throw "could not restrict permissions on the .env backup (exit $($r.Code))" }
  return $backup
}

function Get-SugoFirewallPolicy {
  param([switch]$AllowTailscale)
  if ($AllowTailscale) {
    $nonLan = @(
      "0.0.0.0-9.255.255.255", "11.0.0.0-100.63.255.255", "100.128.0.0-126.255.255.255",
      "128.0.0.0-169.253.255.255", "169.255.0.0-172.15.255.255", "172.32.0.0-192.167.255.255",
      "192.169.0.0-223.255.255.255", "2000::/3"
    )
    # Windows Firewall rejects an IPv6 prefix length of 0 ("::/0": "One or more of the address prefixes is
    # invalid"), so "all IPv6" is written as an explicit range.
    $profileBlockRemote = @("0.0.0.0-100.63.255.255", "100.128.0.0-255.255.255.255", "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff")
  } else {
    # 100.64.0.0/10 is not a LAN range. It is blocked unless Tailscale is explicitly enabled.
    $nonLan = @(
      "0.0.0.0-9.255.255.255", "11.0.0.0-126.255.255.255",
      "128.0.0.0-169.253.255.255", "169.255.0.0-172.15.255.255", "172.32.0.0-192.167.255.255",
      "192.169.0.0-223.255.255.255", "2000::/3"
    )
    $profileBlockRemote = @()
  }
  # Every -RemoteAddress list used by setup.ps1's firewall step comes from here, so
  # security-tests.ps1 can validate all of them.
  return [pscustomobject]@{
    LanRemote = @("LocalSubnet")
    TailscaleRemote = @("100.64.0.0/10")
    NonLanRanges = $nonLan
    ProfileBlockRemote = $profileBlockRemote
    TailscaleAllowed = [bool]$AllowTailscale
  }
}

# Firewall address lists used by setup.ps1 (property name -> list), for both policy variants.
function Get-SugoFirewallAddressLists {
  $lists = [ordered]@{}
  foreach ($ts in $false, $true) {
    $p = Get-SugoFirewallPolicy -AllowTailscale:$ts
    foreach ($name in "LanRemote", "TailscaleRemote", "NonLanRanges", "ProfileBlockRemote") {
      if (@($p.$name).Count -gt 0) { $lists["$name (AllowTailscale=$ts)"] = @($p.$name) }
    }
  }
  return $lists
}

# Offline format check for a Windows Firewall address entry (no admin, any OS). Mirrors what
# FirewallAPI accepts: keywords, single IPs, "a-b" ranges of one family with a <= b, and
# CIDR subnets with no host bits and a non-zero prefix (IPv6 "::/0" is rejected by Windows).
function Test-SugoFirewallAddress {
  param([string]$Address)
  $keywords = "Any", "LocalSubnet", "LocalSubnet4", "LocalSubnet6", "DNS", "DHCP", "WINS", "DefaultGateway",
    "Internet", "Intranet", "IntranetRemoteAccess", "PlayToDevice"
  if ([string]::IsNullOrWhiteSpace($Address) -or $Address -ne $Address.Trim() -or $Address.Contains(",")) { return $false }
  if ($keywords -contains $Address) { return $true }
  $toBytes = {
    param([string]$s)
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($s, [ref]$ip)) { return $null }
    if ($ip.AddressFamily -eq "InterNetworkV6" -and $ip.ScopeId -ne 0) { return $null }
    # Reject shorthand such as "10.1" that TryParse accepts.
    if ($ip.AddressFamily -eq "InterNetwork" -and $s -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $null }
    return , $ip.GetAddressBytes()
  }
  $compare = {
    param([byte[]]$a, [byte[]]$b)
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return [int]$a[$i] - [int]$b[$i] } }
    return 0
  }
  if ($Address.Contains("-")) {
    $parts = $Address.Split("-")
    if ($parts.Count -ne 2) { return $false }
    $lo = & $toBytes $parts[0]; $hi = & $toBytes $parts[1]
    if ($null -eq $lo -or $null -eq $hi -or $lo.Length -ne $hi.Length) { return $false }
    return ((& $compare $lo $hi) -le 0)
  }
  if ($Address.Contains("/")) {
    $parts = $Address.Split("/")
    if ($parts.Count -ne 2 -or $parts[1] -notmatch '^\d{1,3}$') { return $false }
    $net = & $toBytes $parts[0]
    if ($null -eq $net) { return $false }
    $len = [int]$parts[1]
    if ($len -lt 1 -or $len -gt ($net.Length * 8)) { return $false }
    for ($bit = $len; $bit -lt $net.Length * 8; $bit++) {
      if ($net[[math]::Floor($bit / 8)] -band (0x80 -shr ($bit % 8))) { return $false }
    }
    return $true
  }
  return ($null -ne (& $toBytes $Address))
}
