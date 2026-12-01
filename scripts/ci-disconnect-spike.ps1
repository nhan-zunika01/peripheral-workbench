#requires -Version 7.5
[CmdletBinding()]
param([ValidateSet('Run','Supervisor','Watchdog','Monitor','Child')][string]$Mode = 'Run',
  [ValidateSet('normal','supervisor-death','connected-preflight','connected-full-suite','disconnected-full-suite')][string]$Scenario = 'normal', [string]$State,
  [ValidateSet('before','during','after')][string]$Stage = 'before', [string]$Output = 'test-results/t00-spike',
  [switch]$AllowOfflineVm, [string]$OfflineVmReceipt = '', [ValidateRange(0,900)][int]$DisconnectSeconds = 0)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$script:spikeSource = $PSCommandPath
$script:spikeContainmentSource = Join-Path $PSScriptRoot 't00-containment.ps1'
if (Test-Path -LiteralPath $script:spikeContainmentSource) { . $script:spikeContainmentSource }
$script:spikePrepSource = Join-Path $PSScriptRoot 't00-full-suite-prep.ps1'
if (Test-Path -LiteralPath $script:spikePrepSource) { . $script:spikePrepSource }
$script:spikeHandles = @{}
$script:spikeAdapterHandles = @{}
function Get-SpikeRunRoot { [Environment]::GetFolderPath('ProgramFiles') }
function Get-SpikeTick { [Diagnostics.Stopwatch]::GetTimestamp() }
function Get-SpikeSid { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
function Test-SpikeProcess($Identity) {
  $process = if ($script:spikeHandles.ContainsKey([string]$Identity.id)) { $script:spikeHandles[[string]$Identity.id] } else { Get-Process -Id $Identity.id -ErrorAction SilentlyContinue }
  if (!$process) { return $false }
  if ($process.HasExited) { return $false }
  if ($process.StartTime.ToUniversalTime().Ticks -ne $Identity.start) { throw 'Recorded process PID was reused' }
  $true
}
function Save-SpikeJson($Value, [string]$Path) {
  $Value | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath "$Path.tmp"
  Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
}
function Read-SpikeJson([string]$Path, [switch]$NoEnumerate) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate:$NoEnumerate }
function Get-SpikePlatform {
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  @{ windows = $IsWindows; admin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole('Administrators'); actions = $env:GITHUB_ACTIONS
    runner = $env:RUNNER_ENVIRONMENT; workflow = $env:GITHUB_WORKFLOW; job = $env:GITHUB_JOB; temp = $env:RUNNER_TEMP; branch = $env:GITHUB_REF
    offlineVm = ($AllowOfflineVm.IsPresent -or ![string]::IsNullOrWhiteSpace($OfflineVmReceipt)); offlineVmFlag = $AllowOfflineVm.IsPresent; offlineVmReceipt = $OfflineVmReceipt }
}
function Assert-SpikeHost($Context, [bool]$ConnectedPreparation = $false, [string]$ScenarioName = '') {
  if ($Context.offlineVm) {
    if (!$Context.windows -or !$Context.admin -or $Context.actions -ceq 'true' -or !$Context.offlineVmFlag -or [string]::IsNullOrWhiteSpace([string]$Context.offlineVmReceipt)) {
      throw 'Invalid or unauthorized offline VM context'
    }
    $receiptPath = Assert-SpikeRegularPath ([string]$Context.offlineVmReceipt) 'File' 'Offline VM receipt'
    $vm = Read-SpikeJson $receiptPath
    if ($vm -isnot [Collections.IDictionary] -or $vm.schema -ne 1 -or $vm.disposableVm -ne $true -or
        [string]::IsNullOrWhiteSpace([string]$vm.vmId) -or $vm.purpose -cne 't00-gate-c-offline-vm') {
      throw 'Offline VM receipt failed validation'
    }
    return
  }
  $allowedBranches = if ($ScenarioName -eq 'connected-full-suite') {
    @('refs/heads/codex/t00-gate-c','refs/heads/codex/t00-preflight')
  } elseif ($ConnectedPreparation -or $ScenarioName -eq 'connected-preflight') {
    @('refs/heads/codex/t00-preflight')
  } else {
    @('refs/heads/codex/t00-offline-spike','refs/heads/codex/t00-gate-c')
  }
  if (!$Context.windows -or !$Context.admin -or $Context.actions -cne 'true' -or $Context.runner -cne 'github-hosted' -or
    $Context.workflow -cne 'T00 disconnect feasibility' -or $Context.job -cne 'spike' -or
    $Context.branch -cnotin $allowedBranches -or $Context.temp -notmatch '^[A-Za-z]:\\[^\r\n]+$') { throw 'Restricted to the reviewed experimental GitHub-hosted Windows job' }
}
function ConvertTo-SpikeAdapter($Adapter) {
  @{ guid = [string]$Adapter.InterfaceGuid; device = $Adapter.PnPDeviceID; index = $Adapter.ifIndex; admin = [string]$Adapter.AdminStatus; status = [string]$Adapter.Status
    identityProperties = @{ deviceId = $Adapter.DeviceID; interfaceName = $Adapter.InterfaceName; netLuid = [string]$Adapter.NetLuid; interfaceIndex = $Adapter.InterfaceIndex; interfaceAdminStatus = $Adapter.InterfaceAdminStatus; hidden = $Adapter.Hidden; virtual = $Adapter.Virtual; hardware = $Adapter.HardwareInterface; state = $Adapter.State; availability = $Adapter.Availability; configManagerErrorCode = $Adapter.ConfigManagerErrorCode } }
}
function Get-SpikeAdapterIdentity($Adapter) {
  $p = $Adapter.identityProperties
  $identity = [ordered]@{ guid = ([guid]$Adapter.guid).ToString(); device = $Adapter.device; deviceId = $p.deviceId; interfaceName = $p.interfaceName; netLuid = $p.netLuid; virtual = $p.virtual; hardware = $p.hardware; hidden = $p.hidden } | ConvertTo-Json -Compress
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity)))
}
function Get-SpikeAdapterMatches($Adapter, $Objects) {
  $identity = Get-SpikeAdapterIdentity $Adapter
  @($Objects | Where-Object { (Get-SpikeAdapterIdentity (ConvertTo-SpikeAdapter $_)) -ceq $identity })
}
function Get-SpikeAdapterKey($Adapters, [bool]$IncludeIndex = $true) {
  (@($Adapters | Sort-Object guid | ForEach-Object { $index = if ($IncludeIndex) { "$($_.index)|$($_.identityProperties.interfaceIndex)" } else { '' }; "$(Get-SpikeAdapterIdentity $_)|$($_.admin)|$($_.identityProperties.interfaceAdminStatus)|$index" }) -join ';')
}
function Assert-SpikeManifest($Manifest) {
  if ($Manifest.schema -ne 1 -or $Manifest.seconds -lt 15 -or $Manifest.seconds -gt 900 -or !$Manifest.mainPid -or $Manifest.scriptHash -notmatch '^[a-f0-9]{64}$' -or !@($Manifest.adapters).Count) { throw 'Malformed recovery manifest' }
  Assert-SpikeAdapters $Manifest.adapters
  if (!@($Manifest.adapters | Where-Object admin -eq 'Up').Count) { throw 'No enabled external adapter' }
}
function Assert-SpikeAdapters($Adapters) {
  $seen = @{ guid = @{}; deviceId = @{}; interfaceName = @{}; netLuid = @{}; index = @{} }; $row = 0
  foreach ($adapter in $Adapters) {
    $guid = [guid]::Empty; $index = [uint32]0; $luid = [uint64]0; $issues = @(); $p = $adapter.identityProperties
    if (![guid]::TryParse($adapter.guid, [ref]$guid) -or $guid -eq [guid]::Empty) { $issues += 'guid-missing-or-invalid' }
    $nonPnp = $null -eq $adapter.device -and $p.virtual -is [bool] -and $p.virtual -and $p.hardware -is [bool] -and !$p.hardware
    if (!$nonPnp -and ($adapter.device -isnot [string] -or [string]::IsNullOrWhiteSpace($adapter.device))) { $issues += 'pnp-device-missing' }
    foreach ($field in @('deviceId','interfaceName')) { if ($p.$field -isnot [string] -or [string]::IsNullOrWhiteSpace($p.$field)) { $issues += "$field-missing-or-invalid" } }
    if (![uint64]::TryParse([string]$p.netLuid, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$luid) -or !$luid) { $issues += 'net-luid-invalid' }
    if (![uint32]::TryParse([string]$adapter.index, [ref]$index) -or !$index) { $issues += 'interface-index-invalid' }
    if ([string]$p.interfaceIndex -cne [string]$index) { $issues += 'interface-index-inconsistent' }
    if ($adapter.admin -notin @('Up','Down')) { $issues += 'admin-state-unknown' }
    $admin = if ($adapter.admin -eq 'Up') { 1 } elseif ($adapter.admin -eq 'Down') { 2 } else { 0 }
    if ([string]$p.interfaceAdminStatus -cne [string]$admin) { $issues += 'admin-state-inconsistent' }
    $ids = @{ guid = $guid.ToString(); deviceId = $p.deviceId; interfaceName = $p.interfaceName; netLuid = [string]$luid; index = [string]$index }
    foreach ($field in $seen.Keys) { if ($seen[$field].ContainsKey([string]$ids[$field])) { $issues += "duplicate-$field" } }
    $category = if ($adapter.identityProperties.hidden) { 'hidden' } elseif ($adapter.identityProperties.virtual) { 'virtual' } elseif ($adapter.identityProperties.hardware) { 'hardware' } else { 'unspecified' }
    if ($issues.Count) { throw "Invalid adapter row=$row category=$category fields=$($issues -join ',') admin=$($adapter.admin)" }
    foreach ($field in $seen.Keys) { $seen[$field][[string]$ids[$field]] = $true }; $row++
  }
}
function Protect-SpikeEvidence([string]$Text, $Manifest, [string]$Root, [switch]$PlainText) {
  $identities = @($Manifest.adapters | ForEach-Object { $_.guid; $_.device; $_.identityProperties.deviceId; $_.identityProperties.interfaceName; $_.identityProperties.netLuid } | Where-Object { ![string]::IsNullOrWhiteSpace([string]$_) -and [string]$_ -ne '0' } | ForEach-Object { [string]$_ } | Select-Object -Unique)
  $replacements = [Collections.Generic.Dictionary[string,string]]::new()
  if (![string]::IsNullOrWhiteSpace($Root)) { $replacements[$Root] = '[controller]' }
  foreach ($identity in $identities) {
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
    $replacements[$identity] = "sha256:$hash"
  }
  if ($PlainText) {
    foreach ($raw in @($replacements.Keys)) {
      $quoted = ConvertTo-Json -InputObject $raw -Compress
      $escaped = $quoted.Substring(1, $quoted.Length - 2)
      if ($escaped -cne $raw) {
        $replacements[$escaped] = $replacements[$raw]
      }
    }
  }
  if (!$replacements.Count) { return $Text }
  $patterns = foreach ($token in ($replacements.Keys | Sort-Object Length -Descending)) {
    if ($token -match '^\d+$') { "(?<![\p{L}\p{N}])$token(?![\p{L}\p{N}])" } else { [regex]::Escape($token) }
  }
  $matcher = [regex]::new(($patterns -join '|'))
  function Protect-SpikeValue($Value) {
    if ($Value -is [string]) {
      return $matcher.Replace($Value, [Text.RegularExpressions.MatchEvaluator]{ param($match) $replacements[$match.Value] })
    }
    if ($Value -is [Collections.IDictionary]) {
      foreach ($key in @($Value.psbase.Keys)) { $Value[$key] = Protect-SpikeValue $Value[$key] }
    } elseif ($Value -is [array]) {
      for ($i = 0; $i -lt $Value.Length; $i++) { $Value[$i] = Protect-SpikeValue $Value[$i] }
    }
    return ,$Value
  }
  if ($PlainText) { return Protect-SpikeValue $Text }
  $evidence = ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate -DateKind String
  ConvertTo-Json -InputObject (Protect-SpikeValue $evidence) -Depth 100 -Compress
}
function Assert-SpikeArm($Arm, $Manifest) {
  if (!$Arm -or $Arm.tick -le 0 -or $Arm.deadline -ne ($Arm.tick + $Manifest.seconds * [Diagnostics.Stopwatch]::Frequency) -or $Arm.child.id -le 0 -or $Arm.child.start -le 0 -or $Arm.supervisor.id -le 0 -or $Arm.supervisor.start -le 0) { throw 'Malformed monotonic arm or process identity' }
}
function Assert-SpikeAck($Ack, $Manifest) {
  $failed = @(if (!$Ack) { 'missing' } else { if ($Ack.pid -le 0) { 'pid' }; if ($Ack.sid -cne 'S-1-5-18') { 'sid' }; if ($Ack.trackingAbsent -ne $true) { 'tracking' }; if ($Ack.independent -ne $true) { 'ancestry' }; if ($Ack.snapshot -cne (Get-SpikeAdapterKey $Manifest.adapters)) { 'snapshot' } })
  if ($failed.Count) { throw "Missing or invalid independent SYSTEM watchdog acknowledgement: $($failed -join ',')" }
}
function Assert-SpikeProbe($Probe, [bool]$Connected) {
  if ($Probe.connected -isnot [bool] -or $Probe.connected -ne $Connected -or $Probe.loopback -ne $true) { throw 'Probe did not establish the required external/loopback state' }
}
function Get-SpikeInventory {
  $adapterObjects = @(Get-NetAdapter -IncludeHidden)
  $bindingObjects = @(Get-NetAdapterBinding -Name '*' -IncludeHidden -AllBindings -ErrorAction Stop)
  foreach ($binding in $bindingObjects) {
    if (@($adapterObjects | Where-Object { $_.Name -eq $binding.Name -and $_.InterfaceDescription -eq $binding.InterfaceDescription }).Count -ne 1) { throw 'Binding identity does not match exactly one inventoried adapter' }
  }
  $adapters = @($adapterObjects | ForEach-Object {
    $adapter = $_
    $record = ConvertTo-SpikeAdapter $adapter
    $record.bindings = @($bindingObjects | Where-Object { $_.Name -eq $adapter.Name -and $_.InterfaceDescription -eq $adapter.InterfaceDescription } | Select-Object ComponentID,Enabled)
    $record
  })
  $interfaces = @(Get-NetIPInterface | Select-Object InterfaceIndex,InterfaceAlias,AddressFamily,ConnectionState)
  $routes = @(Get-NetRoute | Select-Object InterfaceIndex,AddressFamily,DestinationPrefix,NextHop)
  $loopbackAddresses = @(Get-NetIPAddress -InterfaceIndex 1 | Select-Object -ExpandProperty IPAddress)
  if ($loopbackAddresses -notcontains '127.0.0.1' -or $loopbackAddresses -notcontains '::1' -or @($loopbackAddresses | Where-Object { $_ -notin @('127.0.0.1','::1') }).Count) { throw 'Built-in loopback identity is not accounted for' }
  $loopbacks = @(1)
  foreach ($interface in @($interfaces) + @($routes)) {
    if ($interface.InterfaceIndex -notin $adapters.index -and $interface.InterfaceIndex -notin $loopbacks) { throw 'Unaccounted IP interface or tunnel' }
  }
  @{ tick = (Get-SpikeTick); utc = [DateTime]::UtcNow.ToString('o'); adapters = $adapters; interfaces = $interfaces; routes = $routes }
}
function Set-SpikeAdapter($Adapter, [bool]$Enable) {
  if ($Adapter.admin -cne 'Up') { throw 'Only originally Up adapters may be mutated' }
  $objects = if ($Enable -and $script:spikeAdapterHandles.ContainsKey($Adapter.guid)) { @($script:spikeAdapterHandles[$Adapter.guid]) } else { @(Get-NetAdapter -IncludeHidden) }
  $actual = @(Get-SpikeAdapterMatches $Adapter $objects)
  if ($actual.Count -ne 1) { throw 'Recorded adapter identity changed' }
  if ($Enable) { $actual[0] | Enable-NetAdapter -Confirm:$false } else { $actual[0] | Disable-NetAdapter -Confirm:$false }
}
function Assert-SpikeSnapshot($Manifest, $Inventory, [bool]$Disabled, [bool]$IncludeIndex = $true) {
  Assert-SpikeAdapters $Inventory.adapters
  $expected = $Manifest.adapters | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
  if ($Disabled) { foreach ($adapter in $expected) { $adapter.admin = 'Down'; $adapter.identityProperties.interfaceAdminStatus = 2 } }
  if ((Get-SpikeAdapterKey $expected $IncludeIndex) -cne (Get-SpikeAdapterKey $Inventory.adapters $IncludeIndex)) { throw 'Adapter inventory or administrative state mismatch' }
}
function Stop-SpikeChild($Child, [bool]$RequireCleanExit = $false) {
  $process = if ($script:spikeHandles.ContainsKey([string]$Child.id)) { $script:spikeHandles[[string]$Child.id] } else { Get-Process -Id $Child.id -ErrorAction SilentlyContinue }
  if (!$process) { return !$RequireCleanExit }
  if ($process.StartTime.ToUniversalTime().Ticks -ne $Child.start) { throw 'Child PID was reused' }
  if ($process.HasExited) { return (!$RequireCleanExit -or $process.ExitCode -eq 0) }
  if ($RequireCleanExit -and $process.WaitForExit(500)) { return $process.ExitCode -eq 0 }
  $process.Kill()
  if (!$process.WaitForExit(500)) { throw 'Process termination was not confirmed within 500ms' }
  !$RequireCleanExit
}
function Wait-SpikeTick([long]$Deadline, $Manifest = $null, $Arm = $null) {
  while ((Get-SpikeTick) -lt $Deadline) {
    if ($Manifest -and $Arm) {
      if (!(Test-SpikeProcess $Arm.supervisor) -and !(Test-Path -LiteralPath "$($Manifest.root)\disabler-complete.json")) {
        return 'supervisor-died-before-complete'
      }
      if ($Manifest.scenario -eq 'disconnected-full-suite' -and !(Test-SpikeProcess $Arm.child)) {
        return 'child-exited'
      }
    }
    Start-Sleep -Milliseconds 10
  }
  'deadline'
}
function Test-SpikeRelease($Manifest, $Arm) {
  try {
    if (!(Test-Path -LiteralPath "$($Manifest.root)\disabler-complete.json")) { return $false }
    $complete = Read-SpikeJson "$($Manifest.root)\disabler-complete.json"
    if ($complete.armTick -ne $Arm.tick -or $complete.deadline -ne $Arm.deadline -or $complete.supervisor.id -ne $Arm.supervisor.id -or $complete.supervisor.start -ne $Arm.supervisor.start -or $complete.scriptHash -cne $Manifest.scriptHash -or $complete.completedTick -lt $Arm.tick -or $complete.completedTick -ge $Arm.deadline -or $complete.inventory.tick -gt $complete.completedTick -or $complete.inventory.tick -lt $Arm.tick) { return $false }
    Assert-SpikeSnapshot $Manifest $complete.inventory $true $false
    if (@($complete.inventory.adapters | Where-Object { $_.bindings -isnot [Collections.IList] }).Count) { return $false }
    if ($complete.inventory.interfaces -isnot [Collections.IList] -or $complete.inventory.routes -isnot [Collections.IList]) { return $false }
    foreach ($interface in @($complete.inventory.interfaces) + @($complete.inventory.routes)) { if ($interface.InterfaceIndex -notin $complete.inventory.adapters.index -and $interface.InterfaceIndex -ne 1) { return $false } }
    $true
  } catch { $false }
}
function Invoke-SpikeRecovery($Manifest, $Arm, [string]$Receipt, $ContainmentJob = $null) {
  Assert-SpikeManifest $Manifest; Assert-SpikeArm $Arm $Manifest
  $result = @{ pass = $true; deadline = $Arm.deadline; trigger = 'deadline'; childStopped = $false; supervisorStopped = $false; networkHeld = $false; jobContainment = $null; errors = @(); after = $null }
  $waitTrigger = Wait-SpikeTick $Arm.deadline $Manifest $Arm
  if ($waitTrigger -is [string] -and ![string]::IsNullOrWhiteSpace($waitTrigger)) { $result.trigger = $waitTrigger }
  Save-SpikeJson @{ tick = (Get-SpikeTick); deadline = $Arm.deadline; trigger = $result.trigger } "$($Manifest.root)\recovery-fence.json"
  $canRestore = $true
  if ($result.trigger -eq 'supervisor-died-before-complete') {
    $canRestore = $false
    $result.errors += 'Supervisor exited before disabler-complete.json; adapter state cannot be verified'
  }
  try {
    if (Test-SpikeProcess $Arm.supervisor) { $canRestore = $false; $result.errors += 'Disabler remained live at deadline; queued adapter work cannot be excluded' }
    $result.supervisorStopped = Stop-SpikeChild $Arm.supervisor
  } catch { $canRestore = $false; $result.errors += $_.Exception.Message }
  try { $result.childStopped = Stop-SpikeChild $Arm.child $true } catch { $canRestore = $false; $result.errors += $_.Exception.Message }
  if ($null -ne $ContainmentJob) {
    try {
      $jobReceipt = Stop-T00ContainmentJob -Job $ContainmentJob -RequireForce:(!$result.childStopped)
      $result.jobContainment = [ordered]@{
        limits = $jobReceipt.limits
        totalProcesses = $jobReceipt.totalProcesses
        totalTerminatedProcesses = $jobReceipt.totalTerminatedProcesses
        peakJobMemoryBytes = $jobReceipt.peakJobMemoryBytes
        activeProcessesAfter = $jobReceipt.activeProcessesAfter
        terminatedByJob = $jobReceipt.terminated
        observedChildPids = $jobReceipt.observedChildPids
        remainingPids = $jobReceipt.remainingPids
        allExited = $jobReceipt.allExited
      }
      if ($jobReceipt.activeProcessesAfter -ne 0 -or !$jobReceipt.allExited) {
        $canRestore = $false
        $result.errors += "Win32 containment job retained live processes (active=$($jobReceipt.activeProcessesAfter), allExited=$($jobReceipt.allExited))"
      }
    } catch {
      $canRestore = $false
      $result.errors += $_.Exception.Message
    }
  }
  if ($result.childStopped -ne $true -or $result.supervisorStopped -ne $true) { $canRestore = $false }
  if (!(Test-SpikeRelease $Manifest $Arm)) { $canRestore = $false; $result.errors += 'No valid completed-disabler receipt; pending disable operations cannot be excluded' }
  if (!$canRestore) {
    $result.pass = $false; $result.networkHeld = $true; $result.errors += 'NICs remain disabled because safe restoration was not established; disposable VM teardown is required'
    Save-SpikeJson $result $Receipt
    return $result
  }
  $result.restoreStart = Get-SpikeTick
  if ($result.restoreStart -gt ($Arm.deadline + [Diagnostics.Stopwatch]::Frequency)) { $result.pass = $false; $result.errors += 'Restoration started over one second after the deadline' }
  foreach ($adapter in $Manifest.adapters | Where-Object admin -eq 'Up') {
    try { Set-SpikeAdapter $adapter $true } catch { $result.pass = $false; $result.errors += $_.Exception.Message }
  }
  try { $result.after = Get-SpikeInventory; Assert-SpikeSnapshot $Manifest $result.after $false } catch { $result.pass = $false; $result.errors += $_.Exception.Message }
  $result.restoreEnd = Get-SpikeTick
  Save-SpikeJson $result $Receipt
  $result
}
function Set-SpikeAcl([string]$Path, [string]$Sid, [string]$Rights = 'ReadAndExecute') {
  $acl = [Security.AccessControl.DirectorySecurity]::new()
  $acl.SetAccessRuleProtection($true, $false)
  $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
  foreach ($entry in @(@('S-1-5-18','FullControl'), @('S-1-5-32-544','FullControl'), @($Sid,$Rights))) {
    if ($entry[0]) { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$entry[0], $entry[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')) }
  }
  Set-Acl -LiteralPath $Path -AclObject $acl
}
function Assert-SpikeSealed([string]$Path, [string]$ControllerSid = ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
  # Windows' servicing account owns Program Files; its SID cannot belong to the standard test account.
  $trustedSids = @('S-1-5-18','S-1-5-32-544',$ControllerSid,'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
  $current = Get-Item -LiteralPath $Path
  while ($current) {
    $category = if ($current.FullName -eq $Path) { 'leaf' } else { 'ancestor' }
    $safePath = $current.FullName -replace '(?i)([A-Z]:\\Users\\)[^\\]+', '$1[profile]'
    if ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unsafe ACL path category=$category path=$safePath rights=ReparsePoint" }
    $acl = Get-Acl -LiteralPath $current.FullName
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $trustedSids) { throw "Untrusted ACL principal=$owner rights=Owner/WriteDacl category=$category path=$safePath" }
    $sddl = $acl.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::Access)
    if ($sddl -notmatch 'D:' -or $sddl -match 'NO_ACCESS_CONTROL') { throw "Untrusted ACL principal=Everyone rights=NullDacl category=$category path=$safePath" }
    foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
      if ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
      $trusted = $rule.IdentityReference.Value -in $trustedSids
      $danger = [Security.AccessControl.FileSystemRights]::Delete -bor [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor [Security.AccessControl.FileSystemRights]::ChangePermissions -bor [Security.AccessControl.FileSystemRights]::TakeOwnership
      if ($current.FullName -eq $Path -or !$current.PSIsContainer) { $danger = $danger -bor [Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::Delete }
      if (!$trusted -and $rule.AccessControlType -eq 'Allow' -and ($rule.FileSystemRights -band $danger)) { throw "Untrusted ACL principal=$($rule.IdentityReference.Value) rights=$($rule.FileSystemRights) category=$category path=$safePath" }
    }
    $current = if ($current.PSIsContainer) { $current.Parent } else { $current.Directory }
  }
}
function Install-SpikeTools([string]$Root, [string]$Pwsh, [string]$Node) {
  Assert-SpikeSealed $Root
  $sourceRoot = Split-Path -Parent $Pwsh
  $sourceItems = @(Get-Item -LiteralPath $sourceRoot) + @(Get-ChildItem -LiteralPath $sourceRoot -Recurse -Force)
  foreach ($item in $sourceItems) { Assert-SpikeSealed $item.FullName }
  if ((Get-Item -LiteralPath $Node).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Node preparation source is a reparse point' }
  $runtime = Join-Path $Root 'powershell'
  New-Item -ItemType Directory -Path $runtime | Out-Null
  Get-ChildItem -LiteralPath $sourceRoot -Force | Copy-Item -Destination $runtime -Recurse
  $nodeCopy = Join-Path $Root 'node.exe'; Copy-Item -LiteralPath $Node -Destination $nodeCopy
  if ((Get-FileHash -LiteralPath $Node).Hash -cne (Get-FileHash -LiteralPath $nodeCopy).Hash) { throw 'Node copy bytes differ from the provisioned source' }
  Assert-SpikeSealed $nodeCopy
  $files = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($item in $sourceItems) {
    $relative = [IO.Path]::GetRelativePath($sourceRoot, $item.FullName)
    $destination = [IO.Path]::GetFullPath((Join-Path $runtime $relative))
    if ($destination -ne $runtime -and !$destination.StartsWith("$runtime\", [StringComparison]::OrdinalIgnoreCase)) { throw 'PowerShell copy escaped the immutable runtime' }
    Assert-SpikeSealed $destination
    if (!$item.PSIsContainer) {
      $hash = (Get-FileHash -LiteralPath $item.FullName).Hash
      if ((Get-FileHash -LiteralPath $destination).Hash -cne $hash) { throw 'PowerShell runtime copy bytes differ from the provisioned source' }
      $files.Add($relative.Replace('\', '/'), $hash.ToLowerInvariant())
    }
  }
  $receipt = [ordered]@{ schema = 1; files = $files } | ConvertTo-Json -Compress
  @{ pwsh = (Join-Path $runtime 'pwsh.exe'); node = $nodeCopy; runtimeFiles = $files.Count; runtimeManifest = $receipt; runtimeHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($receipt))).ToLowerInvariant() }
}
function Get-SpikeTreeSeal([string]$Path, [switch]$SkipRegistryLinks) {
  Assert-SpikeSealed $Path
  $files = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::Ordinal)
  foreach ($item in Get-ChildItem -LiteralPath $Path -Recurse -Force) {
    Assert-SpikeSealed $item.FullName
    if (!$item.PSIsContainer) {
      $relative = [IO.Path]::GetRelativePath($Path, $item.FullName).Replace('\', '/')
      # Playwright's registry link names and contents depend on the absolute package path.
      if ($SkipRegistryLinks -and $relative -cmatch '^\.links/[^/]+$') { continue }
      $files.Add($relative, (Get-FileHash -LiteralPath $item.FullName).Hash.ToLowerInvariant())
    }
  }
  if (!$files.Count) { throw 'Empty Chromium preparation tree' }
  $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $files -Compress))
  @{ files = $files.Count; sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() }
}
function Install-SpikeBrowser([string]$Root, [string]$Node, [string]$Source) {
  $lock = Join-Path $Root 'package-lock.json'; $probe = Join-Path $Root 'browser-probe.mjs'
  Copy-Item -LiteralPath "$Source\package-lock.json" -Destination $lock
  Copy-Item -LiteralPath "$Source\scripts\ci-browser-probe.mjs" -Destination $probe
  Assert-SpikeSealed $lock; Assert-SpikeSealed $probe
  $locked = Read-SpikeJson $lock
  $playwright = '1.64.1'
  $packages = Join-Path $Root 'node_modules'; $cache = Join-Path $Root 'playwright-cache'
  New-Item -ItemType Directory -Path $packages,$cache | Out-Null
  foreach ($name in @('playwright','playwright-core')) {
    $entry = $locked.packages["node_modules/$name"]
    if ($entry.version -cne $playwright -or $entry.integrity -cnotmatch '^sha512-[A-Za-z0-9+/]{86}==$' -or $entry.resolved -cne "https://registry.npmjs.org/$name/-/$name-$playwright.tgz") { throw 'Playwright package lock differs from the pinned release' }
    Copy-Item -LiteralPath "$Source\node_modules\$name" -Destination $packages -Recurse
    if ((Read-SpikeJson "$packages\$name\package.json").version -cne $playwright) { throw 'Installed Playwright package differs from the locked release' }
  }
  if ($locked.packages['node_modules/playwright'].dependencies.'playwright-core' -cne $playwright) { throw 'Playwright core does not match the locked dependency' }
  $packageSeal = Get-SpikeTreeSeal $packages
  Assert-SpikeSealed $cache
  $saved = @{}
  foreach ($item in Get-ChildItem Env: | Where-Object Name -Match '^(PLAYWRIGHT_|NODE_OPTIONS$|NODE_PATH$)') {
    $saved[$item.Name] = $item.Value
    [Environment]::SetEnvironmentVariable($item.Name, $null)
  }
  try {
    $env:PLAYWRIGHT_BROWSERS_PATH = $cache
    & $Node "$packages\playwright\cli.js" install --only-shell chromium *> $null
    if ($LASTEXITCODE -ne 0) { throw "Pinned Playwright shell installation failed with exit $LASTEXITCODE" }
  } finally {
    $env:PLAYWRIGHT_BROWSERS_PATH = $null
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
  }
  $shell = @( (Read-SpikeJson "$packages\playwright-core\browsers.json").browsers | Where-Object name -CEQ 'chromium-headless-shell' )
  if ($shell.Count -ne 1 -or $shell[0].revision -cnotmatch '^\d{4,6}$' -or $shell[0].browserVersion -cnotmatch '^\d+(\.\d+){3}$') { throw 'Invalid Chromium headless shell in the locked registry' }
  $revision = $shell[0].revision
  $executable = "chromium_headless_shell-$revision\chrome-headless-shell-win64\chrome-headless-shell.exe"
  if (!(Test-Path -LiteralPath "$cache\chromium_headless_shell-$revision\INSTALLATION_COMPLETE" -PathType Leaf) -or @(Get-ChildItem -LiteralPath $cache -Directory -Filter 'chromium-*').Count) { throw 'Expected a complete headless-only Chromium installation' }
  $cacheSeal = Get-SpikeTreeSeal $cache -SkipRegistryLinks
  @{ probe = $probe; lock = $lock; packages = $packages; cache = $cache; executable = $executable; playwright = $playwright; revision = $revision; version = $shell[0].browserVersion
    sha256 = (Get-FileHash -LiteralPath (Join-Path $cache $executable)).Hash.ToLowerInvariant(); lockSha256 = (Get-FileHash -LiteralPath $lock).Hash.ToLowerInvariant(); probeSha256 = (Get-FileHash -LiteralPath $probe).Hash.ToLowerInvariant()
    packageFiles = $packageSeal.files; packageSha256 = $packageSeal.sha256; cacheFiles = $cacheSeal.files; cacheSha256 = $cacheSeal.sha256 }
}
function Test-SpikeRelativeSubpath($Path, [string]$Label) {
  if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path) -or $Path.Trim() -cne $Path -or $Path -match '[\x00-\x1f]') {
    throw "Invalid $Label path"
  }
  if ($Path.Contains(':') -or [IO.Path]::IsPathRooted($Path) -or $Path.StartsWith('/') -or $Path.StartsWith('\')) {
    throw "$Label must be a relative path"
  }
  $invalidChars = [IO.Path]::GetInvalidFileNameChars()
  $segments = $Path -split '[/\\]'
  if (!$segments.Count) { throw "Invalid $Label path" }
  foreach ($segment in $segments) {
    if ([string]::IsNullOrWhiteSpace($segment) -or $segment.Trim() -cne $segment -or $segment -eq '.' -or $segment -eq '..' -or $segment.IndexOfAny($invalidChars) -ge 0) {
      throw "Unsafe $Label path segment"
    }
  }
  $segments -join '/'
}
function Assert-SpikeRegularPath($Path, [ValidateSet('File','Directory')][string]$Kind, [string]$Label) {
  if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path) -or $Path.Trim() -cne $Path -or $Path -match '[\x00-\x1f]') {
    throw "Invalid $Label path"
  }
  if (![IO.Path]::IsPathFullyQualified($Path) -or $Path.StartsWith('\\') -or $Path.IndexOf(':', 2) -ge 0) {
    throw "$Label must be a local absolute path"
  }
  if ($Path -match '(^|[\\/])\.\.?($|[\\/])') {
    throw "Unsafe traversal in $Label path"
  }
  $resolved = [IO.Path]::GetFullPath($Path)
  $root = [IO.Path]::GetPathRoot($resolved)
  if ($root -cnotmatch '^[A-Za-z]:\\$') {
    throw "$Label must reside on a local drive"
  }
  if ($resolved.Length -le $root.Length) { throw "$Label cannot be a drive root" }
  $resolved = $resolved.TrimEnd('\','/')
  $components = [Collections.Generic.List[string]]::new()
  $components.Add($root)
  $currentPath = $root.TrimEnd('\')
  foreach ($segment in $resolved.Substring($root.Length).Split([char[]]@('\','/'))) {
    if ([string]::IsNullOrWhiteSpace($segment) -or $segment -eq '.' -or $segment -eq '..') {
      throw "Unsafe $Label path component"
    }
    $currentPath = "$currentPath\$segment"
    $components.Add($currentPath)
  }
  for ($i = 0; $i -lt $components.Count; $i++) {
    $componentPath = $components[$i]
    $safePath = $componentPath -replace '(?i)([A-Z]:\\Users\\)[^\\]+', '$1[profile]'
    $isLeaf = ($i -eq ($components.Count - 1))
    $item = Get-Item -LiteralPath $componentPath -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
      throw "Unsafe $Label path=$safePath reason=ReparsePoint"
    }
    if ($item.PSObject.Properties['LinkType'] -and $item.LinkType -in @('Junction','SymbolicLink')) {
      throw "Unsafe $Label path=$safePath reason=ReparsePoint"
    }
    if (!$isLeaf) {
      if (!$item.PSIsContainer) { throw "$Label ancestor=$safePath is not a directory" }
    } elseif ($Kind -eq 'Directory') {
      if (!$item.PSIsContainer) { throw "$Label path=$safePath is not a regular directory" }
    } elseif ($item.PSIsContainer) {
      throw "$Label path=$safePath is not a regular file"
    }
  }
  $resolved
}
function Test-SpikeRustToolVersion($Value, [ValidateSet('rust','cargo')][string]$Tool, $Expected = $null, [bool]$HasExpected = $false) {
  if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or $Value.Trim() -cne $Value) {
    throw "Invalid $Tool version"
  }
  $prefix = if ($Tool -eq 'rust') { 'rustc' } else { 'cargo' }
  $pattern = "^(?:$prefix )?1\.100\.0(?: \([0-9a-f]{7,40} \d{4}-\d{2}-\d{2}\))?$"
  if ($Value -cnotmatch $pattern) {
    throw "Unexpected $Tool version"
  }
  if ($HasExpected) {
    if ($Expected -isnot [string] -or $Expected -cnotmatch $pattern) {
      throw "Invalid expected $Tool version"
    }
    if ($Expected -cne '1.100.0' -and $Value -cne $Expected) {
      throw "Mismatched $Tool version"
    }
  }
  $Value
}
function Read-SpikeRustProof($Rust, $Result) {
  if ($Rust -isnot [Collections.IDictionary]) { throw 'Missing controller Rust metadata' }
  if ($Result -isnot [Collections.IDictionary]) { throw 'Missing child Rust proof' }
  if (!$Rust.Contains('commit') -or $Rust['commit'] -isnot [string] -or $Rust['commit'] -cnotmatch '^[0-9a-f]{40}$') {
    throw 'Invalid controller commit metadata'
  }
  if ($Result.Contains('commit') -and ($Result['commit'] -isnot [string] -or $Result['commit'] -cne $Rust['commit'])) {
    throw 'Rust proof commit mismatch'
  }
  $resolvedTarget = Assert-SpikeRegularPath $Rust['target'] 'Directory' 'Rust target'
  $targetPrefix = $resolvedTarget.TrimEnd('\') + '\'
  $resolvedSource = Assert-SpikeRegularPath $Rust['source'] 'Directory' 'Rust source'
  $sourcePrefix = $resolvedSource.TrimEnd('\') + '\'
  $expectedManifest = Assert-SpikeRegularPath (Join-Path $resolvedSource 'bridge\rust\Cargo.toml') 'File' 'Rust manifest'
  $expectedSrcPath = Assert-SpikeRegularPath (Join-Path $resolvedSource 'bridge\rust\tests\support\contract_server.rs') 'File' 'Rust contract-server source'
  if ($Rust.Contains('manifestPath')) {
    if ($Rust['manifestPath'] -isnot [string] -or $Rust['manifestPath'] -match '(^|[\\/])\.\.?($|[\\/])' -or ![IO.Path]::IsPathFullyQualified($Rust['manifestPath']) -or
        ![string]::Equals([IO.Path]::GetFullPath($Rust['manifestPath']), $expectedManifest, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Controller Rust manifest path mismatch'
    }
  }
  if ($Rust.Contains('srcPath')) {
    if ($Rust['srcPath'] -isnot [string] -or $Rust['srcPath'] -match '(^|[\\/])\.\.?($|[\\/])' -or ![IO.Path]::IsPathFullyQualified($Rust['srcPath']) -or
        ![string]::Equals([IO.Path]::GetFullPath($Rust['srcPath']), $expectedSrcPath, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Controller Rust source path mismatch'
    }
  }
  if (!$Rust.Contains('buildLog') -or $Rust['buildLog'] -isnot [string] -or $Rust['buildLog'] -match '(^|[\\/])\.\.?($|[\\/])' -or
      ![IO.Path]::IsPathFullyQualified($Rust['buildLog']) -or $Rust['buildLog'].StartsWith('\\') -or $Rust['buildLog'].IndexOf(':', 2) -ge 0) {
    throw 'Invalid controller Rust build log path'
  }
  $candidateLog = [IO.Path]::GetFullPath($Rust['buildLog'])
  if ($candidateLog.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Controller Rust build log cannot reside inside target'
  }
  if ($Rust.Contains('childRoot') -and $null -ne $Rust['childRoot']) {
    $resolvedChildRoot = Assert-SpikeRegularPath $Rust['childRoot'] 'Directory' 'Rust child root'
    if ($candidateLog.StartsWith($resolvedChildRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Controller Rust build log cannot reside inside childRoot'
    }
  }
  if ($Rust.Contains('root') -and $null -ne $Rust['root']) {
    $resolvedRoot = Assert-SpikeRegularPath $Rust['root'] 'Directory' 'Rust controller root'
    if (!$candidateLog.StartsWith($resolvedRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Controller Rust build log escaped controller root'
    }
  }
  $resolvedBuildLog = Assert-SpikeRegularPath $Rust['buildLog'] 'File' 'Rust build log'
  $buildLogInfo = Get-Item -LiteralPath $resolvedBuildLog -Force
  if ($buildLogInfo.Length -le 0 -or $buildLogInfo.Length -gt 16777216) {
    throw 'Rust build log is empty or exceeds maximum bound'
  }
  if (!$Result.Contains('exitCode') -or ($Result['exitCode'] -isnot [int] -and $Result['exitCode'] -isnot [long]) -or $Result['exitCode'] -ne 0) {
    throw 'Cargo proof did not report exitCode 0'
  }
  if (!$Result.Contains('targetFilesBefore') -or ($Result['targetFilesBefore'] -isnot [int] -and $Result['targetFilesBefore'] -isnot [long]) -or $Result['targetFilesBefore'] -ne 0) {
    throw 'Cargo proof did not start from an empty target directory'
  }
  if (!$Result.Contains('sha256') -or $Result['sha256'] -isnot [string] -or $Result['sha256'] -cnotmatch '^[0-9a-fA-F]{64}$') {
    throw 'Invalid Cargo executable SHA-256'
  }
  if (!$Result.Contains('versions') -or $Result['versions'] -isnot [Collections.IDictionary]) {
    throw 'Missing Rust tool versions in proof'
  }
  if ($Rust.Contains('versions') -and $null -ne $Rust['versions'] -and $Rust['versions'] -isnot [Collections.IDictionary]) {
    throw 'Invalid controller Rust versions metadata'
  }
  $hasExpectedRust = $false; $expectedRustVer = $null
  if ($Rust.Contains('rustVersion')) { $hasExpectedRust = $true; $expectedRustVer = $Rust['rustVersion'] }
  elseif ($Rust.Contains('versions') -and $null -ne $Rust['versions'] -and $Rust['versions'].Contains('rust')) { $hasExpectedRust = $true; $expectedRustVer = $Rust['versions']['rust'] }
  $hasExpectedCargo = $false; $expectedCargoVer = $null
  if ($Rust.Contains('cargoVersion')) { $hasExpectedCargo = $true; $expectedCargoVer = $Rust['cargoVersion'] }
  elseif ($Rust.Contains('versions') -and $null -ne $Rust['versions'] -and $Rust['versions'].Contains('cargo')) { $hasExpectedCargo = $true; $expectedCargoVer = $Rust['versions']['cargo'] }
  $rustVersion = Test-SpikeRustToolVersion $Result['versions']['rust'] 'rust' $expectedRustVer $hasExpectedRust
  $cargoVersion = Test-SpikeRustToolVersion $Result['versions']['cargo'] 'cargo' $expectedCargoVer $hasExpectedCargo
  $normalizedChildRel = Test-SpikeRelativeSubpath $Result['executable'] 'Cargo executable'
  $candidateExe = [IO.Path]::GetFullPath((Join-Path $resolvedTarget $normalizedChildRel))
  if (!$candidateExe.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase) -or $candidateExe.Length -le $targetPrefix.Length) {
    throw 'Cargo executable escaped target directory'
  }
  $matchingArtifacts = [Collections.Generic.List[object]]::new()
  $buildFinished = [Collections.Generic.List[object]]::new()
  $lineCount = 0
  $reader = [IO.StreamReader]::new($resolvedBuildLog, [Text.Encoding]::UTF8, $true)
  try {
    while ($null -ne ($line = $reader.ReadLine())) {
      if ([string]::IsNullOrWhiteSpace($line)) { continue }
      $lineCount++
      if ($lineCount -gt 100000) { throw 'Rust build log exceeded maximum NDJSON line count' }
      $entry = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate -ErrorAction Stop
      if ($entry -isnot [Collections.IDictionary]) { throw 'Malformed Cargo NDJSON record' }
      if ($entry['reason'] -is [string] -and $entry['reason'] -ceq 'build-finished') {
        $buildFinished.Add($entry)
      } elseif ($entry['reason'] -is [string] -and $entry['reason'] -ceq 'compiler-artifact' -and
          $entry['target'] -is [Collections.IDictionary] -and $entry['target']['name'] -is [string] -and
          $entry['target']['name'] -ceq 'contract-server') {
        $matchingArtifacts.Add($entry)
      }
    }
  } finally {
    $reader.Dispose()
  }
  if ($lineCount -eq 0) { throw 'Rust build log contained no NDJSON records' }
  if ($buildFinished.Count -gt 1) { throw 'Multiple Cargo build-finished records found' }
  if ($buildFinished.Count -eq 1) {
    $bf = $buildFinished[0]
    if (!$bf.Contains('success') -or $bf['success'] -isnot [bool] -or !$bf['success']) {
      throw 'Cargo build-finished did not succeed'
    }
  }
  if ($matchingArtifacts.Count -ne 1) { throw 'Expected exactly one contract-server compiler-artifact' }
  $artifact = $matchingArtifacts[0]
  $targetMeta = $artifact['target']
  if (!$targetMeta.Contains('kind') -or $targetMeta['kind'] -isnot [Collections.IList] -or $targetMeta['kind'].Count -ne 1 -or
      $targetMeta['kind'][0] -isnot [string] -or $targetMeta['kind'][0] -cne 'test') {
    throw 'Cargo artifact target kind is not test'
  }
  if ($targetMeta.Contains('test') -and ($targetMeta['test'] -isnot [bool] -or !$targetMeta['test'])) {
    throw 'Cargo artifact target test flag is not true'
  }
  if (!$targetMeta.Contains('src_path') -or $targetMeta['src_path'] -isnot [string] -or
      $targetMeta['src_path'] -match '(^|[\\/])\.\.?($|[\\/])' -or ![IO.Path]::IsPathFullyQualified($targetMeta['src_path'])) {
    throw 'Invalid Cargo artifact src_path'
  }
  $artifactSrc = [IO.Path]::GetFullPath($targetMeta['src_path'])
  if (![string]::Equals($artifactSrc, $expectedSrcPath, [StringComparison]::OrdinalIgnoreCase) -or
      !$artifactSrc.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase) -or
      [IO.Path]::GetRelativePath($resolvedSource, $artifactSrc).Replace('\', '/') -cne 'bridge/rust/tests/support/contract_server.rs') {
    throw 'Cargo artifact src_path does not match verified contract_server.rs'
  }
  if ($artifact.Contains('manifest_path')) {
    if ($artifact['manifest_path'] -isnot [string] -or $artifact['manifest_path'] -match '(^|[\\/])\.\.?($|[\\/])' -or
        ![IO.Path]::IsPathFullyQualified($artifact['manifest_path'])) {
      throw 'Invalid Cargo artifact manifest_path'
    }
    $artifactManifest = [IO.Path]::GetFullPath($artifact['manifest_path'])
    if (![string]::Equals($artifactManifest, $expectedManifest, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetRelativePath($resolvedSource, $artifactManifest).Replace('\', '/') -cne 'bridge/rust/Cargo.toml') {
      throw 'Cargo artifact manifest_path does not match verified Cargo.toml'
    }
  }
  if (!$artifact.Contains('fresh') -or $artifact['fresh'] -isnot [bool] -or $artifact['fresh']) {
    throw 'Cargo artifact was not compiled fresh=false'
  }
  if (!$artifact.Contains('executable') -or $artifact['executable'] -isnot [string] -or
      [string]::IsNullOrWhiteSpace($artifact['executable']) -or $artifact['executable'] -match '[\x00-\x1f]' -or
      $artifact['executable'] -match '(^|[\\/])\.\.?($|[\\/])' -or $artifact['executable'].IndexOf(':', 2) -ge 0 -or
      ![IO.Path]::IsPathFullyQualified($artifact['executable']) -or $artifact['executable'].StartsWith('\\')) {
    throw 'Invalid Cargo artifact executable path'
  }
  $artifactExe = [IO.Path]::GetFullPath($artifact['executable'])
  if (!$artifactExe.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase) -or $artifactExe.Length -le $targetPrefix.Length) {
    throw 'Cargo artifact executable escaped target directory'
  }
  if ($artifact.Contains('filenames')) {
    if ($artifact['filenames'] -isnot [Collections.IList]) { throw 'Invalid Cargo artifact filenames' }
    $matchedFilename = $false
    foreach ($fn in $artifact['filenames']) {
      if ($fn -is [string] -and ![string]::IsNullOrWhiteSpace($fn) -and $fn -notmatch '(^|[\\/])\.\.?($|[\\/])' -and
          [IO.Path]::IsPathFullyQualified($fn) -and [string]::Equals([IO.Path]::GetFullPath($fn), $artifactExe, [StringComparison]::OrdinalIgnoreCase)) {
        $matchedFilename = $true; break
      }
    }
    if (!$matchedFilename) { throw 'Cargo artifact executable missing from filenames' }
  }
  $artifactRel = [IO.Path]::GetRelativePath($resolvedTarget, $artifactExe).Replace('\', '/')
  if ($normalizedChildRel -cne $artifactRel -or ![string]::Equals($candidateExe, $artifactExe, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Cargo executable mismatch against verified build artifact'
  }
  $verifiedExe = Assert-SpikeRegularPath $candidateExe 'File' 'Rust executable'
  if ((Get-Item -LiteralPath $verifiedExe -Force).Length -le 0) {
    throw 'Rust executable file is empty'
  }
  $computedHash = (Get-FileHash -LiteralPath $verifiedExe -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($computedHash -cnotmatch '^[0-9a-f]{64}$' -or $Result['sha256'].ToLowerInvariant() -cne $computedHash) {
    throw 'Cargo executable SHA-256 mismatch'
  }
  [ordered]@{
    exitCode = [int]$Result['exitCode']
    targetFilesBefore = [int]$Result['targetFilesBefore']
    executable = $artifactRel
    sha256 = $computedHash
    rustVersion = $rustVersion
    cargoVersion = $cargoVersion
  }
}
$script:spikeGitSelectors = @('GIT_DIR','GIT_COMMON_DIR','GIT_WORK_TREE','GIT_IMPLICIT_WORK_TREE',
  'GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES','GIT_QUARANTINE_PATH',
  'GIT_NAMESPACE','GIT_PREFIX','GIT_SHALLOW_FILE','GIT_GRAFT_FILE','GIT_REPLACE_REF_BASE',
  'GIT_NO_REPLACE_OBJECTS','GIT_CEILING_DIRECTORIES','GIT_DISCOVERY_ACROSS_FILESYSTEM')
function Invoke-SpikeWithoutGitSelectors([scriptblock]$Action) {
  $saved = @{}
  foreach ($name in $script:spikeGitSelectors) {
    if (Test-Path -LiteralPath "Env:$name") {
      $saved[$name] = (Get-Item -LiteralPath "Env:$name").Value
      Remove-Item -LiteralPath "Env:$name"
    }
  }
  try {
    & $Action
  } finally {
    foreach ($name in $script:spikeGitSelectors) {
      if ($saved.ContainsKey($name)) { Set-Item -LiteralPath "Env:$name" -Value $saved[$name] }
      else { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
    }
  }
}
function Invoke-SpikeCleanGit([string]$RepoRoot, [string[]]$Arguments) {
  Invoke-SpikeWithoutGitSelectors {
    $output = & git -C $RepoRoot @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Clean git command failed: git $($Arguments -join ' ')" }
    $output
  }
}
function Resolve-SpikeRustToolchainSource {
  $rustupHome = [Environment]::GetEnvironmentVariable('RUSTUP_HOME')
  $candidate = $null
  if (![string]::IsNullOrWhiteSpace($rustupHome)) {
    $candidate = Join-Path $rustupHome 'toolchains\1.100.0-x86_64-pc-windows-msvc'
  } else {
    $rustcCmd = Get-Command rustc.exe -ErrorAction SilentlyContinue
    if ($rustcCmd -and $rustcCmd.Source -match '[\\/]toolchains[\\/]1\.100\.0-x86_64-pc-windows-msvc[\\/]bin[\\/]rustc\.exe$') {
      $candidate = Split-Path -Parent (Split-Path -Parent $rustcCmd.Source)
    } else {
      $userProfile = [Environment]::GetEnvironmentVariable('USERPROFILE')
      if (![string]::IsNullOrWhiteSpace($userProfile)) {
        $candidate = Join-Path $userProfile '.rustup\toolchains\1.100.0-x86_64-pc-windows-msvc'
      }
    }
  }
  $resolved = Assert-SpikeRegularPath $candidate 'Directory' 'Rust 1.100.0 toolchain'
  $rustc = Assert-SpikeRegularPath (Join-Path $resolved 'bin\rustc.exe') 'File' 'Rust compiler'
  $cargo = Assert-SpikeRegularPath (Join-Path $resolved 'bin\cargo.exe') 'File' 'Cargo binary'
  $null = Assert-SpikeRegularPath (Join-Path $resolved 'lib') 'Directory' 'Rust toolchain lib'
  Assert-SpikeSealed $rustc; Assert-SpikeSealed $cargo
  $rustcVer = (& $rustc --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0) { throw 'Failed to query pinned rustc version' }
  $cargoVer = (& $cargo --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0) { throw 'Failed to query pinned cargo version' }
  $rustVersion = Test-SpikeRustToolVersion $rustcVer 'rust'
  $cargoVersion = Test-SpikeRustToolVersion $cargoVer 'cargo'
  @{ root = $resolved; rustc = $rustc; cargo = $cargo; rustVersion = $rustVersion; cargoVersion = $cargoVersion }
}
function Resolve-SpikeMsvcAndSdk([string]$VsInstallOverride = '', [string]$SdkRootOverride = '') {
  $progFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
  $vsInstall = $VsInstallOverride
  if ([string]::IsNullOrWhiteSpace($vsInstall)) {
    if ([string]::IsNullOrWhiteSpace($progFilesX86)) { throw 'ProgramFiles(x86) is required for MSVC discovery' }
    $vswhere = Assert-SpikeRegularPath (Join-Path $progFilesX86 'Microsoft Visual Studio\Installer\vswhere.exe') 'File' 'Visual Studio Locator'
    Assert-SpikeSealed $vswhere
    $vsPaths = @(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
    if ($LASTEXITCODE -ne 0 -or !$vsPaths.Count) { throw 'Missing x64 MSVC Visual Studio installation' }
    $vsInstall = [string]$vsPaths[0].Trim()
  }
  $resolvedVs = Assert-SpikeRegularPath $vsInstall 'Directory' 'Visual Studio installation'
  $msvcRoot = Assert-SpikeRegularPath (Join-Path $resolvedVs 'VC\Tools\MSVC') 'Directory' 'MSVC tools directory'
  $vcVerDir = Get-ChildItem -LiteralPath $msvcRoot -Directory -Force | Where-Object Name -match '^\d+\.\d+\.\d+$' | Sort-Object { [version]$_.Name } | Select-Object -Last 1
  if (!$vcVerDir) { throw 'Missing MSVC toolset version directory' }
  $vcTools = Assert-SpikeRegularPath $vcVerDir.FullName 'Directory' 'MSVC version directory'
  $vcBin = Assert-SpikeRegularPath (Join-Path $vcTools 'bin\Hostx64\x64') 'Directory' 'MSVC x64 bin'
  $linker = Assert-SpikeRegularPath (Join-Path $vcBin 'link.exe') 'File' 'MSVC x64 linker'
  Assert-SpikeSealed $linker
  $vcInclude = Assert-SpikeRegularPath (Join-Path $vcTools 'include') 'Directory' 'MSVC include'
  $vcLib = Assert-SpikeRegularPath (Join-Path $vcTools 'lib\x64') 'Directory' 'MSVC x64 lib'

  $sdkCandidate = if (![string]::IsNullOrWhiteSpace($SdkRootOverride)) {
    $SdkRootOverride
  } else {
    if ([string]::IsNullOrWhiteSpace($progFilesX86)) { throw 'ProgramFiles(x86) is required for Windows SDK discovery' }
    Join-Path $progFilesX86 'Windows Kits\10'
  }
  $sdkRoot = Assert-SpikeRegularPath $sdkCandidate 'Directory' 'Windows SDK root'
  $sdkLibRoot = Assert-SpikeRegularPath (Join-Path $sdkRoot 'Lib') 'Directory' 'Windows SDK Lib'
  $sdkVerDir = Get-ChildItem -LiteralPath $sdkLibRoot -Directory -Force | Where-Object Name -match '^\d+\.\d+\.\d+\.\d+$' | Sort-Object { [version]$_.Name } | Select-Object -Last 1
  if (!$sdkVerDir) { throw 'Missing Windows 10 SDK version directory' }
  $sdkVersion = $sdkVerDir.Name
  $sdkIncBase = Assert-SpikeRegularPath (Join-Path $sdkRoot "Include\$sdkVersion") 'Directory' 'Windows SDK Include'
  $sdkIncludes = [Collections.Generic.List[string]]::new()
  foreach ($sub in @('ucrt','shared','um')) {
    $sdkIncludes.Add((Assert-SpikeRegularPath (Join-Path $sdkIncBase $sub) 'Directory' "Windows SDK Include $sub"))
  }
  foreach ($opt in @('winrt','cppwinrt')) {
    $optPath = Join-Path $sdkIncBase $opt
    if (Test-Path -LiteralPath $optPath) {
      $sdkIncludes.Add((Assert-SpikeRegularPath $optPath 'Directory' "Windows SDK Include $opt"))
    }
  }
  $sdkLibUcrt = Assert-SpikeRegularPath (Join-Path $sdkLibRoot "$sdkVersion\ucrt\x64") 'Directory' 'Windows SDK ucrt lib'
  $sdkLibUm = Assert-SpikeRegularPath (Join-Path $sdkLibRoot "$sdkVersion\um\x64") 'Directory' 'Windows SDK um lib'
  $kernelLib = Assert-SpikeRegularPath (Join-Path $sdkLibUm 'kernel32.lib') 'File' 'Windows SDK kernel32.lib'
  Assert-SpikeSealed $kernelLib
  @{
    msvcVersion = $vcVerDir.Name; sdkVersion = $sdkVersion; vcBin = $vcBin; linker = $linker
    linkerSha256 = (Get-FileHash -LiteralPath $linker -Algorithm SHA256).Hash.ToLowerInvariant()
    include = (@($vcInclude) + @($sdkIncludes)) -join ';'
    lib = (@($vcLib, $sdkLibUcrt, $sdkLibUm)) -join ';'
  }
}
function Copy-SpikeRustToolchain([string]$SourceRoot, [string]$DestRoot) {
  $null = New-Item -ItemType Directory -Path $DestRoot
  foreach ($sub in @('bin','lib')) {
    $srcDir = Assert-SpikeRegularPath (Join-Path $SourceRoot $sub) 'Directory' "Rust toolchain $sub"
    Copy-Item -LiteralPath $srcDir -Destination $DestRoot -Recurse
  }
  foreach ($opt in @('libexec','etc')) {
    $optDir = Join-Path $SourceRoot $opt
    if (Test-Path -LiteralPath $optDir) {
      $null = Assert-SpikeRegularPath $optDir 'Directory' "Rust toolchain $opt"
      Copy-Item -LiteralPath $optDir -Destination $DestRoot -Recurse
    }
  }
  foreach ($rel in @('bin\rustc.exe','bin\cargo.exe')) {
    $srcFile = Join-Path $SourceRoot $rel
    $dstFile = Assert-SpikeRegularPath (Join-Path $DestRoot $rel) 'File' "Copied $rel"
    if ((Get-FileHash -LiteralPath $srcFile -Algorithm SHA256).Hash -cne (Get-FileHash -LiteralPath $dstFile -Algorithm SHA256).Hash) {
      throw "Rust toolchain copy bytes differ for $rel"
    }
  }
  $seal = Get-SpikeTreeSeal $DestRoot
  @{ root = $DestRoot; rustc = (Join-Path $DestRoot 'bin\rustc.exe'); cargo = (Join-Path $DestRoot 'bin\cargo.exe'); files = $seal.files; sha256 = $seal.sha256 }
}
function Install-SpikeRust($Manifest, [string]$Source, [string]$Commit) {
  if ($Manifest -isnot [Collections.IDictionary]) { throw 'Missing controller manifest for Rust installation' }
  if ($Commit -isnot [string] -or $Commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid commit for Rust installation' }
  $resolvedRoot = Assert-SpikeRegularPath $Manifest['root'] 'Directory' 'Rust controller root'
  $resolvedChildRoot = Assert-SpikeRegularPath $Manifest['childRoot'] 'Directory' 'Rust child root'
  $resolvedSource = Assert-SpikeRegularPath $Source 'Directory' 'Rust checkout source'
  $null = Assert-SpikeRegularPath (Join-Path $resolvedSource 'bridge\rust\Cargo.toml') 'File' 'Rust source Cargo.toml'
  $null = Assert-SpikeRegularPath (Join-Path $resolvedSource 'bridge\rust\Cargo.lock') 'File' 'Rust source Cargo.lock'
  $null = Assert-SpikeRegularPath (Join-Path $resolvedSource 'bridge\rust\tests\support\contract_server.rs') 'File' 'Rust source contract_server.rs'

  $targetDir = Join-Path $resolvedChildRoot 'target'
  if ([IO.Directory]::Exists($targetDir) -or [IO.File]::Exists($targetDir) -or (Get-Item -LiteralPath $targetDir -Force -ErrorAction SilentlyContinue)) {
    throw 'Rust target directory must not preexist before cold preparation'
  }
  $headCommit = (Invoke-SpikeCleanGit $resolvedSource @('rev-parse','HEAD') | Out-String).Trim()
  if ($headCommit -cne $Commit) { throw 'Rust checkout HEAD does not match controller commit' }
  $archiveEntries = [Collections.Generic.List[string]]::new()
  $archiveEntries.Add('bridge/rust')
  foreach ($extraPath in @('tests/fixtures','rust-toolchain.toml')) {
    $null = Invoke-SpikeWithoutGitSelectors {
      & git -C $resolvedSource cat-file -e "$Commit`:$extraPath" 2>$null
      if ($LASTEXITCODE -eq 0) { $archiveEntries.Add($extraPath) }
    }
  }
  if ($archiveEntries.Contains('rust-toolchain.toml')) {
    $tcToml = (Invoke-SpikeCleanGit $resolvedSource @('show', "$Commit`:rust-toolchain.toml") | Out-String)
    if ($tcToml -notmatch 'channel\s*=\s*"1\.100\.0"') { throw 'Committed rust-toolchain.toml does not pin 1.100.0' }
  }
  $toolchainInfo = Resolve-SpikeRustToolchainSource
  $msvcInfo = Resolve-SpikeMsvcAndSdk
  $sourceCargoEnv = [Environment]::GetEnvironmentVariable('CARGO_HOME')
  $sourceCargoCandidate = if (![string]::IsNullOrWhiteSpace($sourceCargoEnv)) { $sourceCargoEnv } else { Join-Path ([Environment]::GetEnvironmentVariable('USERPROFILE')) '.cargo' }
  $sourceCargoHome = Assert-SpikeRegularPath $sourceCargoCandidate 'Directory' 'Controller Cargo cache'

  $rustRoot = Join-Path $resolvedRoot 'rust'
  if (Test-Path -LiteralPath $rustRoot) { throw 'Rust controller directory already exists' }
  $stagedSource = Join-Path $rustRoot 'source'
  $toolchainDest = Join-Path $rustRoot 'toolchain'
  $cargoHome = Join-Path $rustRoot 'cargo-home'
  $vendorDir = Join-Path $cargoHome 'vendor'
  $null = New-Item -ItemType Directory -Path $stagedSource,$cargoHome
  $sid = if ($Manifest.Contains('sid')) { [string]$Manifest['sid'] } else { '' }
  if (![string]::IsNullOrWhiteSpace($sid)) { Set-SpikeAcl $rustRoot $sid }
  $tarFile = Join-Path $rustRoot 'source.tar'
  try {
    $null = Invoke-SpikeCleanGit $resolvedSource (@('archive','--format=tar','-o',$tarFile,$Commit,'--') + @($archiveEntries))
    & "$env:SystemRoot\System32\tar.exe" -xf $tarFile -C $stagedSource
    if ($LASTEXITCODE -ne 0) { throw 'Failed to extract committed Rust source archive' }
  } finally {
    if (Test-Path -LiteralPath $tarFile) { Remove-Item -LiteralPath $tarFile -Force }
  }
  $stagedManifest = Assert-SpikeRegularPath (Join-Path $stagedSource 'bridge\rust\Cargo.toml') 'File' 'Staged Rust manifest'
  $stagedLock = Assert-SpikeRegularPath (Join-Path $stagedSource 'bridge\rust\Cargo.lock') 'File' 'Staged Rust lockfile'
  $stagedContract = Assert-SpikeRegularPath (Join-Path $stagedSource 'bridge\rust\tests\support\contract_server.rs') 'File' 'Staged contract_server.rs'
  $toolchainCopy = Copy-SpikeRustToolchain $toolchainInfo.root $toolchainDest

  $savedVendorEnv = @{}
  foreach ($vk in @('CARGO_HOME','RUSTC','PATH')) {
    if (Test-Path -LiteralPath "Env:$vk") { $savedVendorEnv[$vk] = (Get-Item -LiteralPath "Env:$vk").Value }
  }
  try {
    Set-Item -LiteralPath 'Env:CARGO_HOME' -Value $sourceCargoHome
    Set-Item -LiteralPath 'Env:RUSTC' -Value $toolchainCopy.rustc
    Set-Item -LiteralPath 'Env:PATH' -Value "$([IO.Path]::GetDirectoryName($toolchainCopy.rustc));$($msvcInfo.vcBin);$env:SystemRoot\System32"
    & $toolchainCopy.cargo vendor --offline --locked --manifest-path $stagedManifest $vendorDir 1>$null 2>"$rustRoot\cargo-vendor.stderr"
    if ($LASTEXITCODE -ne 0) { throw "Offline Cargo vendoring failed with exit $LASTEXITCODE" }
  } finally {
    foreach ($vk in @('CARGO_HOME','RUSTC','PATH')) {
      if ($savedVendorEnv.ContainsKey($vk)) { Set-Item -LiteralPath "Env:$vk" -Value $savedVendorEnv[$vk] }
      else { Remove-Item -LiteralPath "Env:$vk" -ErrorAction SilentlyContinue }
    }
  }
  if (!@(Get-ChildItem -LiteralPath $vendorDir -Directory -Force).Count) { throw 'Vendored Cargo directory is empty' }
  $vendorFwd = $vendorDir.Replace('\', '/')
  $configToml = @"
[source.crates-io]
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "$vendorFwd"

[net]
offline = true
"@
  [IO.File]::WriteAllText((Join-Path $cargoHome 'config.toml'), $configToml, [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText((Join-Path $cargoHome '.package-cache'), '', [Text.UTF8Encoding]::new($false))
  foreach ($file in Get-ChildItem -LiteralPath $cargoHome -Recurse -File -Force) { $file.IsReadOnly = $true }

  if (![string]::IsNullOrWhiteSpace($sid)) { Set-SpikeAcl $rustRoot $sid }
  $sourceSeal = Get-SpikeTreeSeal $stagedSource
  $cargoSeal = Get-SpikeTreeSeal $cargoHome

  $null = New-Item -ItemType Directory -Path $targetDir
  if (![string]::IsNullOrWhiteSpace($sid)) { Set-SpikeAcl $targetDir $sid 'Modify' }
  $resolvedTarget = Assert-SpikeRegularPath $targetDir 'Directory' 'Rust target'
  if (@(Get-ChildItem -LiteralPath $resolvedTarget -Force).Count -ne 0) { throw 'Rust target directory was not empty after creation' }

  @{
    root = $resolvedRoot; childRoot = $resolvedChildRoot; target = $resolvedTarget; source = $stagedSource
    manifestPath = $stagedManifest; lockPath = $stagedLock; srcPath = $stagedContract
    buildLog = (Join-Path $resolvedRoot 'Child-before.log'); commit = $Commit
    toolchain = $toolchainCopy.root; rustc = $toolchainCopy.rustc; cargo = $toolchainCopy.cargo
    cargoHome = $cargoHome; vcBin = $msvcInfo.vcBin; include = $msvcInfo.include; lib = $msvcInfo.lib
    rustVersion = $toolchainInfo.rustVersion; cargoVersion = $toolchainInfo.cargoVersion
    msvcVersion = $msvcInfo.msvcVersion; sdkVersion = $msvcInfo.sdkVersion
    linker = $msvcInfo.linker; linkerSha256 = $msvcInfo.linkerSha256
    sourceFiles = $sourceSeal.files; sourceSha256 = $sourceSeal.sha256
    cargoHomeFiles = $cargoSeal.files; cargoHomeSha256 = $cargoSeal.sha256
    toolchainFiles = $toolchainCopy.files; toolchainSha256 = $toolchainCopy.sha256
  }
}
function Invoke-SpikeRustBuild($Rust) {
  if ($Rust -isnot [Collections.IDictionary]) { throw 'Missing Rust build configuration' }
  $resolvedSource = Assert-SpikeRegularPath $Rust['source'] 'Directory' 'Rust build source'
  $resolvedTarget = Assert-SpikeRegularPath $Rust['target'] 'Directory' 'Rust build target'
  $resolvedRustc = Assert-SpikeRegularPath $Rust['rustc'] 'File' 'Rust compiler'
  $resolvedCargo = Assert-SpikeRegularPath $Rust['cargo'] 'File' 'Cargo binary'
  $resolvedCargoHome = Assert-SpikeRegularPath $Rust['cargoHome'] 'Directory' 'Vendored CARGO_HOME'
  $resolvedVcBin = Assert-SpikeRegularPath $Rust['vcBin'] 'Directory' 'MSVC x64 bin'
  if ([string]::IsNullOrWhiteSpace([string]$Rust['include']) -or [string]::IsNullOrWhiteSpace([string]$Rust['lib'])) {
    throw 'Missing MSVC/SDK INCLUDE or LIB environment'
  }
  $targetFilesBefore = @(Get-ChildItem -LiteralPath $resolvedTarget -Recurse -Force).Count
  if ($targetFilesBefore -ne 0) { throw 'CARGO_TARGET_DIR is not empty before cold Rust link' }

  $envKeys = @('RUSTC','CARGO_HOME','CARGO_TARGET_DIR','INCLUDE','LIB','PATH','RUSTUP_HOME','RUSTUP_TOOLCHAIN','RUSTFLAGS','CARGO_ENCODED_RUSTFLAGS','CARGO_BUILD_TARGET_DIR')
  $savedEnv = @{}
  foreach ($k in $envKeys) {
    if (Test-Path -LiteralPath "Env:$k") { $savedEnv[$k] = (Get-Item -LiteralPath "Env:$k").Value }
  }
  $foundExes = [Collections.Generic.List[string]]::new()
  try {
    Set-Item -LiteralPath 'Env:RUSTC' -Value $resolvedRustc
    Set-Item -LiteralPath 'Env:CARGO_HOME' -Value $resolvedCargoHome
    Set-Item -LiteralPath 'Env:CARGO_TARGET_DIR' -Value $resolvedTarget
    Set-Item -LiteralPath 'Env:INCLUDE' -Value ([string]$Rust['include'])
    Set-Item -LiteralPath 'Env:LIB' -Value ([string]$Rust['lib'])
    Set-Item -LiteralPath 'Env:PATH' -Value "$([IO.Path]::GetDirectoryName($resolvedRustc));$resolvedVcBin;$env:SystemRoot\System32"
    foreach ($clearKey in @('RUSTUP_HOME','RUSTUP_TOOLCHAIN','RUSTFLAGS','CARGO_ENCODED_RUSTFLAGS','CARGO_BUILD_TARGET_DIR')) {
      Remove-Item -LiteralPath "Env:$clearKey" -ErrorAction SilentlyContinue
    }

    $rustcVer = (& $resolvedRustc --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Child rustc --version failed' }
    $cargoVer = (& $resolvedCargo --version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Child cargo --version failed' }
    $expectedRust = if ($Rust.Contains('rustVersion')) { $Rust['rustVersion'] } else { $null }
    $expectedCargo = if ($Rust.Contains('cargoVersion')) { $Rust['cargoVersion'] } else { $null }
    $rustVersion = Test-SpikeRustToolVersion $rustcVer 'rust' $expectedRust ($null -ne $expectedRust)
    $cargoVersion = Test-SpikeRustToolVersion $cargoVer 'cargo' $expectedCargo ($null -ne $expectedCargo)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $resolvedCargo
    $psi.WorkingDirectory = $resolvedSource
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    foreach ($arg in @('test','--offline','--locked','--manifest-path','bridge/rust/Cargo.toml','--test','contract-server','--no-run','--message-format=json')) {
      $psi.ArgumentList.Add($arg)
    }
    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    $started = $false
    try {
      $started = $proc.Start()
      if (!$started) { throw 'Failed to start Cargo process' }
      while ($null -ne ($line = $proc.StandardOutput.ReadLine())) {
        [Console]::Out.WriteLine($line)
        if ($line.Contains('"compiler-artifact"') -and $line.Contains('"contract-server"')) {
          try {
            $parsed = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate
            if ($parsed -is [Collections.IDictionary] -and $parsed['reason'] -ceq 'compiler-artifact' -and
                $parsed['target'] -is [Collections.IDictionary] -and $parsed['target']['name'] -ceq 'contract-server' -and
                $parsed['executable'] -is [string]) {
              $foundExes.Add($parsed['executable'])
            }
          } catch {}
        }
      }
      [Console]::Out.Flush()
      $proc.WaitForExit()
      $cargoExit = $proc.ExitCode
    } finally {
      try {
        if ($started -and !$proc.HasExited) {
          $proc.Kill($true)
          if (!$proc.WaitForExit(5000)) {
            throw 'Owned Cargo process tree did not exit after termination'
          }
        }
      } finally {
        $proc.Dispose()
      }
    }
    if ($cargoExit -ne 0) { throw "Cargo cold contract-server build failed with exit $cargoExit" }
  } finally {
    foreach ($k in $envKeys) {
      if ($savedEnv.ContainsKey($k)) { Set-Item -LiteralPath "Env:$k" -Value $savedEnv[$k] }
      else { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    }
  }
  if ($foundExes.Count -ne 1) { throw 'Cargo build did not emit exactly one contract-server executable' }
  $exeFull = [IO.Path]::GetFullPath($foundExes[0])
  $targetPrefix = $resolvedTarget.TrimEnd('\') + '\'
  if (!$exeFull.StartsWith($targetPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Cargo emitted executable outside target directory' }
  $verifiedExe = Assert-SpikeRegularPath $exeFull 'File' 'Built contract-server executable'
  $relExe = [IO.Path]::GetRelativePath($resolvedTarget, $verifiedExe).Replace('\', '/')
  $sha256 = (Get-FileHash -LiteralPath $verifiedExe -Algorithm SHA256).Hash.ToLowerInvariant()
  @{
    exitCode = [int]$cargoExit
    targetFilesBefore = [int]$targetFilesBefore
    executable = $relExe
    sha256 = $sha256
    versions = @{
      rust = $rustVersion
      cargo = $cargoVersion
    }
  }
}
function Wait-SpikeFile([string]$Path, [int]$Seconds = 30) {
  $until = (Get-SpikeTick) + $Seconds * [Diagnostics.Stopwatch]::Frequency
  while (!(Test-Path -LiteralPath $Path)) { if ((Get-SpikeTick) -gt $until) { throw "Timed out waiting for $([IO.Path]::GetFileName($Path))" }; Start-Sleep -Milliseconds 50 }
  Read-SpikeJson $Path
}
function Test-SpikeProbeWindow($Manifest, $Arm) { (Get-SpikeTick) -lt $Arm.deadline -and !(Test-Path -LiteralPath "$($Manifest.root)\recovery-fence.json") }
function Wait-SpikeProbeRelease($Manifest, $Arm) {
  while (Test-SpikeProbeWindow $Manifest $Arm) {
    if (Test-Path -LiteralPath "$($Manifest.root)\release.json") { return (Test-SpikeProbeWindow $Manifest $Arm) }
    Start-Sleep -Milliseconds 25
  }
  $false
}
function Start-SpikeMode($Manifest, [string]$ChildMode, [pscredential]$Credential, [string]$ChildStage = 'before') {
  $argList = @('-NoProfile','-File',"`"$($Manifest.script)`"",'-Mode',$ChildMode,'-State',"`"$($Manifest.root)\manifest.json`"",'-Stage',$ChildStage)
  if ($ChildMode -in @('Supervisor','Monitor') -and $Manifest.offlineVmFlag) {
    $argList += @('-AllowOfflineVm','-OfflineVmReceipt',"`"$($Manifest.offlineVmReceipt)`"")
  }
  $options = @{ FilePath = $Manifest.pwsh; ArgumentList = $argList; WorkingDirectory = $Manifest.root; WindowStyle = 'Hidden'; PassThru = $true }
  $logRoot = $Manifest.root
  $options.RedirectStandardOutput = "$logRoot\$ChildMode-$ChildStage.log"; $options.RedirectStandardError = "$logRoot\$ChildMode-$ChildStage.stderr"
  if ($Credential) {
    $clean = @{}; foreach ($item in Get-ChildItem Env:) { $clean[$item.Name] = $null }
    foreach ($name in @('SystemRoot','WINDIR','ComSpec','SystemDrive')) { $clean[$name] = [Environment]::GetEnvironmentVariable($name) }
    $clean.PATH = "$([IO.Path]::GetDirectoryName($Manifest.node));$([IO.Path]::GetDirectoryName($Manifest.pwsh));$env:SystemRoot\System32"
    $clean.TEMP = $Manifest.childRoot; $clean.TMP = $Manifest.childRoot; $clean.USERPROFILE = $Manifest.childRoot
    $options.Credential = $Credential; $options.LoadUserProfile = $true; $options.Environment = $clean
  }
  Start-Process @options
}
function Invoke-SpikeChild($Manifest, [string]$ChildStage) {
  $keep = @{}; foreach ($name in @('SystemRoot','WINDIR','ComSpec','SystemDrive')) { $keep[$name] = [Environment]::GetEnvironmentVariable($name) }
  foreach ($item in Get-ChildItem Env:) { [Environment]::SetEnvironmentVariable($item.Name, $null) }
  foreach ($name in $keep.Keys) { [Environment]::SetEnvironmentVariable($name, $keep[$name]) }
  $env:PATH = "$([IO.Path]::GetDirectoryName($Manifest.node));$([IO.Path]::GetDirectoryName($Manifest.pwsh));$env:SystemRoot\System32"
  $env:TEMP = $Manifest.childRoot; $env:TMP = $Manifest.childRoot; $env:USERPROFILE = $Manifest.childRoot
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $groups = @($identity.Groups | ForEach-Object Value)
  if ($identity.User.Value -cne $Manifest.sid -or $groups -contains 'S-1-5-32-544' -or $groups -contains 'S-1-5-32-556' -or ([Security.Principal.WindowsPrincipal]$identity).IsInRole('Administrators')) { throw 'Child is not the expected standard token' }
  $privileges = @(& "$env:SystemRoot\System32\whoami.exe" /priv /fo csv /nh)
  if ($LASTEXITCODE -ne 0 -or ($privileges -join '') -match 'Se(Debug|LoadDriver|Tcb|TakeOwnership|Impersonate|Backup|Restore)Privilege') { throw 'Unexpected child token privilege' }
  if ((Get-Content -LiteralPath "$($Manifest.root)\canary" -Raw).Trim() -cne 'immutable-t00') { throw 'Canary could not be read' }
  foreach ($target in @("$($Manifest.root)\canary", "$($Manifest.root)\forbidden")) {
    $denied = $false
    try { [IO.File]::WriteAllText($target, 'forbidden') } catch [UnauthorizedAccessException] { $denied = $true }
    if (!$denied) { throw 'Controller write was permitted' }
  }
  $profileCheck = Join-Path $env:USERPROFILE 'profile-check'; 'writable' | Set-Content -LiteralPath $profileCheck
  if ($ChildStage -eq 'during') {
    Save-SpikeJson @{ sid = $identity.User.Value; pid = $PID } "$($Manifest.childRoot)\ready.json"
    $arm = Wait-SpikeFile "$($Manifest.root)\arm.json" 60
    if (!(Wait-SpikeProbeRelease $Manifest $arm)) { return }
  }
  $start = Get-SpikeTick
  if ($ChildStage -eq 'during' -and !(Test-SpikeProbeWindow $Manifest $arm)) { return }
  $rows = @(& $Manifest.node $Manifest.probe $Manifest.address '443')
  if ($LASTEXITCODE -ne 0 -or $rows.Count -ne 1) { throw 'Finite Node probe failed' }
  $probe = $rows[0] | ConvertFrom-Json -AsHashtable
  Assert-SpikeProbe $probe ($ChildStage -ne 'during')
  $result = @{ sid = $identity.User.Value; groups = $groups; privileges = $privileges; canaryDenied = $true; outputWritable = $true; profileWritable = $true; start = $start; probe = $probe }
  if ($Manifest.scenario -eq 'connected-preflight') {
    $nodeVersion = & $Manifest.node --version
    if ($LASTEXITCODE -ne 0) { throw 'Node version check failed under the standard token' }
    $result.pid = $PID
    $result.versions = @{ powershell = $PSVersionTable.PSVersion.ToString(); node = $nodeVersion }
    $env:PLAYWRIGHT_BROWSERS_PATH = $Manifest.browser.cache
    $env:LOCALAPPDATA = Join-Path $Manifest.childRoot 'local-app-data'; $env:APPDATA = Join-Path $Manifest.childRoot 'app-data'
    New-Item -ItemType Directory -Path $env:LOCALAPPDATA,$env:APPDATA | Out-Null
    $rows = @(& $Manifest.node $Manifest.browser.probe $Manifest.browser.executable)
    if ($LASTEXITCODE -ne 0 -or $rows.Count -ne 1 -or $rows[0].Length -gt 1024) { throw 'Standard-token Chromium headless probe failed' }
    $result.browser = $rows[0] | ConvertFrom-Json -AsHashtable -NoEnumerate
    $result.rust = Invoke-SpikeRustBuild $Manifest.rust
  } elseif ($Manifest.scenario -eq 'connected-full-suite' -and $ChildStage -eq 'before') {
    $result.pid = $PID
    $result.versions = @{ powershell = $PSVersionTable.PSVersion.ToString(); node = (& $Manifest.node --version) }
    $checkoutInfo = Initialize-T00ChildCheckout -Staging $Manifest.fullSuiteStaging
    if ($checkoutInfo -isnot [Collections.IDictionary]) { throw 'Initialize-T00ChildCheckout returned non-dictionary output' }
    $null = New-T00ChildEnvironment -Staging $Manifest.fullSuiteStaging -ChildRoot $Manifest.childRoot -Apply
    $result.checkout = $checkoutInfo
    $result.cargoTargetDir = $env:CARGO_TARGET_DIR
    $coldSummary = Invoke-T00FullSuite -CheckoutPath $checkoutInfo.checkout -OutputRoot (Join-Path $Manifest.childRoot 'full-suite-cold') -PwshExe $Manifest.fullSuiteStaging.pwsh -TargetMode Cold -TargetDir $env:CARGO_TARGET_DIR -BudgetSeconds 70.0
    if ($coldSummary -isnot [Collections.IDictionary]) { throw 'Cold Invoke-T00FullSuite returned non-dictionary output' }
    $warmSummary = Invoke-T00FullSuite -CheckoutPath $checkoutInfo.checkout -OutputRoot (Join-Path $Manifest.childRoot 'full-suite-warm') -PwshExe $Manifest.fullSuiteStaging.pwsh -TargetMode Warm -TargetDir $env:CARGO_TARGET_DIR -BudgetSeconds 70.0
    if ($warmSummary -isnot [Collections.IDictionary]) { throw 'Warm Invoke-T00FullSuite returned non-dictionary output' }
    $result.coldFullSuite = $coldSummary
    $result.warmFullSuite = $warmSummary
  } elseif ($Manifest.scenario -eq 'disconnected-full-suite' -and $ChildStage -eq 'during') {
    $result.pid = $PID
    $checkoutInfo = Initialize-T00ChildCheckout -Staging $Manifest.fullSuiteStaging
    if ($checkoutInfo -isnot [Collections.IDictionary]) { throw 'Initialize-T00ChildCheckout returned non-dictionary output' }
    $null = New-T00ChildEnvironment -Staging $Manifest.fullSuiteStaging -ChildRoot $Manifest.childRoot -Apply
    $result.checkout = $checkoutInfo
    $result.cargoTargetDir = $env:CARGO_TARGET_DIR
    $fullSummary = Invoke-T00FullSuite -CheckoutPath $checkoutInfo.checkout -OutputRoot (Join-Path $Manifest.childRoot 'full-suite-during') -PwshExe $Manifest.fullSuiteStaging.pwsh -TargetMode Cold -TargetDir $env:CARGO_TARGET_DIR -BudgetSeconds 70.0
    if ($fullSummary -isnot [Collections.IDictionary]) { throw 'Disconnected Invoke-T00FullSuite returned non-dictionary output' }
    $result.fullSuite = $fullSummary
  }
  $result.end = Get-SpikeTick
  Save-SpikeJson $result "$($Manifest.childRoot)\$ChildStage.json"
}
function Invoke-SpikeWatchdog($Manifest) {
  if ((Get-SpikeSid) -cne 'S-1-5-18') { throw 'Recovery requires SYSTEM' }
  Assert-SpikeManifest $Manifest
  foreach ($path in @($Manifest.root,$script:spikeSource,$State,$Manifest.pwsh,$Manifest.node)) { Assert-SpikeSealed $path $Manifest.controllerSid }
  if ($script:spikeSource -cne $Manifest.script -or (Get-FileHash $script:spikeSource).Hash.ToLowerInvariant() -cne $Manifest.scriptHash) { throw 'Recovery script identity mismatch' }
  if ($Manifest.containmentScript) {
    Assert-SpikeSealed $Manifest.containmentScript $Manifest.controllerSid
    if ((Get-FileHash $Manifest.containmentScript).Hash.ToLowerInvariant() -cne $Manifest.containmentHash) { throw 'Containment module identity mismatch' }
  }
  if ($Manifest.prepScript) {
    Assert-SpikeSealed $Manifest.prepScript $Manifest.controllerSid
    if ((Get-FileHash $Manifest.prepScript).Hash.ToLowerInvariant() -cne $Manifest.prepHash) { throw 'Full-suite prep module identity mismatch' }
  }
  $trackingNames = @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(GITHUB_|ACTIONS_|RUNNER_TRACKING_ID$)' -and $_.Name -cne 'ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE' } | Select-Object -ExpandProperty Name); $trackingAbsent = !$trackingNames.Count # The runner action archive cache is not a tracking marker.
  $ancestors = @(); $ancestor = $PID
  while ($ancestor -gt 0) { $row = Get-CimInstance Win32_Process -Filter "ProcessId=$ancestor"; if (!$row) { break }; $ancestors += $ancestor; $ancestor = $row.ParentProcessId; if ($ancestor -in $ancestors) { throw 'Cyclic process ancestry' } }
  $supervisor = Read-SpikeJson "$($Manifest.root)\supervisor.json"
  foreach ($identity in @($supervisor,(Read-SpikeJson "$($Manifest.root)\child.json"))) {
    $process = Get-Process -Id $identity.id -ErrorAction Stop
    if ($process.StartTime.ToUniversalTime().Ticks -ne $identity.start) { throw 'Pre-arm process identity mismatch' }
    $null = $process.Handle
    $script:spikeHandles[[string]$identity.id] = $process
  }
  $adapterObjects = @(Get-NetAdapter -IncludeHidden)
  foreach ($adapter in $Manifest.adapters) {
    $matches = @(Get-SpikeAdapterMatches $adapter $adapterObjects)
    if ($matches.Count -ne 1) { throw 'Pre-arm adapter identity mismatch' }
    $script:spikeAdapterHandles[$adapter.guid] = $matches[0]
  }
  $snapshotAdapters = (Get-SpikeInventory).adapters; $ack = @{ pid = $PID; sid = 'S-1-5-18'; trackingAbsent = $trackingAbsent; independent = ($Manifest.mainPid -notin $ancestors -and $supervisor.id -notin $ancestors); ancestors = $ancestors; snapshot = (Get-SpikeAdapterKey $snapshotAdapters) }
  try { Assert-SpikeAck $ack $Manifest } catch {
    $keyHashes = @((Get-SpikeAdapterKey $Manifest.adapters),$ack.snapshot) | ForEach-Object { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$_))).ToLowerInvariant() }
    $script:ackFailure = @{ trackingNames = $trackingNames; mainInAncestors = $Manifest.mainPid -in $ancestors; supervisorInAncestors = $supervisor.id -in $ancestors; expectedAdapterCount = @($Manifest.adapters).Count; actualAdapterCount = @($snapshotAdapters).Count; expectedKeyHash = $keyHashes[0]; actualKeyHash = $keyHashes[1] }; throw }
  Save-SpikeJson $ack "$($Manifest.root)\ack.json"
  $arm = Wait-SpikeFile "$($Manifest.root)\arm.json" 60
  Assert-SpikeArm $arm $Manifest
  $containmentJob = $null
  try {
    $activeProcLimit = if ($Manifest.activeProcessLimit) { [int]$Manifest.activeProcessLimit } else { 128 }
    $jobMemLimit = if ($Manifest.jobMemoryLimitBytes) { [int64]$Manifest.jobMemoryLimitBytes } else { [int64]6442450944 }
    $containmentJob = New-T00ContainmentJob -Identity $arm.child -ActiveProcessLimit $activeProcLimit -JobMemoryLimitBytes $jobMemLimit
    if (!$containmentJob -or $containmentJob.isProcessInJob -ne $true) { throw 'Child process could not be confirmed inside Win32 containment Job Object' }
    Save-SpikeJson @{ deadline = $arm.deadline; tick = (Get-SpikeTick); containment = @{ targetPid = $containmentJob.targetPid; isProcessInJob = $containmentJob.isProcessInJob; limits = $containmentJob.limits } } "$($Manifest.root)\armed.json"
    $recovery = Invoke-SpikeRecovery $Manifest $arm "$($Manifest.root)\recovery.json" $containmentJob
    if (!$recovery.pass) { throw 'Watchdog recovery failed; the spike is NO-GO' }
  } finally {
    if ($containmentJob) { Close-T00ContainmentJob -Job $containmentJob }
  }
}
function Invoke-SpikeMonitor($Manifest) {
  Assert-SpikeHost (Get-SpikePlatform) $false $Manifest.scenario
  Save-SpikeJson @{ pid = $PID } "$($Manifest.root)\monitor-ready.json"
  $arm = Wait-SpikeFile "$($Manifest.root)\arm.json" 60
  $timeline = @{ samples = @(); error = $null; complete = $false }
  while ((Get-SpikeTick) -lt ($arm.deadline - [Diagnostics.Stopwatch]::Frequency / 4)) {
    if (Test-Path -LiteralPath "$($Manifest.root)\recovery-fence.json") { break }
    try {
      $snapshot = Get-SpikeInventory
      if ((Test-Path -LiteralPath "$($Manifest.root)\release.json") -and !(Test-Path -LiteralPath "$($Manifest.root)\recovery-fence.json")) { Assert-SpikeSnapshot $Manifest $snapshot $true; $snapshot.isolated = $true }
      $timeline.samples += $snapshot
    } catch { $timeline.error = $_.Exception.Message }
    Save-SpikeJson $timeline "$($Manifest.root)\timeline.json"
    Start-Sleep -Milliseconds 250
  }
  $timeline.complete = $true
  Save-SpikeJson $timeline "$($Manifest.root)\timeline.json"
}
function Assert-SpikeDisableWindow($Manifest, $Arm) {
  if ((Test-Path "$($Manifest.root)\recovery-fence.json") -or (Get-SpikeTick) -ge $Arm.deadline) { throw 'Recovery fenced further adapter disable operations' }
}
function Invoke-SpikeSupervisor($Manifest) {
  Assert-SpikeHost (Get-SpikePlatform) $false $Manifest.scenario
  $ack = Wait-SpikeFile "$($Manifest.root)\ack.json"
  Assert-SpikeAck $ack $Manifest
  if (!(Get-Process -Id $ack.pid -ErrorAction SilentlyContinue)) { throw 'Watchdog exited before arm' }
  $child = Read-SpikeJson "$($Manifest.root)\child.json"
  $tick = Get-SpikeTick
  $arm = @{ tick = $tick; deadline = $tick + [int64]$Manifest.seconds * [Diagnostics.Stopwatch]::Frequency; child = $child; supervisor = (Read-SpikeJson "$($Manifest.root)\supervisor.json") }
  Save-SpikeJson $arm "$($Manifest.root)\arm.json"
  $armed = Wait-SpikeFile "$($Manifest.root)\armed.json" 5
  if ($armed.deadline -ne $arm.deadline) { throw 'Watchdog did not arm exact deadline' }
  foreach ($adapter in $Manifest.adapters | Where-Object admin -eq 'Up') { Assert-SpikeDisableWindow $Manifest $arm; Set-SpikeAdapter $adapter $false }
  $disabled = Get-SpikeInventory; Assert-SpikeSnapshot $Manifest $disabled $true $false
  Save-SpikeJson @{ armTick = $arm.tick; deadline = $arm.deadline; supervisor = $arm.supervisor; scriptHash = $Manifest.scriptHash; completedTick = (Get-SpikeTick); inventory = $disabled } "$($Manifest.root)\disabler-complete.json"
  Assert-SpikeSnapshot $Manifest $disabled $true
  if ((Get-SpikeTick) -ge $arm.deadline) { throw 'Isolation consumed the disconnect deadline' }
  Save-SpikeJson $disabled "$($Manifest.root)\release.json"
  if ($Manifest.scenario -eq 'supervisor-death') { Save-SpikeJson @{ pid = $PID; tick = (Get-SpikeTick); reason = 'deliberate-supervisor-death' } "$($Manifest.root)\death.json"; Stop-Process -Id $PID -Force }
}
function Read-SpikeFullSuiteResult($Summary, [string]$ChildRoot, [string]$ExpectedMode = '') {
  if ($Summary -isnot [Collections.IDictionary]) { throw 'Missing full-suite summary' }
  if ($ExpectedMode -and $Summary.targetMode -cne $ExpectedMode) { throw "Unexpected full-suite targetMode: $($Summary.targetMode)" }
  if ($Summary.phaseCount -ne 14 -or $Summary.allSourceStable -ne $true -or @($Summary.phases).Count -ne 14) {
    throw 'Full-suite summary did not establish 14 passing phases with allSourceStable=true'
  }
  $resolvedChild = Assert-SpikeRegularPath $ChildRoot 'Directory' 'Full-suite childRoot'
  $childPrefix = $resolvedChild.TrimEnd('\') + '\'
  if ($Summary.receipts -isnot [Collections.IDictionary]) { throw 'Missing full-suite suite receipts' }
  $observedPhases = 0
  $verifiedReceipts = [ordered]@{}
  foreach ($pair in @(@('core',10),@('browser',3),@('hardware',1))) {
    $suiteName = $pair[0]; $expectedCount = $pair[1]
    if (!$Summary.receipts.Contains($suiteName)) { throw "Missing receipt path for suite $suiteName" }
    $rPath = Assert-SpikeRegularPath ([string]$Summary.receipts[$suiteName]) 'File' "$suiteName receipt.json"
    if (!$rPath.StartsWith($childPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw "$suiteName receipt escaped childRoot" }
    $suiteReceipt = Read-SpikeJson $rPath -NoEnumerate
    if ($suiteReceipt.suite -cne $suiteName -or $suiteReceipt.sourceStable -isnot [bool] -or !$suiteReceipt.sourceStable) {
      throw "Suite $suiteName receipt reported unstable source or suite mismatch"
    }
    $sPhases = @($suiteReceipt.phases)
    if ($sPhases.Count -ne $expectedCount) { throw "Suite $suiteName reported $($sPhases.Count) phases (expected $expectedCount)" }
    foreach ($p in $sPhases) {
      if ($p.exitCode -ne 0) { throw "Suite $suiteName phase $($p.phase) failed with exit $($p.exitCode)" }
      $observedPhases++
    }
    $verifiedReceipts[$suiteName] = $rPath
  }
  if ($observedPhases -ne 14) { throw "Verified suite receipts total $observedPhases phases (expected 14)" }
  [ordered]@{
    schema = 1
    targetMode = [string]$Summary.targetMode
    budgetSeconds = [double]$Summary.budgetSeconds
    grandTotalSeconds = [double]$Summary.grandTotalSeconds
    phaseSumSeconds = [double]$Summary.phaseSumSeconds
    deltaVsBudgetSeconds = [double]$Summary.deltaVsBudgetSeconds
    withinBudget = [bool]$Summary.withinBudget
    allSourceStable = $true
    phaseCount = $observedPhases
    suiteTotals = $Summary.suiteTotals
    phases = @($Summary.phases)
    receipts = $verifiedReceipts
  }
}
function Export-SpikeFullSuiteLogs($Summary, [string]$DestDir, $Manifest, [string]$Root) {
  if ($Summary -isnot [Collections.IDictionary] -or $Summary.receipts -isnot [Collections.IDictionary]) { return }
  foreach ($suiteName in @('core','browser','hardware')) {
    if (!$Summary.receipts.Contains($suiteName)) { continue }
    $suiteDir = Split-Path -Parent ([string]$Summary.receipts[$suiteName])
    if (!(Test-Path -LiteralPath $suiteDir)) { continue }
    $outSuiteDir = Join-Path $DestDir "ci-$suiteName"
    if (!(Test-Path -LiteralPath $outSuiteDir)) { $null = New-Item -ItemType Directory -Path $outSuiteDir -Force }
    foreach ($file in Get-ChildItem -LiteralPath $suiteDir -File -ErrorAction SilentlyContinue) {
      if ($file.Extension -in @('.log','.stderr','.json')) {
        $raw = Get-Content -LiteralPath $file.FullName -Raw
        Protect-SpikeEvidence $raw $Manifest $Root -PlainText | Set-Content -LiteralPath (Join-Path $outSuiteDir $file.Name)
      }
    }
  }
}
function Export-SpikeDiagnostics([string]$Root, [string]$ChildRoot, [string]$OutputDir, $Manifest) {
  if ([string]::IsNullOrWhiteSpace($Root) -or !(Test-Path -LiteralPath $Root)) { return }
  $diagDir = Join-Path $OutputDir 'diagnostic-logs'
  if (!(Test-Path -LiteralPath $diagDir)) { $null = New-Item -ItemType Directory -Path $diagDir -Force }
  foreach ($file in Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue) {
    if ($file.Extension -in @('.log','.stderr')) {
      try {
        $raw = Get-Content -LiteralPath $file.FullName -Raw
        if ($null -eq $raw) { $raw = '' }
        Protect-SpikeEvidence $raw $Manifest $Root -PlainText | Set-Content -LiteralPath (Join-Path $diagDir $file.Name)
      } catch {}
    }
  }
  if (![string]::IsNullOrWhiteSpace($ChildRoot) -and (Test-Path -LiteralPath $ChildRoot)) {
    foreach ($fsDir in Get-ChildItem -LiteralPath $ChildRoot -Directory -Filter 'full-suite-*' -ErrorAction SilentlyContinue) {
      $outFsDir = Join-Path $diagDir $fsDir.Name
      if (!(Test-Path -LiteralPath $outFsDir)) { $null = New-Item -ItemType Directory -Path $outFsDir -Force }
      foreach ($topFile in Get-ChildItem -LiteralPath $fsDir.FullName -File -ErrorAction SilentlyContinue) {
        if ($topFile.Extension -in @('.log','.stderr')) {
          try {
            $raw = Get-Content -LiteralPath $topFile.FullName -Raw
            if ($null -eq $raw) { $raw = '' }
            Protect-SpikeEvidence $raw $Manifest $Root -PlainText | Set-Content -LiteralPath (Join-Path $outFsDir $topFile.Name)
          } catch {}
        }
      }
      foreach ($suiteDir in Get-ChildItem -LiteralPath $fsDir.FullName -Directory -Filter 'ci-*' -ErrorAction SilentlyContinue) {
        $outSuiteDir = Join-Path $outFsDir $suiteDir.Name
        if (!(Test-Path -LiteralPath $outSuiteDir)) { $null = New-Item -ItemType Directory -Path $outSuiteDir -Force }
        foreach ($sFile in Get-ChildItem -LiteralPath $suiteDir.FullName -File -ErrorAction SilentlyContinue) {
          if ($sFile.Extension -in @('.log','.stderr','.json')) {
            try {
              $raw = Get-Content -LiteralPath $sFile.FullName -Raw
              if ($null -eq $raw) { $raw = '' }
              Protect-SpikeEvidence $raw $Manifest $Root -PlainText | Set-Content -LiteralPath (Join-Path $outSuiteDir $sFile.Name)
            } catch {}
          }
        }
      }
    }
  }
}
function Invoke-SpikeRun {
  $platform = Get-SpikePlatform
  $isConnectedPreflight = $Scenario -eq 'connected-preflight'
  $isConnectedFullSuite = $Scenario -eq 'connected-full-suite'
  $isDisconnectedFullSuite = $Scenario -eq 'disconnected-full-suite'
  $isConnectedOnly = $isConnectedPreflight -or $isConnectedFullSuite
  $usesFullSuite = $isConnectedFullSuite -or $isDisconnectedFullSuite
  Assert-SpikeHost $platform $isConnectedOnly $Scenario
  $Output = [IO.Path]::GetFullPath($Output)
  if (Test-Path -LiteralPath $Output) { throw 'Evidence output must be new' }
  New-Item -ItemType Directory -Path $Output | Out-Null
  $proof = @{ scenario = $Scenario; pass = $false; limitation = '15-second guest NIC feasibility only; VM loss means no proof; T00 remains open.' }
  $receiptName = 'proof.json'
  if ($isConnectedPreflight) {
    $receiptName = 'connected-preparation.json'
    $proof.schema = 1
    $proof.kind = 'connected-preparation'
    $proof.limitation = 'Connected standard-user PowerShell, Node and Chromium headless shell preparation only. T00 remains open.'
  } elseif ($isConnectedFullSuite) {
    $receiptName = 'connected-full-suite.json'
    $proof.schema = 1
    $proof.kind = 'connected-full-suite'
    $proof.limitation = 'Connected standard-user full 14-phase Cold+Warm run only (no NIC disconnect). T00 remains open until 2-VM disconnected proof passes.'
  } elseif ($isDisconnectedFullSuite) {
    $proof.schema = 1
    $proof.kind = 'disconnected-full-suite'
    $proof.limitation = if ($platform.offlineVm) { 'Clean offline VM full 14-phase disconnected run with Win32 Job containment.' } else { 'Hosted disconnected full 14-phase run.' }
  }
  $root = Join-Path (Get-SpikeRunRoot) ("T00-" + [guid]::NewGuid().ToString('N'))
  $account = 't00' + [guid]::NewGuid().ToString('N').Substring(0,12); $task = "T00-$account"
  $created = $false; $registered = $false; $manifest = $null; $child = $null; $tools = $null; $owned = [Collections.Generic.List[object]]::new()
  try {
    New-Item -ItemType Directory -Path $root | Out-Null; Set-SpikeAcl $root ''
    Assert-SpikeSealed $root
    $tools = Install-SpikeTools $root (Get-Command pwsh.exe).Source (Get-Command node.exe).Source
    $password = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(36)) + 'aA1!'
    Write-Output "::add-mask::$password"
    $secure = ConvertTo-SecureString $password -AsPlainText -Force; $password = $null
    $user = New-LocalUser -Name $account -Password $secure -AccountNeverExpires -PasswordNeverExpires
    $created = $true; $sid = $user.SID.Value
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user
    foreach ($group in Get-LocalGroup) {
      if (@(Get-LocalGroupMember -SID $group.SID | Where-Object { $_.SID.Value -eq $sid }).Count -and $group.SID.Value -ne 'S-1-5-32-545') { throw 'Standard account has unexpected local group membership' }
    }
    Set-SpikeAcl $root $sid
    $childRoot = Join-Path $root 'child'; New-Item -ItemType Directory -Path $childRoot | Out-Null; Set-SpikeAcl $childRoot $sid 'Modify'
    $scriptPath = Join-Path $root 'controller.ps1'; Copy-Item -LiteralPath $script:spikeSource -Destination $scriptPath
    $containmentPath = Join-Path $root 't00-containment.ps1'; Copy-Item -LiteralPath $script:spikeContainmentSource -Destination $containmentPath
    $prepPath = Join-Path $root 't00-full-suite-prep.ps1'; Copy-Item -LiteralPath $script:spikePrepSource -Destination $prepPath
    $probeSource = Join-Path $PSScriptRoot 'ci-network-probe.mjs'
    $probe = Join-Path $root 'probe.mjs'; Copy-Item -LiteralPath $probeSource -Destination $probe
    'immutable-t00' | Set-Content -LiteralPath "$root\canary"
    $manifest = @{ schema = 1; mainPid = $PID; controllerSid = (Get-SpikeSid); scenario = $Scenario; root = $root; childRoot = $childRoot; sid = $sid
      script = $scriptPath; scriptHash = (Get-FileHash $scriptPath).Hash.ToLowerInvariant()
      containmentScript = $containmentPath; containmentHash = (Get-FileHash $containmentPath).Hash.ToLowerInvariant()
      prepScript = $prepPath; prepHash = (Get-FileHash $prepPath).Hash.ToLowerInvariant()
      probe = $probe; probeHash = (Get-FileHash $probe).Hash.ToLowerInvariant()
      pwsh = $tools.pwsh; node = $tools.node
      offlineVmFlag = $platform.offlineVmFlag; offlineVmReceipt = $platform.offlineVmReceipt }
    if (!$isConnectedOnly) {
      $inventory = Get-SpikeInventory
      $proof.beforeInventory = $inventory
      $manifest.seconds = if ($DisconnectSeconds -gt 0) { $DisconnectSeconds } elseif ($isDisconnectedFullSuite) { 240 } else { 15 }
      $manifest.adapters = $inventory.adapters
      Assert-SpikeManifest $manifest
    }
    if ($isConnectedPreflight -or $usesFullSuite) {
      $sourceRoot = Split-Path -Parent $PSScriptRoot
      $commit = (Invoke-SpikeWithoutGitSelectors { & git -C $sourceRoot rev-parse HEAD } | Out-String).Trim()
      if ($LASTEXITCODE -ne 0 -or $commit -cnotmatch '^[0-9a-f]{40}$' -or ($platform.actions -ceq 'true' -and $env:GITHUB_SHA -and $commit -cne $env:GITHUB_SHA)) {
        throw 'Checkout does not match the expected 40-hex commit'
      }
      $manifest.browser = Install-SpikeBrowser $root $manifest.node $sourceRoot
      $manifest.rust = Install-SpikeRust $manifest $sourceRoot $commit
      if ($usesFullSuite) {
        $manifest.fullSuiteStaging = New-T00FullSuiteStaging -Root $root -ChildRoot $childRoot -SourceRoot $sourceRoot -Commit $commit -Sid $sid -Tools $tools -Browser $manifest.browser -Rust $manifest.rust
      }
    } else {
      $sourceRoot = Split-Path -Parent $PSScriptRoot
      $commit = & git -C $sourceRoot rev-parse HEAD
    }
    $manifest.address = (@(Resolve-DnsName github.com -Type A | Where-Object IPAddress | Select-Object -ExpandProperty IPAddress))[0]
    Save-SpikeJson $manifest "$root\manifest.json"
    foreach ($path in @($root,$scriptPath,$containmentPath,$prepPath,$probe,"$root\manifest.json",$manifest.pwsh,$manifest.node)) { Assert-SpikeSealed $path }
    if ($isConnectedPreflight -or $usesFullSuite) {
      foreach ($rustPath in @($manifest.rust.source,$manifest.rust.toolchain,$manifest.rust.cargoHome,$manifest.rust.rustc,$manifest.rust.cargo,$manifest.rust.linker)) {
        if ($rustPath) { Assert-SpikeSealed $rustPath }
      }
    }
    $proof.sources = @{ controller = $manifest.scriptHash; containment = $manifest.containmentHash; prep = $manifest.prepHash; probe = $manifest.probeHash; commit = $commit }
    $proof.tools = @{ pwshPath = $manifest.pwsh; nodePath = $manifest.node; pwsh = (Get-FileHash $manifest.pwsh).Hash; node = (Get-FileHash $manifest.node).Hash; powershellVersion = $PSVersionTable.PSVersion.ToString(); nodeVersion = (& $manifest.node --version); image = $env:ImageVersion; frequency = [Diagnostics.Stopwatch]::Frequency }
    $credential = [pscredential]::new("$env:COMPUTERNAME\$account", $secure)
    if ($isConnectedOnly) { $baselineStarted = Get-SpikeTick }
    $baseline = Start-SpikeMode $manifest 'Child' $credential 'before'
    $owned.Add($baseline)
    $baselineTimeout = if ($isConnectedFullSuite) { 720000 } elseif ($isConnectedPreflight) { 90000 } else { 20000 }
    if (!$baseline.WaitForExit($baselineTimeout) -or $baseline.ExitCode -ne 0) { throw 'Standard credential/profile/desktop baseline failed' }
    if ($isConnectedPreflight) {
      try { $result = Read-SpikeJson "$childRoot\before.json" -NoEnumerate } catch { throw 'Connected preparation receipt could not be read' }
      if ($result -isnot [Collections.IDictionary] -or $result.sid -isnot [string] -or $result.sid -cne $sid -or
          ($result.pid -isnot [int] -and $result.pid -isnot [long]) -or $result.pid -ne $baseline.Id -or
          ($result.start -isnot [int] -and $result.start -isnot [long]) -or ($result.end -isnot [int] -and $result.end -isnot [long]) -or
          $result.start -lt $baselineStarted -or $result.end -lt $result.start -or $result.end -gt (Get-SpikeTick)) { throw 'Connected preparation standard-token receipt is invalid' }
      foreach ($flag in @('canaryDenied','outputWritable','profileWritable')) {
        if ($result[$flag] -isnot [bool] -or !$result[$flag]) { throw 'Connected preparation standard-token receipt is invalid' }
      }
      if ($result.probe -isnot [Collections.IDictionary] -or $result.probe.loopback -isnot [bool]) { throw 'Connected preparation network probe receipt is invalid' }
      Assert-SpikeProbe $result.probe $true
      if ($result.versions -isnot [Collections.IDictionary] -or $result.versions.powershell -isnot [string] -or $result.versions.powershell -cne '7.5.4' -or
          $result.versions.node -isnot [string] -or $result.versions.node -cne 'v24.19.0') { throw 'Connected preparation used unexpected tool versions' }
      $proof.tools.powershellVersion = $result.versions.powershell
      $proof.tools.nodeVersion = $result.versions.node
      $browser = $manifest.browser
      $observed = $result.browser
      if ($observed -isnot [Collections.IDictionary] -or
          $observed.version -isnot [string] -or $observed.version -cne $browser.version -or
          $observed.executable -isnot [string] -or $observed.executable -cne $browser.executable -or
          $observed.sha256 -isnot [string] -or $observed.sha256 -cne $browser.sha256 -or
          $observed.profilePrivate -isnot [bool] -or !$observed.profilePrivate -or $observed.dom -isnot [bool] -or !$observed.dom) { throw 'Connected Chromium headless shell receipt is invalid' }
      $packageSeal = Get-SpikeTreeSeal $browser.packages; $cacheSeal = Get-SpikeTreeSeal $browser.cache -SkipRegistryLinks
      $sourceRoot = Split-Path -Parent $PSScriptRoot
      if ($packageSeal.files -ne $browser.packageFiles -or $packageSeal.sha256 -cne $browser.packageSha256 -or $cacheSeal.files -ne $browser.cacheFiles -or $cacheSeal.sha256 -cne $browser.cacheSha256 -or
        (Get-FileHash -LiteralPath $browser.lock).Hash.ToLowerInvariant() -cne $browser.lockSha256 -or (Get-FileHash -LiteralPath "$sourceRoot\package-lock.json").Hash.ToLowerInvariant() -cne $browser.lockSha256 -or
        (Get-FileHash -LiteralPath $browser.probe).Hash.ToLowerInvariant() -cne $browser.probeSha256 -or (Get-FileHash -LiteralPath "$PSScriptRoot\ci-browser-probe.mjs").Hash.ToLowerInvariant() -cne $browser.probeSha256) { throw 'Chromium package, cache, lock or probe bytes drifted' }
      $rust = $manifest.rust
      if ($rust.sourceSha256) {
        $rustSourceSeal = Get-SpikeTreeSeal $rust.source
        $rustCargoSeal = Get-SpikeTreeSeal $rust.cargoHome
        $rustToolchainSeal = Get-SpikeTreeSeal $rust.toolchain
        if ($rustSourceSeal.files -ne $rust.sourceFiles -or $rustSourceSeal.sha256 -cne $rust.sourceSha256 -or
            $rustCargoSeal.files -ne $rust.cargoHomeFiles -or $rustCargoSeal.sha256 -cne $rust.cargoHomeSha256 -or
            $rustToolchainSeal.files -ne $rust.toolchainFiles -or $rustToolchainSeal.sha256 -cne $rust.toolchainSha256 -or
            (Get-FileHash -LiteralPath $rust.linker).Hash.ToLowerInvariant() -cne $rust.linkerSha256) {
          throw 'Rust staged source, toolchain, cargo-home or linker bytes drifted'
        }
      }
      $rustProof = Read-SpikeRustProof $rust $result.rust
      $proof.before = @{ sid = $sid; pid = $baseline.Id; start = $result.start; end = $result.end; canaryDenied = $true; outputWritable = $true; profileWritable = $true
        probe = @{ connected = $true; loopback = $true }; versions = @{ powershell = $result.versions.powershell; node = $result.versions.node } }
      $proof.browser = @{ executable = Join-Path $browser.cache $browser.executable; sha256 = $browser.sha256; playwright = $browser.playwright; revision = $browser.revision; version = $browser.version; dom = $true; profilePrivate = $true
        packageFiles = $browser.packageFiles; packageSha256 = $browser.packageSha256; cacheFiles = $browser.cacheFiles; cacheSha256 = $browser.cacheSha256; lockSha256 = $browser.lockSha256; probeSha256 = $browser.probeSha256 }
      $proof.rust = $rustProof
      if ($rust.msvcVersion) {
        $proof.tools += @{ rustVersion = $rustProof.rustVersion; cargoVersion = $rustProof.cargoVersion; msvcVersion = $rust.msvcVersion; sdkVersion = $rust.sdkVersion; linkerSha256 = $rust.linkerSha256; sourceSha256 = $rust.sourceSha256; cargoHomeSha256 = $rust.cargoHomeSha256; toolchainSha256 = $rust.toolchainSha256 }
      }
    } elseif ($isConnectedFullSuite) {
      try { $result = Read-SpikeJson "$childRoot\before.json" -NoEnumerate } catch { throw 'Connected full-suite receipt could not be read' }
      if ($result -isnot [Collections.IDictionary] -or $result.sid -cne $sid -or $result.pid -ne $baseline.Id -or
          $result.start -lt $baselineStarted -or $result.end -lt $result.start -or $result.end -gt (Get-SpikeTick)) { throw 'Connected full-suite standard-token receipt is invalid' }
      foreach ($flag in @('canaryDenied','outputWritable','profileWritable')) {
        if ($result[$flag] -isnot [bool] -or !$result[$flag]) { throw 'Connected full-suite standard-token receipt is invalid' }
      }
      Assert-SpikeProbe $result.probe $true
      $childPrefix = (Assert-SpikeRegularPath $childRoot 'Directory' 'Child root').TrimEnd('\') + '\'
      if (!$result.checkout -or $result.checkout.verified -ne $true -or ![string]$result.checkout.checkout.StartsWith($childPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Connected full-suite checkout was not verified inside childRoot'
      }
      if ([string]::IsNullOrWhiteSpace([string]$result.cargoTargetDir) -or ![string]$result.cargoTargetDir.StartsWith($childPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Connected full-suite CARGO_TARGET_DIR escaped childRoot'
      }
      $proof.coldFullSuite = Read-SpikeFullSuiteResult $result.coldFullSuite $childRoot 'Cold'
      $proof.warmFullSuite = Read-SpikeFullSuiteResult $result.warmFullSuite $childRoot 'Warm'
      Export-SpikeFullSuiteLogs $proof.coldFullSuite (Join-Path $Output 'full-suite-logs\cold') $manifest $root
      Export-SpikeFullSuiteLogs $proof.warmFullSuite (Join-Path $Output 'full-suite-logs\warm') $manifest $root
      $proof.checkout = [string]$result.checkout.checkout
      $proof.cargoTargetDir = [string]$result.cargoTargetDir
      $proof.before = @{ sid = $sid; pid = $baseline.Id; start = $result.start; end = $result.end; canaryDenied = $true; outputWritable = $true; profileWritable = $true
        probe = @{ connected = $true; loopback = $true }; versions = $result.versions }
      $proof.staging = @{ sourceFiles = $manifest.fullSuiteStaging.sourceFiles; sourceSha256 = $manifest.fullSuiteStaging.sourceSha256; bundleSha256 = $manifest.fullSuiteStaging.bundleSha256
        packageLockSha256 = $manifest.fullSuiteStaging.packageLockSha256; rustComponents = $manifest.fullSuiteStaging.rust.componentHashes }
    } else {
      $proof.before = Read-SpikeJson "$childRoot\before.json"
      $child = Start-SpikeMode $manifest 'Child' $credential 'during'
      $owned.Add($child)
      $ready = Wait-SpikeFile "$childRoot\ready.json"
      if ($ready.sid -cne $sid -or $ready.pid -ne $child.Id) { throw 'Child readiness identity mismatch' }
      Save-SpikeJson @{ id = $child.Id; start = $child.StartTime.ToUniversalTime().Ticks } "$root\child.json"
      $monitor = Start-SpikeMode $manifest 'Monitor' $null; $owned.Add($monitor)
      $null = Wait-SpikeFile "$root\monitor-ready.json"
      $supervisor = Start-SpikeMode $manifest 'Supervisor' $null
      $owned.Add($supervisor)
      Save-SpikeJson @{ id = $supervisor.Id; start = $supervisor.StartTime.ToUniversalTime().Ticks } "$root\supervisor.json"
      $action = New-ScheduledTaskAction -Execute $manifest.pwsh -Argument "-NoProfile -File `"$scriptPath`" -Mode Watchdog -State `"$root\manifest.json`"" -WorkingDirectory $root
      $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
      if ($settings.RunOnlyIfNetworkAvailable -or $settings.RunOnlyIfIdle) { throw 'Watchdog has a network/idle scheduling condition' }
      Register-ScheduledTask -TaskName $task -Action $action -Settings $settings -User 'SYSTEM' -RunLevel Highest | Out-Null; $registered = $true
      Start-ScheduledTask -TaskName $task
      $recovery = Wait-SpikeFile "$root\recovery.json" ($manifest.seconds + 90)
      if (!$supervisor.WaitForExit(5000)) { throw 'Supervisor did not exit' }
      if ($Scenario -in @('normal','disconnected-full-suite') -and $supervisor.ExitCode -ne 0) { throw 'Normal supervisor failed' }
      if ($Scenario -eq 'supervisor-death') {
        $proof.death = Read-SpikeJson "$root\death.json"
        if ($supervisor.ExitCode -eq 0 -or $proof.death.pid -ne $supervisor.Id -or $proof.death.reason -cne 'deliberate-supervisor-death') { throw 'Supervisor death injection was not established' }
      }
      $proof.recovery = $recovery; $proof.jobContainment = $recovery.jobContainment; $proof.watchdog = Read-SpikeJson "$root\ack.json"; $proof.arm = Read-SpikeJson "$root\arm.json"
      if (!$monitor.WaitForExit(5000) -or $monitor.ExitCode -ne 0) { throw 'Independent inventory monitor failed or blocked' }
      $proof.timeline = Read-SpikeJson "$root\timeline.json"; $proof.disabled = Read-SpikeJson "$root\release.json"
      $endSamples = @($proof.timeline.samples | Where-Object { $_.isolated -and $_.tick -le $proof.arm.deadline } | Sort-Object tick)
      if (!$proof.timeline.complete -or !$endSamples.Count -or (!$isDisconnectedFullSuite -and $endSamples[-1].tick -lt ($proof.arm.deadline - [Diagnostics.Stopwatch]::Frequency))) { throw 'Missing timely final disabled inventory sample' }
      $proof.endInventory = $endSamples[-1]
      if (!$child.WaitForExit(1000) -or $child.ExitCode -ne 0) { throw 'Disconnected child failed or was killed at deadline' }
      $proof.during = Read-SpikeJson "$childRoot\during.json"
      if ($proof.during.start -lt $proof.disabled.tick -or $proof.during.end -ge $recovery.restoreStart -or $proof.during.end -gt $proof.arm.deadline) { throw 'Probe fell outside the disconnected interval' }
      Assert-SpikeProbe $proof.before.probe $true; Assert-SpikeProbe $proof.during.probe $false
      if (!$recovery.pass -or !$recovery.childStopped -or $proof.timeline.error) { throw 'Watchdog recovery proof failed' }
      if ($isDisconnectedFullSuite) {
        $childPrefix = (Assert-SpikeRegularPath $childRoot 'Directory' 'Child root').TrimEnd('\') + '\'
        if (!$proof.during.checkout -or $proof.during.checkout.verified -ne $true -or ![string]$proof.during.checkout.checkout.StartsWith($childPrefix, [StringComparison]::OrdinalIgnoreCase)) {
          throw 'Disconnected full-suite checkout was not verified inside childRoot'
        }
        if ([string]::IsNullOrWhiteSpace([string]$proof.during.cargoTargetDir) -or ![string]$proof.during.cargoTargetDir.StartsWith($childPrefix, [StringComparison]::OrdinalIgnoreCase)) {
          throw 'Disconnected full-suite CARGO_TARGET_DIR escaped childRoot'
        }
        $proof.fullSuite = Read-SpikeFullSuiteResult $proof.during.fullSuite $childRoot 'Cold'
        Export-SpikeFullSuiteLogs $proof.fullSuite (Join-Path $Output 'full-suite-logs') $manifest $root
        $proof.checkout = [string]$proof.during.checkout.checkout
        $proof.cargoTargetDir = [string]$proof.during.cargoTargetDir
        $proof.isolationDurationSeconds = [math]::Round(($recovery.restoreStart - $proof.disabled.tick) / [double][Diagnostics.Stopwatch]::Frequency, 3)
      }
      $after = Start-SpikeMode $manifest 'Child' $credential 'after'
      $owned.Add($after)
      if (!$after.WaitForExit(20000) -or $after.ExitCode -ne 0) { throw 'Same-account post-restoration probe failed' }
      $proof.after = Read-SpikeJson "$childRoot\after.json"; Assert-SpikeProbe $proof.after.probe $true
    }
    $proof.sourceStable = ((Get-FileHash $scriptPath).Hash.ToLowerInvariant() -ceq $manifest.scriptHash -and (Get-FileHash $containmentPath).Hash.ToLowerInvariant() -ceq $manifest.containmentHash -and (Get-FileHash $prepPath).Hash.ToLowerInvariant() -ceq $manifest.prepHash -and (Get-FileHash $probe).Hash.ToLowerInvariant() -ceq $manifest.probeHash -and (Get-FileHash $script:spikeSource).Hash.ToLowerInvariant() -ceq $manifest.scriptHash -and (Get-FileHash $script:spikeContainmentSource).Hash.ToLowerInvariant() -ceq $manifest.containmentHash -and (Get-FileHash $script:spikePrepSource).Hash.ToLowerInvariant() -ceq $manifest.prepHash)
    if ($isConnectedPreflight -or $usesFullSuite) { $proof.sourceStable = $proof.sourceStable -and (Get-FileHash $probeSource).Hash.ToLowerInvariant() -ceq $manifest.probeHash }
    if (!$proof.sourceStable -or (Get-FileHash $manifest.node).Hash -cne $proof.tools.node -or (Get-FileHash $manifest.pwsh).Hash -cne $proof.tools.pwsh) { throw 'Controller, probe or tool bytes drifted' }
    $proof.pass = $true
  } catch { $proof.error = $_.Exception.Message; throw }
  finally {
    if (!$isConnectedOnly -and $manifest -and (Test-Path "$root\arm.json") -and !(Test-Path "$root\recovery.json")) {
      try { $null = Wait-SpikeFile "$root\recovery.json" 45 } catch { $proof.recoveryMissing = $true }
    }
    foreach ($process in $owned) {
      try {
        if ($process.HasExited) { continue }
        if ($isConnectedOnly) {
          $process.Kill($true)
          if (!$process.WaitForExit(5000)) { throw 'Connected parent did not exit after process-tree termination' }
        } else { $null = Stop-SpikeChild @{ id = $process.Id; start = $process.StartTime.ToUniversalTime().Ticks } }
      } catch { $proof.cleanupError = $_.Exception.Message; $proof.pass = $false }
    }
    try {
      if ($registered -and (!(Test-Path "$root\arm.json") -or (Test-Path "$root\recovery.json"))) { Unregister-ScheduledTask -TaskName $task -Confirm:$false }
      if ($created) { Remove-LocalUser -Name $account }
    } catch { $proof.cleanupError = $_.Exception.Message; $proof.pass = $false }
    try {
      $publicProof = Protect-SpikeEvidence ($proof | ConvertTo-Json -Depth 16) $manifest $root | ConvertFrom-Json -AsHashtable
      if ($tools) { $publicProof.tools += @{ runtimeFiles = $tools.runtimeFiles; runtimeManifest = $tools.runtimeManifest; runtimeHash = $tools.runtimeHash } } # Keep the relative-path manifest bytes intact after redaction.
      Save-SpikeJson $publicProof (Join-Path $Output $receiptName)
      if (!$isConnectedOnly) {
        foreach ($name in @('ack.json','arm.json','release.json','disabler-complete.json','recovery-fence.json','recovery.json','timeline.json','death.json','watchdog-error.json')) {
          if (Test-Path "$root\$name") {
            $publicReceipt = Protect-SpikeEvidence (Get-Content -LiteralPath "$root\$name" -Raw) $manifest $root
            Save-SpikeJson ($publicReceipt | ConvertFrom-Json -AsHashtable) (Join-Path $Output $name)
          }
        }
        foreach ($log in Get-ChildItem -LiteralPath $root -File -Filter '*.stderr') {
          Protect-SpikeEvidence (Get-Content -LiteralPath $log.FullName -Raw) $manifest $root -PlainText | Set-Content -LiteralPath (Join-Path $Output $log.Name)
        }
      }
      if ($usesFullSuite -and (!$proof.pass -or $proof.error)) {
        Export-SpikeDiagnostics $root $childRoot $Output $manifest
      }
    } catch {
      if (!$proof.error) { throw }
      Write-Warning "Evidence export failed ($($_.Exception.GetType().Name)); primary failure retained: $($proof.error)"
    }
  }
  if (!$proof.pass) { throw "Experiment $Scenario or cleanup failed" }
}
if ($MyInvocation.InvocationName -eq '.') { return }
if ($Mode -eq 'Run') { Invoke-SpikeRun; return }
if (!$State -or ![IO.Path]::IsPathFullyQualified($State)) { throw 'An absolute manifest path is required' }
$manifest = Read-SpikeJson $State
try {
  switch ($Mode) {
    'Child' { Invoke-SpikeChild $manifest $Stage }
    'Supervisor' { Invoke-SpikeSupervisor $manifest }
    'Watchdog' { Invoke-SpikeWatchdog $manifest }
    'Monitor' { Invoke-SpikeMonitor $manifest }
  }
} catch {
  if ($Mode -eq 'Watchdog' -and (Get-SpikeSid) -ceq 'S-1-5-18') {
    Assert-SpikeSealed $manifest.root $manifest.controllerSid
    $failure = @{ error = $_.Exception.Message; utc = [DateTime]::UtcNow.ToString('o') }; if ($script:ackFailure) { $failure.ackFailure = $script:ackFailure }; Save-SpikeJson $failure "$($manifest.root)\watchdog-error.json"
  }
  throw
}
