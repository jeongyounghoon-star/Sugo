$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

function Assert-True([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

# Production hosts must ignore CI-only trust overrides.
$oldNodeEnv = $env:NODE_ENV
$oldGithubActions = $env:GITHUB_ACTIONS
$oldIdentity = $env:SUGO_SIGNER_IDENTITY_REGEX
$oldDockerArgs = $env:SUGO_COSIGN_DOCKER_ARGS
try {
  $env:NODE_ENV = "production"
  $env:GITHUB_ACTIONS = "false"
  $env:SUGO_SIGNER_IDENTITY_REGEX = "^https://attacker.invalid/"
  $env:SUGO_COSIGN_DOCKER_ARGS = "--network host"
  $script:CapturedArgs = @()
  function Invoke-Native {
    param([string]$Exe, [string[]]$ArgList)
    $script:CapturedArgs = $ArgList
    $digest = "sha256:" + ("a" * 64)
    $json = '[{"critical":{"image":{"docker-manifest-digest":"' + $digest + '"}}}]'
    return [pscustomobject]@{ Code = 0; Lines = @($json); Text = $json }
  }
  $ref = "ghcr.io/jeongyounghoon-star/sugo@sha256:" + ("a" * 64)
  $result = Test-SugoImageSignature -Ref $ref
  Assert-True $result.Ok "signature fixture should pass"
  $joined = $script:CapturedArgs -join " "
  Assert-True ($joined.Contains($script:SugoSignerIdentityRegex)) "production signer identity was not enforced"
  Assert-True (-not $joined.Contains("attacker.invalid")) "production accepted the test signer override"
  Assert-True (-not $joined.Contains("--network host")) "production accepted test-only Docker arguments"
} finally {
  $env:NODE_ENV = $oldNodeEnv
  $env:GITHUB_ACTIONS = $oldGithubActions
  $env:SUGO_SIGNER_IDENTITY_REGEX = $oldIdentity
  $env:SUGO_COSIGN_DOCKER_ARGS = $oldDockerArgs
}

# Locks carry an ISO timestamp and PID, and expire after six hours.
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("sugo-security-test-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempRoot | Out-Null
try {
  $lockPath = New-MaintenanceLock -Root $tempRoot -Operation "restore"
  $record = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
  Assert-True ($record.processId -eq $PID) "maintenance lock does not record the PID"
  Assert-True ([bool]$record.createdAt) "maintenance lock does not record its creation time"
  Assert-True (-not (Get-MaintenanceLockStatus $tempRoot).Stale) "new maintenance lock was marked stale"
  $record.createdAt = [DateTimeOffset]::UtcNow.AddHours(-7).ToString("o")
  Set-Content -LiteralPath $lockPath -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  Assert-True (Get-MaintenanceLockStatus $tempRoot).Stale "old maintenance lock was not marked stale"

  # A timestamp in the future (bad clock / tampering) must not pin updates off forever.
  $record.createdAt = [DateTimeOffset]::UtcNow.AddDays(30).ToString("o")
  Set-Content -LiteralPath $lockPath -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  $future = Get-MaintenanceLockStatus $tempRoot
  Assert-True ($future.Stale -and $future.StaleReason -like "*future*") "future-dated maintenance lock was not reclaimed"
  # ... but small clock skew is tolerated while the owner is alive.
  $record.createdAt = [DateTimeOffset]::UtcNow.AddMinutes(2).ToString("o")
  Set-Content -LiteralPath $lockPath -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  Assert-True (-not (Get-MaintenanceLockStatus $tempRoot).Stale) "small clock skew made a live lock stale"

  # Fresh timestamp but the owning process is gone (restore crashed): reclaim.
  $record.createdAt = [DateTimeOffset]::UtcNow.ToString("o")
  $record.processId = 999999999
  Set-Content -LiteralPath $lockPath -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  $dead = Get-MaintenanceLockStatus $tempRoot
  Assert-True ($dead.Stale -and $dead.StaleReason -like "*not running*") "maintenance lock of a dead PID was not reclaimed"
  # Fresh timestamp and a live PID: keep (restore in progress).
  $record.processId = $PID
  Set-Content -LiteralPath $lockPath -Value ($record | ConvertTo-Json -Compress) -Encoding ASCII
  Assert-True (-not (Get-MaintenanceLockStatus $tempRoot).Stale) "maintenance lock of a live PID was reclaimed"
  # Corrupt/legacy lock (no PID): falls back to the file timestamp, so a fresh one is kept.
  Set-Content -LiteralPath $lockPath -Value "not json" -Encoding ASCII
  Assert-True (-not (Get-MaintenanceLockStatus $tempRoot).Stale) "fresh legacy lock was reclaimed"
  (Get-Item -LiteralPath $lockPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-7)
  Assert-True (Get-MaintenanceLockStatus $tempRoot).Stale "old legacy lock was not reclaimed"
  Assert-True (-not (Get-MaintenanceLockStatus (Join-Path $tempRoot "missing")).Exists) "missing lock reported as existing"

  # .env handling: backup before overwrite (identical copy, a new file each time, restricted permissions),
  # set/read round trip, and no secret in any output.
  $envPath = Join-Path $tempRoot ".env"
  $secret = "S3cretValue-" + [Guid]::NewGuid().ToString("N")
  Assert-True ($null -eq (Backup-EnvFile -Path $envPath)) "backup of a missing .env should return nothing"
  [System.IO.File]::WriteAllText($envPath, "POSTGRES_PASSWORD=$secret`nWEB_PORT=3000`n", (New-Object System.Text.UTF8Encoding($false)))
  $b1 = Backup-EnvFile -Path $envPath
  $b2 = Backup-EnvFile -Path $envPath
  Assert-True ($b1 -ne $b2 -and (Test-Path -LiteralPath $b1) -and (Test-Path -LiteralPath $b2)) "env backups must not overwrite each other"
  Assert-True ((Split-Path -Leaf $b1) -like ".env.bak-*") "env backup name is not .env.bak-<timestamp>"
  Assert-True ((Get-Content -LiteralPath $b1 -Raw) -eq (Get-Content -LiteralPath $envPath -Raw)) "env backup differs from the original"
  if ([System.Environment]::OSVersion.Platform -eq "Win32NT") {
    $acl = @((Get-Acl -LiteralPath $b1).Access | ForEach-Object { $_.IdentityReference.Value })
    Assert-True (-not ($acl | Where-Object { $_ -match 'Everyone|\\Users$|Authenticated Users' })) "env backup is readable by broad groups: $($acl -join ',')"
  } else {
    $mode = (& stat -c '%a' $b1)
    Assert-True ($mode -eq "600") "env backup mode is $mode, expected 600"
  }
  Set-EnvValue $envPath "ALLOWED_HOSTS" "pc.my-tailnet.ts.net"
  Set-EnvValue $envPath "ALLOWED_HOSTS" ".my-tailnet.ts.net"
  $parsed = Read-EnvFile $envPath
  Assert-True ($parsed["ALLOWED_HOSTS"] -eq ".my-tailnet.ts.net" -and $parsed["POSTGRES_PASSWORD"] -eq $secret -and $parsed["WEB_PORT"] -eq "3000") "Set-EnvValue/Read-EnvFile round trip failed"
  Assert-True (@(Get-Content -LiteralPath $envPath | Where-Object { $_ -like "ALLOWED_HOSTS=*" }).Count -eq 1) "Set-EnvValue duplicated a key"
  $threw = $false
  try { Set-EnvValue $envPath "X" "a`nb" } catch { $threw = $true }
  Assert-True $threw "Set-EnvValue accepted a multi-line value"

  # ALLOWED_HOSTS validation (setup.ps1 -AllowedHosts).
  Assert-True ((Format-AllowedHosts " PC.My-Tailnet.ts.net , .my-tailnet.ts.net ,") -eq "pc.my-tailnet.ts.net,.my-tailnet.ts.net") "Format-AllowedHosts did not normalize"
  Assert-True ((Format-AllowedHosts "") -eq "") "Format-AllowedHosts of empty must be empty"
  foreach ($badHost in @("evil.com/x", "a b", "*.ts.net", "a..b", "-a.com", "a.com;rm", "http://a.com", "a.com:3000", ".")) {
    $rejected = $false
    try { Format-AllowedHosts $badHost | Out-Null } catch { $rejected = $true }
    Assert-True $rejected "Format-AllowedHosts accepted '$badHost'"
  }
} finally {
  Remove-Item -LiteralPath $tempRoot -Recurse -Force
}

# CGNAT/Tailscale is blocked by default and carved out only by the explicit option.
$defaultFirewall = Get-SugoFirewallPolicy
$tailscaleFirewall = Get-SugoFirewallPolicy -AllowTailscale
Assert-True (($defaultFirewall.NonLanRanges -join ",").Contains("11.0.0.0-126.255.255.255")) "default policy does not block 100.64.0.0/10"
Assert-True (($tailscaleFirewall.NonLanRanges -join ",").Contains("100.128.0.0-126.255.255.255")) "Tailscale policy did not carve out 100.64.0.0/10"
Assert-True $tailscaleFirewall.TailscaleAllowed "Tailscale opt-in was not recorded"

# Policy shape: the LAN allow rule is LocalSubnet only; Tailscale gets exactly 100.64.0.0/10 and only on opt-in.
Assert-True ((@($defaultFirewall.LanRemote) -join ",") -eq "LocalSubnet") "LAN allow rule must be LocalSubnet only"
Assert-True ((@($tailscaleFirewall.TailscaleRemote) -join ",") -eq "100.64.0.0/10") "Tailscale allow rule must be 100.64.0.0/10 only"
Assert-True (@($defaultFirewall.ProfileBlockRemote).Count -eq 0) "default policy must not carve a profile block list"
Assert-True (-not $defaultFirewall.TailscaleAllowed) "default policy must not allow Tailscale"
# The non-LAN block ranges must cover the public internet but never the private LAN ranges.
$ipToNumber = { param([string]$ip) $b = [System.Net.IPAddress]::Parse($ip).GetAddressBytes(); [uint64]($b[0] * 16777216 + $b[1] * 65536 + $b[2] * 256 + $b[3]) }
$inRanges = {
  param([string[]]$Ranges, [string]$Ip)
  $v = & $ipToNumber $Ip
  foreach ($r in $Ranges) {
    if ($r -notmatch '^\d+\.\d+\.\d+\.\d+-\d+\.\d+\.\d+\.\d+$') { continue }
    $lo, $hi = $r.Split("-") | ForEach-Object { & $ipToNumber $_ }
    if ($v -ge $lo -and $v -le $hi) { return $true }
  }
  return $false
}
foreach ($pol in $defaultFirewall, $tailscaleFirewall) {
  foreach ($lan in "10.1.2.3", "172.16.5.5", "172.31.255.254", "192.168.0.10", "169.254.1.1", "127.0.0.1") {
    Assert-True (-not (& $inRanges @($pol.NonLanRanges) $lan)) "non-LAN block ranges cover LAN address $lan"
  }
  foreach ($public in "8.8.8.8", "1.1.1.1", "203.0.113.5", "100.200.0.1") {
    Assert-True (& $inRanges @($pol.NonLanRanges) $public) "non-LAN block ranges miss public address $public"
  }
}
Assert-True (& $inRanges @($defaultFirewall.NonLanRanges) "100.64.0.1") "default policy does not block CGNAT 100.64.0.1"
Assert-True (-not (& $inRanges @($tailscaleFirewall.NonLanRanges) "100.64.0.1")) "Tailscale policy still blocks 100.64.0.1"
Assert-True (-not (& $inRanges @($tailscaleFirewall.NonLanRanges) "100.127.255.254")) "Tailscale policy still blocks 100.127.255.254"
Assert-True (& $inRanges @($tailscaleFirewall.ProfileBlockRemote) "8.8.8.8") "profile block must cover public addresses"
Assert-True (-not (& $inRanges @($tailscaleFirewall.ProfileBlockRemote) "100.64.0.1")) "profile block must exempt Tailscale peers"

# The offline address validator itself must reject the formats Windows Firewall refuses.
foreach ($bad in @("::/0", "0.0.0.0/0", "10.0.0.1/8", "2000::1/3", "", " ", "1.2.3.4,5.6.7.8", "10.1", "9.0.0.0-1.0.0.0",
    "1.2.3.4-::1", "1.2.3.4/33", "fe80::1%3", "LocalSubnet/24", "100.64.0.0/", "nope")) {
  Assert-True (-not (Test-SugoFirewallAddress $bad)) "firewall address validator accepted invalid '$bad'"
}
foreach ($good in @("LocalSubnet", "100.64.0.0/10", "2000::/3", "0.0.0.0-9.255.255.255", "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "192.168.1.10")) {
  Assert-True (Test-SugoFirewallAddress $good) "firewall address validator rejected valid '$good'"
}

# Every address list setup.ps1 passes to New-/Set-NetFirewallRule must be valid for Windows Firewall
# ("::/0" made New-NetFirewallRule fail with "One or more of the address prefixes is invalid").
$firewallLists = Get-SugoFirewallAddressLists
Assert-True ($firewallLists.Count -ge 6) "expected firewall address lists for both policy variants"
foreach ($key in $firewallLists.Keys) {
  $list = @($firewallLists[$key])
  Assert-True ($list.Count -gt 0) "firewall address list $key is empty"
  foreach ($entry in $list) {
    Assert-True ($entry -is [string]) "firewall address list $key contains a non-string entry"
    Assert-True (Test-SugoFirewallAddress $entry) "firewall address list $key has an address Windows Firewall rejects: '$entry'"
  }
}

# On Windows without admin rights, ask FirewallAPI itself: INetFwRules.Add validates addresses before the
# access check, so a valid list fails only with E_ACCESSDENIED and an invalid one with E_INVALIDARG.
# Skipped as admin (Add would really create the rule) and off Windows.
$isWindowsHost = [System.Environment]::OSVersion.Platform -eq "Win32NT"
$isAdmin = $false
if ($isWindowsHost) {
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
}
if ($isWindowsHost -and -not $isAdmin) {
  $fwPolicy = New-Object -ComObject HNetCfg.FwPolicy2
  $checkWithFirewallApi = {
    param([string]$Label, [string[]]$Addresses)
    $rule = New-Object -ComObject HNetCfg.FWRule
    $rule.Name = "sugo-security-test-address-check"
    $rule.Enabled = $false
    $rule.Direction = 1   # inbound
    $rule.Action = 0      # block
    $rule.Protocol = 6    # TCP
    $rule.LocalPorts = "3000"
    $added = $false
    try {
      $rule.RemoteAddresses = ($Addresses -join ",")
      $fwPolicy.Rules.Add($rule)
      $added = $true
    } catch {
      $hr = $_.Exception.HResult
      if ($hr -eq -2147024891) { return }  # 0x80070005 E_ACCESSDENIED: addresses passed validation
      throw ("FirewallAPI rejected {0} (0x{1:X8}): {2}" -f $Label, $hr, $_.Exception.Message)
    }
    if ($added) {
      $fwPolicy.Rules.Remove($rule.Name)
      throw "FirewallAPI unexpectedly added the test rule without admin rights"
    }
  }
  & $checkWithFirewallApi "known-good probe" @("100.64.0.0/10")
  $probeRejected = $false
  try { & $checkWithFirewallApi "probe" @("::/0") } catch { $probeRejected = $_.Exception.Message -like "FirewallAPI rejected*" }
  Assert-True $probeRejected "FirewallAPI probe did not reject '::/0'; the live address check is not working"
  foreach ($key in $firewallLists.Keys) { & $checkWithFirewallApi $key @($firewallLists[$key]) }
  Write-Host "firewall address lists validated by FirewallAPI"
}

# setup.ps1 must take every firewall address list from the policy object (covered above), never a literal.
$setupFwAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "setup.ps1"), [ref]$null, [ref]$null)
$fwCommands = @($setupFwAst.FindAll({
      param($n)
      $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match '^(New|Set)-NetFirewallRule$'
    }, $true))
Assert-True ($fwCommands.Count -ge 5) "expected the firewall rule commands in setup.ps1"
foreach ($cmd in $fwCommands) {
  $elements = $cmd.CommandElements
  for ($i = 0; $i -lt $elements.Count; $i++) {
    $el = $elements[$i]
    if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and $el.ParameterName -match '^(Remote|Local)Address$') {
      $arg = if ($el.Argument) { $el.Argument } else { $elements[$i + 1] }
      $ok = $arg -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $arg.Expression.Extent.Text -eq '$firewallPolicy' -and
        @("LanRemote", "TailscaleRemote", "NonLanRanges", "ProfileBlockRemote") -contains $arg.Member.Extent.Text
      Assert-True $ok "setup.ps1:$($el.Extent.StartLineNumber) -$($el.ParameterName) must use a `$firewallPolicy list, got '$($arg.Extent.Text)'"
    }
  }
}

# setup.ps1 must require explicit switches for both sensitive behavior changes.
$setupText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "setup.ps1") -Raw
Assert-True ($setupText -match '\[switch\]\$OverwriteEnv') "setup.ps1 has no explicit .env overwrite switch"
Assert-True ($setupText -match '\[switch\]\$AllowTailscale') "setup.ps1 has no explicit Tailscale switch"
Assert-True ($setupText -match '-not \(Test-Path \$envFile\) -or \$OverwriteEnv') "setup.ps1 does not preserve .env by default"
# The backup must happen before the overwrite (the WriteAllText of the new .env).
$backupAt = $setupText.IndexOf('Backup-EnvFile -Path $envFile')
$writeAt = $setupText.IndexOf('WriteAllText($envFile')
Assert-True ($backupAt -gt 0 -and $writeAt -gt $backupAt) "setup.ps1 must back up .env (Backup-EnvFile) before overwriting it"
Assert-True ($setupText -match '\[string\]\$AllowedHosts') "setup.ps1 has no -AllowedHosts option"

# PowerShell variable names are case-insensitive: assigning e.g. $allowTailscale = "..." in setup.ps1
# overwrites [switch]$AllowTailscale and throws "Boolean parameters accept only Boolean values and numbers".
# Reject any assignment (or foreach variable) that reuses a parameter name in the same scope.
$paramCollisions = @()
foreach ($script in Get-ChildItem -LiteralPath $PSScriptRoot -Filter *.ps1) {
  $tokens = $null; $parseErrors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($script.FullName, [ref]$tokens, [ref]$parseErrors)
  Assert-True ($parseErrors.Count -eq 0) "$($script.Name) has parse errors: $($parseErrors -join '; ')"
  $scopes = @($ast) + @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
      ForEach-Object { $_.Body })
  foreach ($scope in $scopes) {
    $paramNames = @()
    if ($scope.ParamBlock) { $paramNames += $scope.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath } }
    $fnDef = $scope.Parent
    if ($fnDef -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $fnDef.Parameters) {
      $paramNames += $fnDef.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }
    }
    if ($paramNames.Count -eq 0) { continue }
    $targets = $scope.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -or
        $n -is [System.Management.Automation.Language.ForEachStatementAst]
      }, $true) | Where-Object {
      # Skip nodes inside a nested function: that is a separate scope, checked on its own.
      $p = $_.Parent
      while ($p -and $p -ne $scope) {
        if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { break }
        $p = $p.Parent
      }
      $p -eq $scope
    }
    foreach ($t in $targets) {
      $lhs = if ($t -is [System.Management.Automation.Language.ForEachStatementAst]) { $t.Variable } else { $t.Left }
      while ($lhs -is [System.Management.Automation.Language.ConvertExpressionAst]) { $lhs = $lhs.Child }
      if ($lhs -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
      $name = $lhs.VariablePath.UserPath
      foreach ($pn in $paramNames) {
        if ($name -ieq $pn) { $paramCollisions += "$($script.Name):$($lhs.Extent.StartLineNumber) `$$name reuses parameter `$$pn" }
      }
    }
  }
}
Assert-True ($paramCollisions.Count -eq 0) ("script variables overwrite parameters:`n" + ($paramCollisions -join "`n"))

# setup.ps1 switches must bind the same way the owner runs it: `powershell -File setup.ps1 [-AllowTailscale]`.
# Run the real param block in a child process (no admin, no side effects) and check what bound.
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "setup.ps1"), [ref]$null, [ref]$null)
$bindingRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("sugo-binding-test-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $bindingRoot | Out-Null
try {
  $stub = Join-Path $bindingRoot "setup-params.ps1"
  $stubBody = @'
$ErrorActionPreference = "Stop"
$firewallPolicy = Get-SugoFirewallPolicy -AllowTailscale:$AllowTailscale
"AllowTailscale=$([bool]$AllowTailscale);SkipFirewall=$([bool]$SkipFirewall);Port=$Port;TailscaleAllowed=$($firewallPolicy.TailscaleAllowed)"
'@
  $stubText = $setupAst.ParamBlock.Extent.Text + "`r`n. '" + (Join-Path $PSScriptRoot "lib.ps1").Replace("'", "''") + "'`r`n" + $stubBody
  [System.IO.File]::WriteAllText($stub, $stubText, (New-Object System.Text.UTF8Encoding($true)))
  $shells = @()
  if (Get-Command powershell.exe -ErrorAction SilentlyContinue) { $shells += "powershell.exe" }
  if (Get-Command pwsh -ErrorAction SilentlyContinue) { $shells += "pwsh" }
  Assert-True ($shells.Count -gt 0) "no PowerShell executable found for the binding test"
  foreach ($sh in $shells) {
    $cases = @(
      @{ Args = @(); Expect = "AllowTailscale=False;SkipFirewall=False;Port=3000;TailscaleAllowed=False" },
      @{ Args = @("-AllowTailscale"); Expect = "AllowTailscale=True;SkipFirewall=False;Port=3000;TailscaleAllowed=True" },
      @{ Args = @("-AllowTailscale", "-SkipFirewall", "-Port", "3100"); Expect = "AllowTailscale=True;SkipFirewall=True;Port=3100;TailscaleAllowed=True" },
      @{ Args = @("-AllowedHosts", ".my-tailnet.ts.net"); Expect = "AllowTailscale=False;SkipFirewall=False;Port=3000;TailscaleAllowed=False" }
    )
    foreach ($case in $cases) {
      $out = & $sh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $stub @($case.Args) 2>&1
      $code = $LASTEXITCODE
      $line = @($out | ForEach-Object { "$_" } | Where-Object { $_ -like "AllowTailscale=*" }) -join ""
      Assert-True ($code -eq 0 -and $line -eq $case.Expect) ("$sh -File setup.ps1 $($case.Args -join ' ') bound wrongly (exit $code): " + ($out -join " | "))
    }
  }
} finally {
  Remove-Item -LiteralPath $bindingRoot -Recurse -Force
}

$composeText = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) "docker-compose.yml") -Raw
Assert-True ($composeText -match 'PIN_PEPPER: \$\{PIN_PEPPER:\?') "docker-compose.yml does not require PIN_PEPPER"
Assert-True ($composeText -match 'SETUP_CODE: \$\{SETUP_CODE:\?') "docker-compose.yml does not require SETUP_CODE"

Write-Host "deploy security tests passed"
