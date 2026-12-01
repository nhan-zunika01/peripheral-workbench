#requires -Version 7.5
param([ValidateSet('all','RustProof','RustNativeSmoke','RustLifetime','ContainmentFence','FullSuite')][string]$Focus = 'all')
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '../scripts/ci-disconnect-spike.ps1'
if (!(Test-Path -LiteralPath $source)) { throw 'Missing hosted spike controller' }
. $source
$stopImplementation = ${function:Stop-SpikeChild}
$setImplementation = ${function:Set-SpikeAdapter}
$sealedImplementation = ${function:Assert-SpikeSealed}
$installImplementation = ${function:Install-SpikeTools}
$completionImplementation = ${function:Test-SpikeRelease}
function Assert-Throws([scriptblock]$Action, [string]$Name) {
  $failed = $false
  try { & $Action } catch { $failed = $true }
  if (!$failed) { throw "Accepted unsafe scenario: $Name" }
}
if ($Focus -in @('all','ContainmentFence')) {
  & {
    $containmentModule = Join-Path $PSScriptRoot '../scripts/t00-containment.ps1'
    if (!(Test-Path -LiteralPath $containmentModule)) { throw 'Missing scripts/t00-containment.ps1' }
    . $containmentModule
    $scratch = [IO.Directory]::CreateTempSubdirectory('t00-round2-containment-')
    try {
      $root = Join-Path $scratch.FullName 'sealed'
      $null = New-Item -ItemType Directory -Path $root
      $manifest = @{
        schema = 1; seconds = 15; mainPid = ($PID + 100000); controllerSid = 'S-1-5-21-500'
        root = $root; childRoot = (Join-Path $root 'child'); sid = 'S-1-5-21-1001'
        script = $script:spikeSource; scriptHash = ('a' * 64); pwsh = 'C:\sealed\pwsh.exe'; node = 'C:\sealed\node.exe'
        adapters = @(
          @{ guid = '00000000-0000-0000-0000-000000000001'; device = 'pci1'; index = 4; admin = 'Up'; status = 'Up'
             identityProperties = @{ deviceId = 'dev-0'; interfaceName = 'if-0'; netLuid = '1000'; interfaceIndex = 4; interfaceAdminStatus = 1; hidden = $false; virtual = $false; hardware = $true }
             bindings = @() }
        )
      }
      # 2.1 Watchdog refuses armed.json if Job attach fails -> Supervisor cannot disable NIC
      & {
        $State = "$root\manifest.json"; $Mode = 'Watchdog'
        $script:savedMock = @{}; $script:adapterMutations = 0
        function Get-SpikeSid { 'S-1-5-18' }
        function Assert-SpikeSealed($Path, $ControllerSid) {}
        function Get-ChildItem { param($Path) @() }
        function Get-CimInstance { param($ClassName,$Filter) [pscustomobject]@{ ParentProcessId = 0 } }
        function Get-FileHash { param($Path) @{ Hash = ('a' * 64) } }
        function Read-SpikeJson([string]$Path) {
          if ($Path -like '*supervisor.json') { @{ id = ($PID + 200000); start = 123 } }
          else { @{ id = ($PID + 300000); start = 123 } }
        }
        function Get-Process { param($Id,$ErrorAction) [pscustomobject]@{ StartTime = [DateTime]::new(123, [DateTimeKind]::Utc); Handle = 42 } }
        function Get-NetAdapter { param([switch]$IncludeHidden) [pscustomobject]@{ mock = $true } }
        function Get-SpikeAdapterMatches($Adapter,$Objects) { [pscustomobject]@{ mock = $true } }
        function Get-SpikeInventory { @{ adapters = @($manifest.adapters) } }
        function Wait-SpikeFile { param($Path,$Seconds)
          if ($Path -like '*armed.json') { throw 'Timed out waiting for armed.json' }
          if ($Path -like '*ack.json') { return @{ pid = $PID; sid = 'S-1-5-18'; trackingAbsent = $true; independent = $true; snapshot = (Get-SpikeAdapterKey $manifest.adapters) } }
          @{ tick = 100; deadline = 100 + 15 * [Diagnostics.Stopwatch]::Frequency; child = @{ id = ($PID + 300000); start = 123 }; supervisor = @{ id = ($PID + 200000); start = 123 } }
        }
        function Save-SpikeJson($Value, [string]$Path) { $script:savedMock[$Path] = $Value }
        function New-T00ContainmentJob { param($Identity,$ActiveProcessLimit,$JobMemoryLimitBytes) throw 'Simulated AssignProcessToJobObject failure' }
        function Close-T00ContainmentJob { param($Job) }
        function Set-SpikeAdapter($Adapter, [bool]$Enable) { $script:adapterMutations++ }
        $parseTokens = $null; $parseErrors = $null
        $sourceAst = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$parseTokens, [ref]$parseErrors)
        $dispatch = $sourceAst.EndBlock.Statements[-1].Extent.Text
        Assert-Throws { Invoke-Expression $dispatch } 'Watchdog job attach failure'
        if ($script:savedMock.ContainsKey("$root\armed.json")) { throw 'Watchdog wrote armed.json despite Job attach failure' }
        if (!$script:savedMock.ContainsKey("$root\watchdog-error.json")) { throw 'Watchdog failed to write watchdog-error.json on Job attach failure' }
        function Assert-SpikeHost { param($Context,$ConnectedPreparation,$ScenarioName) }
        Assert-Throws { Invoke-SpikeSupervisor $manifest } 'Supervisor proceeded without armed.json'
        if ($script:adapterMutations -ne 0) { throw 'Supervisor mutated NIC without armed.json' }
      }

      # Helper to spawn a real Child + detached Grandchild for live Win32 Job containment recovery tests
      $pwshExe = (Get-Command pwsh.exe -ErrorAction SilentlyContinue)?.Source
      if (!$pwshExe) { $pwshExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName }
      function Start-LiveChildWithGrandchild([string]$MarkerDir) {
        $uid = [guid]::NewGuid().ToString('N')
        $goGate = Join-Path $MarkerDir "go-$uid.txt"
        $gcMarker = Join-Path $MarkerDir "gc-$uid.txt"
        $childScript = @"
while (!(Test-Path -LiteralPath '$($goGate.Replace("'","''"))')) { Start-Sleep -Milliseconds 20 }
`$p = Start-Process -FilePath '$($pwshExe.Replace("'","''"))' -ArgumentList @('-NoProfile','-Command','Start-Sleep -Seconds 60') -PassThru -WindowStyle Hidden
Set-Content -LiteralPath '$($gcMarker.Replace("'","''"))' -Value ([string]`$p.Id)
Start-Sleep -Seconds 60
"@
        $childProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile','-Command',$childScript) -PassThru -WindowStyle Hidden
        $childId = @{ id = $childProc.Id; start = $childProc.StartTime.ToUniversalTime().Ticks }
        $job = New-T00ContainmentJob -Identity $childId
        'go' | Set-Content -LiteralPath $goGate
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while (!(Test-Path -LiteralPath $gcMarker) -and $sw.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 50 }
        if (!(Test-Path -LiteralPath $gcMarker)) {
          Close-T00ContainmentJob -Job $job
          if (!$childProc.HasExited) { $childProc.Kill($true) }
          throw 'Child did not spawn grandchild in time'
        }
        $gcPid = [int](Get-Content -LiteralPath $gcMarker -Raw).Trim()
        @{
          childProc = $childProc
          childIdentity = $childId
          grandchildPid = $gcPid
          job = $job
        }
      }

      # 2.2 Supervisor dies BEFORE disabler-complete.json -> Watchdog terminates Child Job immediately, networkHeld = $true
      & {
        $caseRoot = Join-Path $scratch.FullName 'case-sup-die-before'
        $null = New-Item -ItemType Directory -Path $caseRoot
        $caseManifest = $manifest.Clone(); $caseManifest.root = $caseRoot
        $spawn = Start-LiveChildWithGrandchild $caseRoot
        $job = $spawn.job
        $script:enableCalls = 0
        try {
          function Test-SpikeProcess($Identity) { $false }
          function Stop-SpikeChild($Child, [bool]$RequireCleanExit = $false) {
            if ($Child.id -eq $spawn.childIdentity.id) { return $false }
            $true
          }
          function Set-SpikeAdapter($Adapter, [bool]$Enable) { if ($Enable) { $script:enableCalls++ } }
          function Get-SpikeInventory { @{ adapters = @($caseManifest.adapters) } }
          $tickNow = Get-SpikeTick
          $arm = @{ tick = $tickNow; deadline = $tickNow + 15 * [Diagnostics.Stopwatch]::Frequency; child = $spawn.childIdentity; supervisor = @{ id = ($PID + 200000); start = 123 } }
          $sw = [Diagnostics.Stopwatch]::StartNew()
          $rec = Invoke-SpikeRecovery $caseManifest $arm (Join-Path $caseRoot 'recovery.json') $job
          $sw.Stop()
          if ($rec.pass -or !$rec.networkHeld -or $script:enableCalls -ne 0) { throw 'Supervisor death before disabler-complete enabled NIC or passed' }
          if ($rec.trigger -cne 'supervisor-died-before-complete') { throw "Expected early trigger supervisor-died-before-complete, got $($rec.trigger)" }
          if ($sw.ElapsedMilliseconds -ge 8000) { throw "Watchdog waited too long instead of early-waking on supervisor death ($($sw.ElapsedMilliseconds)ms)" }
          if (!(Test-Path -LiteralPath (Join-Path $caseRoot 'recovery-fence.json'))) { throw 'recovery-fence.json missing' }
          if (!$rec.jobContainment -or $rec.jobContainment.activeProcessesAfter -ne 0 -or !$rec.jobContainment.terminatedByJob -or !$rec.jobContainment.limits) { throw 'Job containment receipt missing or incomplete' }
          if (Get-Process -Id $spawn.grandchildPid -ErrorAction SilentlyContinue) { throw 'Detached grandchild survived Invoke-SpikeRecovery' }
        } finally {
          Close-T00ContainmentJob -Job $job
          if (!$spawn.childProc.HasExited) { $spawn.childProc.Kill($true) }
          $gc = Get-Process -Id $spawn.grandchildPid -ErrorAction SilentlyContinue; if ($gc) { $gc.Kill() }
        }
      }

      # 2.3 Supervisor dies AFTER release.json -> Watchdog terminates Child Job (activeProcessesAfter = 0) before re-enabling NIC
      & {
        $caseRoot = Join-Path $scratch.FullName 'case-sup-die-after'
        $null = New-Item -ItemType Directory -Path $caseRoot
        $caseManifest = $manifest.Clone(); $caseManifest.root = $caseRoot
        $spawn = Start-LiveChildWithGrandchild $caseRoot
        $job = $spawn.job
        $script:order = [Collections.Generic.List[string]]::new()
        try {
          # Child exits cleanly after leaving detached grandchild alive!
          $spawn.childProc.Kill()
          $null = $spawn.childProc.WaitForExit(2000)
          $script:snapAfterStop = $null
          function Test-SpikeProcess($Identity) { $false }
          function Stop-SpikeChild($Child, [bool]$RequireCleanExit = $false) { $script:order.Add('stop-child'); $true }
          function Test-SpikeRelease($M, $A) { $script:order.Add('test-release'); $true }
          function Set-SpikeAdapter($Adapter, [bool]$Enable) {
            if ($Enable) {
              $script:snapAfterStop = Get-T00ContainmentSnapshot -Job $job
              $script:order.Add('enable-nic')
            }
          }
          function Get-SpikeInventory { @{ adapters = @($caseManifest.adapters) } }
          $tickNow = 1000L
          $arm = @{ tick = $tickNow; deadline = $tickNow + 15 * [Diagnostics.Stopwatch]::Frequency; child = $spawn.childIdentity; supervisor = @{ id = ($PID + 200000); start = 123 } }
          $script:fakeTick = $tickNow
          function Get-SpikeTick { if ($script:fakeTick -lt $arm.deadline) { $script:fakeTick = $arm.deadline }; $script:fakeTick }
          '{}' | Set-Content -LiteralPath (Join-Path $caseRoot 'disabler-complete.json')
          '{}' | Set-Content -LiteralPath (Join-Path $caseRoot 'release.json')
          $rec = Invoke-SpikeRecovery $caseManifest $arm (Join-Path $caseRoot 'recovery.json') $job
          if (!$rec.pass -or $rec.networkHeld) { throw "Expected recovery pass after release.json, got errors: $($rec.errors -join '; ')" }
          if (!$rec.jobContainment -or $rec.jobContainment.activeProcessesAfter -ne 0 -or !$rec.jobContainment.terminatedByJob -or $rec.jobContainment.totalProcesses -lt 2) { throw 'Job containment did not terminate detached grandchild or record accounting' }
          if ($null -eq $script:snapAfterStop -or $script:snapAfterStop.activeProcesses -ne 0) { throw 'NIC was re-enabled while Job still had active processes' }
          if ($script:order[-1] -cne 'enable-nic') { throw 'NIC enable was not last step after containment stop' }
          if (Get-Process -Id $spawn.grandchildPid -ErrorAction SilentlyContinue) { throw 'Detached grandchild survived post-release Job termination' }
        } finally {
          Close-T00ContainmentJob -Job $job
          if (!$spawn.childProc.HasExited) { $spawn.childProc.Kill($true) }
          $gc = Get-Process -Id $spawn.grandchildPid -ErrorAction SilentlyContinue; if ($gc) { $gc.Kill() }
        }
      }

      # 2.4 Stop-T00ContainmentJob reports live processes -> Invoke-SpikeRecovery keeps networkHeld = $true and returns FAIL
      & {
        $caseRoot = Join-Path $scratch.FullName 'case-live-processes'
        $null = New-Item -ItemType Directory -Path $caseRoot
        $caseManifest = $manifest.Clone(); $caseManifest.root = $caseRoot
        $script:enableCount = 0
        function Test-SpikeProcess($Identity) { $false }
        function Stop-SpikeChild($Child, [bool]$RequireCleanExit = $false) { $true }
        function Test-SpikeRelease($M, $A) { $true }
        function Stop-T00ContainmentJob { param($Job,[switch]$RequireForce)
          @{ terminated = $true; activeProcessesAfter = 1; totalProcesses = 2; totalTerminatedProcesses = 1; peakJobMemoryBytes = 2048; observedChildPids = @(42,99); remainingPids = @(99); allExited = $false; limits = @{ limitFlags = '0x2208' } }
        }
        function Set-SpikeAdapter($Adapter, [bool]$Enable) { if ($Enable) { $script:enableCount++ } }
        function Get-SpikeInventory { @{ adapters = @($caseManifest.adapters) } }
        $tickNow = 1000L
        $arm = @{ tick = $tickNow; deadline = $tickNow + 15 * [Diagnostics.Stopwatch]::Frequency; child = @{ id = 42; start = 123 }; supervisor = @{ id = 41; start = 122 } }
        $script:fakeTick = $tickNow
        function Get-SpikeTick { if ($script:fakeTick -lt $arm.deadline) { $script:fakeTick = $arm.deadline }; $script:fakeTick }
        '{}' | Set-Content -LiteralPath (Join-Path $caseRoot 'disabler-complete.json')
        $rec = Invoke-SpikeRecovery $caseManifest $arm (Join-Path $caseRoot 'recovery.json') @{ mockJob = $true }
        if ($rec.pass -or !$rec.networkHeld -or $script:enableCount -ne 0 -or $rec.jobContainment.activeProcessesAfter -ne 1) {
          throw 'Recovery re-enabled NIC or passed when Stop-T00ContainmentJob reported live processes'
        }
      }

      $spikeAst = Get-Content -LiteralPath $source -Raw
      if ($spikeAst -match '# shortcut: forced probe exit cannot prove descendant cleanup') {
        throw 'Removed shortcut comment still present in Stop-SpikeChild'
      }
      Write-Output 'PASS Round 2 ContainmentFence checks (Watchdog Job attach, supervisor-death before/after release, live-process hold)'
    } finally {
      $scratch.Delete($true)
    }
  }
  if ($Focus -ceq 'ContainmentFence') { return }
}
if ($Focus -in @('all','FullSuite')) {
  & {
    $prepModule = Join-Path $PSScriptRoot '../scripts/t00-full-suite-prep.ps1'
    if (!(Test-Path -LiteralPath $prepModule)) { throw 'Missing scripts/t00-full-suite-prep.ps1' }
    . $prepModule
    $scratch = [IO.Directory]::CreateTempSubdirectory('t00-round3-fullsuite-')
    try {
      # 3.1 Assert-SpikeHost offline VM & branch checks
      $vmReceiptPath = Join-Path $scratch.FullName 'offline-vm-receipt.json'
      @{ schema = 1; disposableVm = $true; vmId = 't00-vm-01'; purpose = 't00-gate-c-offline-vm' } | ConvertTo-Json | Set-Content -LiteralPath $vmReceiptPath
      $badVmReceiptPath = Join-Path $scratch.FullName 'bad-vm-receipt.json'
      @{ schema = 1; disposableVm = $false; vmId = 'dev-pc'; purpose = 'wrong' } | ConvertTo-Json | Set-Content -LiteralPath $badVmReceiptPath

      Assert-Throws { Assert-SpikeHost @{ windows = $true; admin = $true; actions = ''; runner = ''; workflow = ''; job = ''; temp = ''; branch = ''; offlineVm = $false; offlineVmFlag = $false; offlineVmReceipt = '' } $false 'disconnected-full-suite' } 'accidental dev-PC without offline VM flag'
      Assert-Throws { Assert-SpikeHost @{ windows = $true; admin = $true; actions = ''; runner = ''; workflow = ''; job = ''; temp = ''; branch = ''; offlineVm = $true; offlineVmFlag = $true; offlineVmReceipt = '' } $false 'disconnected-full-suite' } 'offline VM without receipt'
      Assert-Throws { Assert-SpikeHost @{ windows = $true; admin = $true; actions = ''; runner = ''; workflow = ''; job = ''; temp = ''; branch = ''; offlineVm = $true; offlineVmFlag = $true; offlineVmReceipt = $badVmReceiptPath } $false 'disconnected-full-suite' } 'non-disposable VM receipt'
      Assert-Throws { Assert-SpikeHost @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-offline-spike'; offlineVm = $true; offlineVmFlag = $true; offlineVmReceipt = $vmReceiptPath } $false 'disconnected-full-suite' } 'offline VM spoofed inside GitHub Actions'
      Assert-SpikeHost @{ windows = $true; admin = $true; actions = ''; runner = ''; workflow = ''; job = ''; temp = ''; branch = ''; offlineVm = $true; offlineVmFlag = $true; offlineVmReceipt = $vmReceiptPath } $false 'disconnected-full-suite'
      Assert-SpikeHost @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-gate-c' } $true 'connected-full-suite'
      Assert-Throws { Assert-SpikeHost @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-offline-spike' } $true 'connected-full-suite' } 'connected-full-suite on offline spike branch'

      function New-Mock14Phases([string]$OutRoot, [bool]$SourceStable = $true) {
        $phases = [Collections.Generic.List[object]]::new()
        $idx = 0
        foreach ($pair in @(@('core',10),@('browser',3),@('hardware',1))) {
          $s = $pair[0]; $count = $pair[1]
          $sDir = Join-Path $OutRoot "ci-$s"
          $null = New-Item -ItemType Directory -Path $sDir -Force
          $sPhases = @()
          for ($i = 1; $i -le $count; $i++) {
            $idx++
            $logName = "$s-$i.log"
            "phase=$s-$i root_marker=secret-adapter-guid-0001" | Set-Content -LiteralPath (Join-Path $sDir $logName)
            $pObj = [ordered]@{ index = $idx; suite = $s; phase = "$s-$i"; seconds = 2.0; exitCode = 0; log = $logName; sha256 = ('a' * 64) }
            $sPhases += @{ phase = "$s-$i"; seconds = 2.0; exitCode = 0; log = $logName; sha256 = ('a' * 64) }
            $phases.Add($pObj)
          }
          @{ suite = $s; sourceStable = $SourceStable; phases = $sPhases } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $sDir 'receipt.json')
        }
        @{
          schema = 1; targetMode = 'Cold'; outputRoot = $OutRoot; budgetSeconds = 70.0
          grandTotalSeconds = 28.0; phaseSumSeconds = 28.0; deltaVsBudgetSeconds = -42.0
          withinBudget = $true; allSourceStable = $SourceStable; phaseCount = 14
          suiteTotals = @{ core = 20.0; browser = 6.0; hardware = 2.0 }
          phases = $phases.ToArray()
          receipts = @{
            core = (Join-Path $OutRoot 'ci-core\receipt.json')
            browser = (Join-Path $OutRoot 'ci-browser\receipt.json')
            hardware = (Join-Path $OutRoot 'ci-hardware\receipt.json')
          }
        }
      }

      # 3.2 connected-full-suite mock e2e
      & {
        $Scenario = 'connected-full-suite'
        $outDir = Join-Path $scratch.FullName 'out-connected-full'
        $Output = $outDir
        $expectedSid = 'S-1-5-21-123-456-789-1002'; $expectedCommit = 'c' * 40
        $pfRoot = Join-Path $scratch.FullName 'ProgramFiles'
        $null = New-Item -ItemType Directory -Path $pfRoot
        $fixture = @{ receipt = @{}; launched = @(); forbidden = @(); removed = @(); sourceStable = $true }
        function Get-SpikePlatform { @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-gate-c' } }
        function Get-SpikeSid { 'S-1-5-21-123-456-789-500' }
        function New-LocalUser { param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires) @{ SID = @{ Value = $expectedSid } } }
        function Add-LocalGroupMember { param($SID,$Member) }
        function Get-LocalGroup { @{ SID = @{ Value = 'S-1-5-32-545' } } }
        function Get-LocalGroupMember { param($SID) @{ SID = @{ Value = $expectedSid } } }
        function Remove-LocalUser { param($Name) $fixture.removed += $Name }
        function Set-SpikeAcl { param($Path,$Sid,$Rights) }
        function Assert-SpikeSealed { param($Path,$ControllerSid) }
        function Install-SpikeTools { param($Root,$Pwsh,$Node)
          $null = New-Item -ItemType Directory -Path "$Root\powershell" -Force
          'pwsh' | Set-Content "$Root\powershell\pwsh.exe"
          @{ pwsh = "$Root\powershell\pwsh.exe"; node = 'mockNode'; runtimeFiles = 1; runtimeManifest = '{"schema":1,"files":{"pwsh.exe":"' + ('a'*64) + '"}}'; runtimeHash = ('b' * 64) }
        }
        function mockNode { $global:LASTEXITCODE = 0; 'v24.19.0' }
        function Get-FileHash { param($Path,$LiteralPath) @{ Hash = ('a' * 64) } }
        function Install-SpikeBrowser($Root, $Node, $Source) {
          @{ playwright = '1.64.1'; revision = '1248'; version = '156.0.8078.4'; lockSha256 = ('b'*64); probeSha256 = ('a'*64)
             executable = 'chromium_headless_shell-1248\chrome-headless-shell-win64\chrome-headless-shell.exe'; sha256 = ('c'*64)
             packageFiles = 20; packageSha256 = ('d'*64); cacheFiles = 30; cacheSha256 = ('e'*64)
             cache = "$Root\playwright-cache"; packages = "$Root\node_modules"; lock = "$Root\package-lock.json"; probe = "$Root\browser-probe.mjs" }
        }
        function Install-SpikeRust($Manifest, $Source, $Commit) {
          $tDir = Join-Path $Manifest.childRoot 'target'
          $null = New-Item -ItemType Directory -Path $tDir -Force
          @{ target = $tDir; source = "$($Manifest.root)\rust\source"; toolchain = "$($Manifest.root)\rust\toolchain"; cargoHome = "$($Manifest.root)\rust\cargo-home"
             rustc = "$($Manifest.root)\rust\toolchain\bin\rustc.exe"; cargo = "$($Manifest.root)\rust\toolchain\bin\cargo.exe"
             linker = 'C:\vc\link.exe'; linkerSha256 = ('e'*64); commit = $Commit; msvcVersion = '14.44'; sdkVersion = '10.0.26100.0'
             sourceFiles = 1; sourceSha256 = ('1'*64); cargoHomeFiles = 1; cargoHomeSha256 = ('2'*64); toolchainFiles = 1; toolchainSha256 = ('3'*64) }
        }
        function New-T00FullSuiteStaging {
          param($Root,$ChildRoot,$SourceRoot,$Commit,$Sid,$Tools,$Browser,$Rust)
          @{ schema = 1; root = $Root; childRoot = $ChildRoot; sourceRoot = $SourceRoot; commit = $Commit; sid = $Sid
             bundlePath = "$Root\repo.bundle"; bundleSha256 = ('4'*64); sourceRef = "$Root\source"; sourceFiles = 10; sourceSha256 = ('5'*64)
             pwsh = $Tools.pwsh; pwshDir = (Split-Path -Parent $Tools.pwsh); node = "$Root\node\node.exe"; nodeDir = "$Root\node"; npm = "$Root\node\npm.cmd"
             nodeVersion = 'v24.19.0'; npmVersion = '11.0.0'; git = "$Root\git\cmd\git.exe"; gitDir = "$Root\git\cmd"; gitVersion = 'git version 2.47.0'
             rust = ($Rust + @{ bin = "$Root\rust\toolchain\bin"; componentHashes = @{ rustfmt = ('6'*64); cargoClippy = ('7'*64) }; componentVersions = @{ rustfmt = 'rustfmt 1.8.0'; cargoClippy = 'clippy 0.1.85' } })
             browser = $Browser; lockedNodeModules = "$Root\locked-node-modules"; packageLockSha256 = ('8'*64) }
        }
        function Invoke-SpikeWithoutGitSelectors([scriptblock]$Action) { & $Action }
        function git { param($A,$B) $global:LASTEXITCODE = 0; $expectedCommit }
        function Resolve-DnsName { param($Name,$Type) @{ IPAddress = '192.0.2.10' } }
        function Get-Command { param($Name) @{ Source = "$pfRoot\$Name" } }
        function Start-SpikeMode($Manifest, $ChildMode, $Credential, $ChildStage) {
          $fixture.launched += "$ChildMode/$ChildStage"
          $cRoot = $Manifest.childRoot
          $coldOut = Join-Path $cRoot 'full-suite-cold'
          $warmOut = Join-Path $cRoot 'full-suite-warm'
          $cold = New-Mock14Phases $coldOut $fixture.sourceStable
          $warm = New-Mock14Phases $warmOut $fixture.sourceStable
          $warm.targetMode = 'Warm'; $warm.grandTotalSeconds = 18.0; $warm.deltaVsBudgetSeconds = -52.0
          $childRes = @{
            sid = $expectedSid; pid = 2234; canaryDenied = $true; outputWritable = $true; profileWritable = $true
            start = (Get-SpikeTick); end = (Get-SpikeTick); probe = @{ connected = $true; loopback = $true }
            versions = @{ powershell = '7.5.4'; node = 'v24.19.0' }
            checkout = @{ checkout = (Join-Path $cRoot 'checkout'); commit = $expectedCommit; verifiedFiles = 40; nodeModulesCopied = $true; verified = $true }
            cargoTargetDir = (Join-Path $cRoot 'target')
            coldFullSuite = $cold; warmFullSuite = $warm
          }
          Save-SpikeJson $childRes (Join-Path $cRoot "$ChildStage.json")
          $p = [pscustomobject]@{ Id = 2234; ExitCode = 0; HasExited = $true; StartTime = [DateTime]::UtcNow }
          $p | Add-Member ScriptMethod WaitForExit { param($Timeout) $true }
          $p | Add-Member ScriptMethod Kill { param($Tree) }
          $p
        }
        function Get-SpikeRunRoot { $pfRoot }
        function Get-SpikeInventory { $fixture.forbidden += 'inventory'; throw 'connected-full-suite touched NIC inventory' }
        function Set-SpikeAdapter { $fixture.forbidden += 'nic'; throw 'connected-full-suite touched NIC' }
        function Register-ScheduledTask { $fixture.forbidden += 'watchdog'; throw 'connected-full-suite registered Watchdog' }
        function Get-SpikeTreeSeal { param($Path,[switch]$SkipRegistryLinks)
          if ($Path -like '*\node_modules') { return @{ files = 20; sha256 = ('d'*64) } }
          if ($Path -like '*\playwright-cache') { return @{ files = 30; sha256 = ('e'*64) } }
          @{ files = 1; sha256 = ('1'*64) }
        }
        $oldSha = $env:GITHUB_SHA; $env:GITHUB_SHA = $expectedCommit
        try {
          Invoke-SpikeRun 1>$null
          $receipt = Read-SpikeJson (Join-Path $outDir 'connected-full-suite.json')
          if (!$receipt.pass -or $receipt.kind -cne 'connected-full-suite') { throw 'connected-full-suite receipt did not pass' }
          if ($receipt.coldFullSuite.phaseCount -ne 14 -or $receipt.warmFullSuite.phaseCount -ne 14) { throw 'connected-full-suite missing 14 phases' }
          if (!$receipt.coldFullSuite.allSourceStable -or !$receipt.warmFullSuite.allSourceStable) { throw 'connected-full-suite missing sourceStable' }
          if ($receipt.checkout -notmatch '^\[controller\]\\child\\checkout$' -or $receipt.cargoTargetDir -notmatch '^\[controller\]\\child\\target$') { throw 'checkout or CARGO_TARGET_DIR escaped childRoot or failed redaction' }
          if ($fixture.forbidden.Count -or ($fixture.launched -join ',') -cne 'Child/before') { throw 'connected-full-suite touched NIC or Watchdog' }
          if (!(Test-Path -LiteralPath (Join-Path $outDir 'full-suite-logs\cold\ci-core\core-1.log')) -or !(Test-Path -LiteralPath (Join-Path $outDir 'full-suite-logs\warm\ci-hardware\hardware-1.log'))) {
            throw 'connected-full-suite did not export per-phase logs'
          }
          $fixture.sourceStable = $false
          $outDirBad = Join-Path $scratch.FullName 'out-connected-full-bad'
          $Output = $outDirBad
          Assert-Throws { Invoke-SpikeRun 1>$null } 'connected-full-suite unstable source'
          $badReceipt = Read-SpikeJson (Join-Path $outDirBad 'connected-full-suite.json')
          if ($badReceipt.pass) { throw 'unstable source produced pass=$true' }
        } finally {
          $env:GITHUB_SHA = $oldSha
        }
      }

      # 3.3 disconnected-full-suite mock e2e (offline VM, SYSTEM Watchdog + Job Object, 14 phases, redaction)
      & {
        $Scenario = 'disconnected-full-suite'
        $outDir = Join-Path $scratch.FullName 'out-disconnected-full'
        $Output = $outDir
        $expectedSid = 'S-1-5-21-123-456-789-1003'; $expectedCommit = 'd' * 40
        $pfRoot = Join-Path $scratch.FullName 'ProgramFilesDisconn'
        $null = New-Item -ItemType Directory -Path $pfRoot
        $fixture = @{ launched = @(); registered = $false; unregistered = $false; timeLimitMinutes = 0; sourceStable = $true }
        $opaqueGuid = '00000000-0000-0000-0000-000000000077'
        $mockAdapters = @(
          @{ guid = $opaqueGuid; device = 'PCI\VEN_OPAQUE_NIC'; index = 9; admin = 'Up'; status = 'Up'
             identityProperties = @{ deviceId = 'opaque-dev-77'; interfaceName = 'NDIS\opaque-if-77'; netLuid = '777777777'; interfaceIndex = 9; interfaceAdminStatus = 1; hidden = $false; virtual = $false; hardware = $true }
             bindings = @(@{ ComponentID = 'ms_tcpip'; Enabled = $true }) }
        )
        function Get-SpikePlatform { @{ windows = $true; admin = $true; actions = ''; runner = ''; workflow = ''; job = ''; temp = ''; branch = ''; offlineVm = $true; offlineVmFlag = $true; offlineVmReceipt = $vmReceiptPath } }
        function Get-SpikeSid { 'S-1-5-21-123-456-789-500' }
        function Get-SpikeRunRoot { $pfRoot }
        function New-LocalUser { param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires) @{ SID = @{ Value = $expectedSid } } }
        function Add-LocalGroupMember { param($SID,$Member) }
        function Get-LocalGroup { @{ SID = @{ Value = 'S-1-5-32-545' } } }
        function Get-LocalGroupMember { param($SID) @{ SID = @{ Value = $expectedSid } } }
        function Remove-LocalUser { param($Name) }
        function Set-SpikeAcl { param($Path,$Sid,$Rights) }
        function Assert-SpikeSealed { param($Path,$ControllerSid) }
        function Install-SpikeTools { param($Root,$Pwsh,$Node)
          $null = New-Item -ItemType Directory -Path "$Root\powershell" -Force
          'pwsh' | Set-Content "$Root\powershell\pwsh.exe"
          @{ pwsh = "$Root\powershell\pwsh.exe"; node = 'mockNode'; runtimeFiles = 1; runtimeManifest = '{"schema":1,"files":{"pwsh.exe":"' + ('a'*64) + '"}}'; runtimeHash = ('b' * 64) }
        }
        function mockNode { $global:LASTEXITCODE = 0; 'v24.19.0' }
        function Get-FileHash { param($Path,$LiteralPath) @{ Hash = ('a' * 64) } }
        function Install-SpikeBrowser($Root, $Node, $Source) {
          @{ playwright = '1.64.1'; revision = '1248'; version = '156.0.8078.4'; lockSha256 = ('b'*64); probeSha256 = ('a'*64)
             executable = 'chromium_headless_shell-1248\chrome-headless-shell-win64\chrome-headless-shell.exe'; sha256 = ('c'*64)
             packageFiles = 20; packageSha256 = ('d'*64); cacheFiles = 30; cacheSha256 = ('e'*64)
             cache = "$Root\playwright-cache"; packages = "$Root\node_modules"; lock = "$Root\package-lock.json"; probe = "$Root\browser-probe.mjs" }
        }
        function Install-SpikeRust($Manifest, $Source, $Commit) {
          $tDir = Join-Path $Manifest.childRoot 'target'
          $null = New-Item -ItemType Directory -Path $tDir -Force
          @{ target = $tDir; source = "$($Manifest.root)\rust\source"; toolchain = "$($Manifest.root)\rust\toolchain"; cargoHome = "$($Manifest.root)\rust\cargo-home"
             rustc = "$($Manifest.root)\rust\toolchain\bin\rustc.exe"; cargo = "$($Manifest.root)\rust\toolchain\bin\cargo.exe"
             linker = 'C:\vc\link.exe'; linkerSha256 = ('e'*64); commit = $Commit; msvcVersion = '14.44'; sdkVersion = '10.0.26100.0'
             sourceFiles = 1; sourceSha256 = ('1'*64); cargoHomeFiles = 1; cargoHomeSha256 = ('2'*64); toolchainFiles = 1; toolchainSha256 = ('3'*64) }
        }
        function New-T00FullSuiteStaging {
          param($Root,$ChildRoot,$SourceRoot,$Commit,$Sid,$Tools,$Browser,$Rust)
          @{ schema = 1; root = $Root; childRoot = $ChildRoot; sourceRoot = $SourceRoot; commit = $Commit; sid = $Sid
             bundlePath = "$Root\repo.bundle"; bundleSha256 = ('4'*64); sourceRef = "$Root\source"; sourceFiles = 10; sourceSha256 = ('5'*64)
             pwsh = $Tools.pwsh; pwshDir = (Split-Path -Parent $Tools.pwsh); node = "$Root\node\node.exe"; nodeDir = "$Root\node"; npm = "$Root\node\npm.cmd"
             nodeVersion = 'v24.19.0'; npmVersion = '11.0.0'; git = "$Root\git\cmd\git.exe"; gitDir = "$Root\git\cmd"; gitVersion = 'git version 2.47.0'
             rust = ($Rust + @{ bin = "$Root\rust\toolchain\bin"; componentHashes = @{ rustfmt = ('6'*64); cargoClippy = ('7'*64) }; componentVersions = @{ rustfmt = 'rustfmt 1.8.0'; cargoClippy = 'clippy 0.1.85' } })
             browser = $Browser; lockedNodeModules = "$Root\locked-node-modules"; packageLockSha256 = ('8'*64) }
        }
        function Invoke-SpikeWithoutGitSelectors([scriptblock]$Action) { & $Action }
        function git { param($A,$B) $global:LASTEXITCODE = 0; $expectedCommit }
        function Resolve-DnsName { param($Name,$Type) @{ IPAddress = '192.0.2.10' } }
        function Get-Command { param($Name) @{ Source = "$pfRoot\$Name" } }
        function Get-SpikeInventory { @{ tick = (Get-SpikeTick); utc = [DateTime]::UtcNow.ToString('o'); adapters = $mockAdapters; interfaces = @(@{ InterfaceIndex = 9 }); routes = @(@{ InterfaceIndex = 9 }) } }
        function New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory) @{ Execute = $Execute; Argument = $Argument } }
        function New-ScheduledTaskSettingsSet { param($ExecutionTimeLimit,[switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries)
          $fixture.timeLimitMinutes = $ExecutionTimeLimit.TotalMinutes
          @{ ExecutionTimeLimit = $ExecutionTimeLimit; RunOnlyIfNetworkAvailable = $false; RunOnlyIfIdle = $false }
        }
        function Register-ScheduledTask { param($TaskName,$Action,$Settings,$User,$RunLevel) $fixture.registered = $true }
        function Unregister-ScheduledTask { param($TaskName,[switch]$Confirm) $fixture.unregistered = $true }
        function Start-ScheduledTask {
          param($TaskName)
          $root = $fixture.currentRoot
          $cRoot = Join-Path $root 'child'
          $arm = Read-SpikeJson (Join-Path $root 'arm.json')
          $disabledTick = (Get-SpikeTick)
          Save-SpikeJson @{ pid = 9001; sid = 'S-1-5-18'; trackingAbsent = $true; independent = $true; snapshot = 'ok' } (Join-Path $root 'ack.json')
          Save-SpikeJson @{ tick = $disabledTick; adapters = $mockAdapters } (Join-Path $root 'release.json')
          $suiteOut = Join-Path $cRoot 'full-suite-during'
          $fs = New-Mock14Phases $suiteOut $fixture.sourceStable
          # Inject sensitive adapter/root token into one log to verify Protect-SpikeEvidence redaction!
          "secret root=$root adapter=$opaqueGuid pnp=PCI\VEN_OPAQUE_NIC dev=opaque-dev-77" | Set-Content -LiteralPath (Join-Path $suiteOut 'ci-core\core-1.log')
          $duringStart = (Get-SpikeTick)
          $duringEnd = $duringStart + 100
          Save-SpikeJson @{
            sid = $expectedSid; pid = 3334; canaryDenied = $true; outputWritable = $true; profileWritable = $true
            start = $duringStart; end = $duringEnd; probe = @{ connected = $false; loopback = $true }
            checkout = @{ checkout = (Join-Path $cRoot 'checkout'); commit = $expectedCommit; verifiedFiles = 40; nodeModulesCopied = $true; verified = $true }
            cargoTargetDir = (Join-Path $cRoot 'target')
            fullSuite = $fs
          } (Join-Path $cRoot 'during.json')
          $restoreTick = $duringEnd + [Diagnostics.Stopwatch]::Frequency
          Save-SpikeJson @{
            samples = @(@{ tick = ($disabledTick + 10); isolated = $true; adapters = $mockAdapters })
            error = $null; complete = $true
          } (Join-Path $root 'timeline.json')
          Save-SpikeJson @{
            pass = $true; deadline = $arm.deadline; trigger = 'child-exited'; childStopped = $true; supervisorStopped = $true; networkHeld = $false
            restoreStart = $restoreTick; restoreEnd = ($restoreTick + 10); errors = @()
            jobContainment = @{
              limits = @{ limitFlags = '0x2208'; activeProcessLimit = 128; jobMemoryLimitBytes = 6442450944; breakawayAllowed = $false }
              totalProcesses = 18; totalTerminatedProcesses = 18; peakJobMemoryBytes = 104857600; activeProcessesAfter = 0; terminatedByJob = $true; allExited = $true
            }
          } (Join-Path $root 'recovery.json')
        }
        function Start-SpikeMode($Manifest, $ChildMode, $Credential, $ChildStage) {
          $fixture.launched += "$ChildMode/$ChildStage"
          $fixture.currentRoot = $Manifest.root
          $cRoot = $Manifest.childRoot
          if ($ChildMode -eq 'Child' -and $ChildStage -in @('before','after')) {
            Save-SpikeJson @{ sid = $expectedSid; pid = 3331; start = (Get-SpikeTick); end = (Get-SpikeTick); canaryDenied = $true; outputWritable = $true; profileWritable = $true; probe = @{ connected = $true; loopback = $true } } (Join-Path $cRoot "$ChildStage.json")
          } elseif ($ChildMode -eq 'Child' -and $ChildStage -eq 'during') {
            Save-SpikeJson @{ sid = $expectedSid; pid = 3334 } (Join-Path $cRoot 'ready.json')
          } elseif ($ChildMode -eq 'Monitor') {
            Save-SpikeJson @{ pid = 3335 } (Join-Path $Manifest.root 'monitor-ready.json')
          } elseif ($ChildMode -eq 'Supervisor') {
            $tick = Get-SpikeTick
            Save-SpikeJson @{ tick = $tick; deadline = $tick + [int64]$Manifest.seconds * [Diagnostics.Stopwatch]::Frequency; child = @{ id = 3334; start = 123 }; supervisor = @{ id = 3336; start = 122 } } (Join-Path $Manifest.root 'arm.json')
          }
          $p = [pscustomobject]@{ Id = $(if ($ChildStage -eq 'during') { 3334 } elseif ($ChildMode -eq 'Supervisor') { 3336 } else { 3331 }); ExitCode = 0; HasExited = $true; StartTime = [DateTime]::UtcNow }
          $p | Add-Member ScriptMethod WaitForExit { param($Timeout) $true }
          $p | Add-Member ScriptMethod Kill { param($Tree) }
          $p
        }
        Invoke-SpikeRun 1>$null
        $proofPath = Join-Path $outDir 'proof.json'
        $proofRaw = Get-Content -LiteralPath $proofPath -Raw
        $proofObj = Read-SpikeJson $proofPath
        if (!$proofObj.pass -or $proofObj.kind -cne 'disconnected-full-suite') { throw 'disconnected-full-suite proof did not pass' }
        if ($fixture.timeLimitMinutes -lt 8) { throw "Watchdog ExecutionTimeLimit too low for 14-phase suite: $($fixture.timeLimitMinutes)" }
        if ($proofObj.fullSuite.phaseCount -ne 14 -or !$proofObj.fullSuite.allSourceStable) { throw 'disconnected-full-suite missing 14 stable phases' }
        if ($proofObj.checkout -notmatch '^\[controller\]\\child\\checkout$' -or $proofObj.cargoTargetDir -notmatch '^\[controller\]\\child\\target$') { throw 'disconnected-full-suite checkout/target path failed' }
        if (!$proofObj.jobContainment -or $proofObj.jobContainment.activeProcessesAfter -ne 0 -or $proofObj.jobContainment.totalProcesses -ne 18 -or $proofObj.jobContainment.peakJobMemoryBytes -ne 104857600) { throw 'disconnected-full-suite missing Job containment accounting' }
        if ($proofObj.isolationDurationSeconds -le 0) { throw 'disconnected-full-suite missing isolationDurationSeconds' }
        if ($proofRaw -match [regex]::Escape($opaqueGuid) -or $proofRaw -match 'VEN_OPAQUE_NIC|opaque-dev-77|opaque-if-77|777777777' -or $proofRaw -match [regex]::Escape($fixture.currentRoot)) {
          throw 'Protect-SpikeEvidence failed to redact adapter identities or controller root in proof.json'
        }
        $exportedLog = Get-Content -LiteralPath (Join-Path $outDir 'full-suite-logs\ci-core\core-1.log') -Raw
        if ($exportedLog -match [regex]::Escape($opaqueGuid) -or $exportedLog -match 'VEN_OPAQUE_NIC|opaque-dev-77' -or $exportedLog -match [regex]::Escape($fixture.currentRoot)) {
          throw 'Protect-SpikeEvidence failed to redact exported full-suite phase log'
        }
      }

      # 3.4 Copy-T00NodeAndNpm accepts unsealed hostedtoolcache node.exe source while sealing staged copy
      & {
        $tcNodeDir = Join-Path $scratch.FullName 'hostedtoolcache\node\24.19.0\x64'
        $null = New-Item -ItemType Directory -Path "$tcNodeDir\node_modules\npm\bin" -Force
        Copy-Item (Get-Command node.exe).Source "$tcNodeDir\node.exe"
        'echo npm' | Set-Content "$tcNodeDir\npm.cmd"
        'console.log("11.0.0")' | Set-Content "$tcNodeDir\node_modules\npm\bin\npm-cli.js"
        $sealedRoot = Join-Path $scratch.FullName 'sealed-node-root'
        $null = New-Item -ItemType Directory -Path $sealedRoot
        $script:sealedStaged = [Collections.Generic.List[string]]::new()
        $origSealed = ${function:Assert-SpikeSealed}
        function Assert-SpikeSealed([string]$Path, [string]$ControllerSid = ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
          if ($Path.StartsWith($sealedRoot, [StringComparison]::OrdinalIgnoreCase)) { $script:sealedStaged.Add($Path); return }
          & $origSealed $Path $ControllerSid
        }
        $nodeOut = Copy-T00NodeAndNpm $sealedRoot "$tcNodeDir\node.exe" ''
        if ($script:sealedStaged -notcontains "$sealedRoot\node\node.exe" -or $script:sealedStaged -notcontains "$sealedRoot\node\npm.cmd" -or !$nodeOut.nodeSha256) {
          throw 'Copy-T00NodeAndNpm did not seal staged node/npm copies'
        }
      }

      # 3.5 Invoke-T00FullSuite suppresses ci.ps1 stdout/stderr from return pipeline so Read-SpikeFullSuiteResult receives IDictionary
      & {
        $coDir = Join-Path $scratch.FullName 'child-stdout-test\checkout'
        $outSuite = Join-Path $scratch.FullName 'child-stdout-test\full-suite-cold'
        $tgtDir = Join-Path $scratch.FullName 'child-stdout-test\target'
        $null = New-Item -ItemType Directory -Path "$coDir\scripts",$tgtDir -Force
        @'
param($Suite,$Output)
Write-Output "noisy-stdout-$Suite-line-1"
Write-Output "noisy-stdout-$Suite-line-2"
[Console]::Error.WriteLine("noisy-stderr-$Suite")
New-Item -ItemType Directory -Path $Output -Force | Out-Null
$n = switch ($Suite) { 'core' { 10 } 'browser' { 3 } 'hardware' { 1 } }
$p = 1..$n | ForEach-Object { @{ phase = "$Suite-$_"; seconds = 1.1; exitCode = 0; log = "$Suite-$_.log"; sha256 = ('a'*64) } }
@{ suite = $Suite; sourceStable = $true; phases = @($p) } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $Output 'receipt.json')
'@ | Set-Content "$coDir\scripts\ci.ps1"
        $pwshExe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $summary = Invoke-T00FullSuite -CheckoutPath $coDir -OutputRoot $outSuite -PwshExe $pwshExe -TargetMode Cold -TargetDir $tgtDir
        if ($summary -isnot [Collections.IDictionary]) {
          throw "Invoke-T00FullSuite polluted return pipeline with $($summary.GetType().FullName)"
        }
        $verified = Read-SpikeFullSuiteResult $summary (Join-Path $scratch.FullName 'child-stdout-test') 'Cold'
        if ($verified.phaseCount -ne 14 -or !$verified.allSourceStable) {
          throw 'Read-SpikeFullSuiteResult failed on stdout-emitting ci.ps1'
        }
      }

      # 3.6 connected-full-suite exports redacted diagnostic logs when Child fails
      & {
        $Scenario = 'connected-full-suite'
        $outDirDiag = Join-Path $scratch.FullName 'out-connected-diag'
        $Output = $outDirDiag
        $expectedSid = 'S-1-5-21-123-456-789-1004'; $expectedCommit = 'e' * 40
        $pfRoot = Join-Path $scratch.FullName 'ProgramFilesDiag'
        $null = New-Item -ItemType Directory -Path $pfRoot
        $diagRoot = @{ path = '' }
        function Get-SpikePlatform { @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-gate-c' } }
        function Get-SpikeSid { 'S-1-5-21-123-456-789-500' }
        function Get-SpikeRunRoot { $pfRoot }
        function New-LocalUser { param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires) @{ SID = @{ Value = $expectedSid } } }
        function Add-LocalGroupMember { param($SID,$Member) }
        function Get-LocalGroup { @{ SID = @{ Value = 'S-1-5-32-545' } } }
        function Get-LocalGroupMember { param($SID) @{ SID = @{ Value = $expectedSid } } }
        function Remove-LocalUser { param($Name) }
        function Set-SpikeAcl { param($Path,$Sid,$Rights) }
        function Assert-SpikeSealed { param($Path,$ControllerSid) }
        function Install-SpikeTools { param($Root,$Pwsh,$Node)
          $null = New-Item -ItemType Directory -Path "$Root\powershell" -Force
          'pwsh' | Set-Content "$Root\powershell\pwsh.exe"
          @{ pwsh = "$Root\powershell\pwsh.exe"; node = 'mockNode'; runtimeFiles = 1; runtimeManifest = '{"schema":1,"files":{"pwsh.exe":"' + ('a'*64) + '"}}'; runtimeHash = ('b' * 64) }
        }
        function mockNode { $global:LASTEXITCODE = 0; 'v24.19.0' }
        function Get-FileHash { param($Path,$LiteralPath) @{ Hash = ('a' * 64) } }
        function Install-SpikeBrowser($Root, $Node, $Source) { @{ cache = "$Root\playwright-cache" } }
        function Install-SpikeRust($Manifest, $Source, $Commit) { @{ target = "$($Manifest.childRoot)\target"; source = "$($Manifest.root)\rust\source"; toolchain = "$($Manifest.root)\rust\toolchain"; cargoHome = "$($Manifest.root)\rust\cargo-home"; rustc = 'rustc.exe'; cargo = 'cargo.exe'; linker = 'link.exe' } }
        function New-T00FullSuiteStaging { param($Root,$ChildRoot,$SourceRoot,$Commit,$Sid,$Tools,$Browser,$Rust) @{ sourceFiles = 1; sourceSha256 = ('1'*64); bundleSha256 = ('2'*64); packageLockSha256 = ('3'*64); rust = @{ componentHashes = @{} } } }
        function Invoke-SpikeWithoutGitSelectors([scriptblock]$Action) { & $Action }
        function git { param($A,$B) $global:LASTEXITCODE = 0; $expectedCommit }
        function Resolve-DnsName { param($Name,$Type) @{ IPAddress = '192.0.2.10' } }
        function Get-Command { param($Name) @{ Source = "$pfRoot\$Name" } }
        function Start-SpikeMode($Manifest, $ChildMode, $Credential, $ChildStage) {
          $diagRoot.path = $Manifest.root
          "child-stdout root=$($Manifest.root)" | Set-Content -LiteralPath (Join-Path $Manifest.root 'Child-before.log')
          "child-stderr failed at $($Manifest.root)" | Set-Content -LiteralPath (Join-Path $Manifest.root 'Child-before.stderr')
          $fsDir = Join-Path $Manifest.childRoot 'full-suite-cold\ci-core'
          $null = New-Item -ItemType Directory -Path $fsDir -Force
          "runner-out $($Manifest.root)" | Set-Content -LiteralPath (Join-Path $Manifest.childRoot 'full-suite-cold\ci-core-runner.log')
          "runner-err $($Manifest.root)" | Set-Content -LiteralPath (Join-Path $Manifest.childRoot 'full-suite-cold\ci-core-runner.log.stderr')
          "phase-log $($Manifest.root)" | Set-Content -LiteralPath (Join-Path $fsDir 'cargo-test.log')
          $p = [pscustomobject]@{ Id = 4434; ExitCode = 1; HasExited = $true; StartTime = [DateTime]::UtcNow }
          $p | Add-Member ScriptMethod WaitForExit { param($Timeout) $true }
          $p | Add-Member ScriptMethod Kill { param($Tree) }
          $p
        }
        $oldSha = $env:GITHUB_SHA; $env:GITHUB_SHA = $expectedCommit
        try {
          Assert-Throws { Invoke-SpikeRun 1>$null } 'connected-full-suite baseline exit 1'
          $diagDir = Join-Path $outDirDiag 'diagnostic-logs'
          foreach ($rel in @('Child-before.log','Child-before.stderr','full-suite-cold\ci-core-runner.log','full-suite-cold\ci-core-runner.log.stderr','full-suite-cold\ci-core\cargo-test.log')) {
            $exported = Join-Path $diagDir $rel
            if (!(Test-Path -LiteralPath $exported)) { throw "Missing exported diagnostic log on failure: $rel" }
            $txt = Get-Content -LiteralPath $exported -Raw
            if ($txt -match [regex]::Escape($diagRoot.path) -or $txt -notmatch '\[controller\]') {
              throw "Diagnostic log was not redacted: $rel"
            }
          }
        } finally {
          $env:GITHUB_SHA = $oldSha
        }
      }

      Write-Output 'PASS Round 3 FullSuite checks (offline VM host guards, connected-full-suite & disconnected-full-suite e2e)'
    } finally {
      $scratch.Delete($true)
    }
  }
  if ($Focus -ceq 'FullSuite') { return }
}
& {
  $scratch = [IO.Directory]::CreateTempSubdirectory('t00-rust-proof-')
  try {
    $root = Join-Path $scratch.FullName 'controller'
    $childRoot = Join-Path $root 'child'
    $target = Join-Path $childRoot 'target'
    $sourceDir = Join-Path $root 'source'
    $supportDir = Join-Path $sourceDir 'bridge\rust\tests\support'
    $depsDir = Join-Path $target 'debug\deps'
    New-Item -ItemType Directory -Path $supportDir,$depsDir | Out-Null
    $manifestPath = Join-Path $sourceDir 'bridge\rust\Cargo.toml'
    $srcPath = Join-Path $supportDir 'contract_server.rs'
    '[package]' | Set-Content -LiteralPath $manifestPath
    'fn main() {}' | Set-Content -LiteralPath $srcPath
    $exeRel = 'debug/deps/contract_server-0123.exe'
    $exeFull = Join-Path $depsDir 'contract_server-0123.exe'
    [IO.File]::WriteAllBytes($exeFull, [Text.Encoding]::ASCII.GetBytes("MZ-inert-contract-server-test-bytes`n"))
    $expectedSha = (Get-FileHash -LiteralPath $exeFull -Algorithm SHA256).Hash.ToLowerInvariant()
    $buildLog = Join-Path $root 'cargo-build.log'
    $commit = 'b' * 40
    $rustVer = 'rustc 1.100.0 (0ef1bc386 2026-11-09)'
    $cargoVer = 'cargo 1.100.0 (3acc79c0c 2026-11-05)'
    function Write-CargoLog([string]$Path, $ArtifactOverrides = @{}, $BuildFinished = @{ reason = 'build-finished'; success = $true }, [object[]]$ExtraRows = @()) {
      $baseArtifact = [ordered]@{
        reason = 'compiler-artifact'
        manifest_path = $manifestPath
        target = [ordered]@{
          kind = @('test')
          crate_types = @('bin')
          name = 'contract-server'
          src_path = $srcPath
          test = $true
        }
        filenames = @($exeFull, ($exeFull -replace '\.exe$', '.pdb'))
        executable = $exeFull
        fresh = $false
      }
      foreach ($key in $ArtifactOverrides.Keys) {
        if ($key -eq 'target' -and $ArtifactOverrides[$key] -is [Collections.IDictionary]) {
          foreach ($tk in $ArtifactOverrides[$key].Keys) { $baseArtifact['target'][$tk] = $ArtifactOverrides[$key][$tk] }
        } else {
          $baseArtifact[$key] = $ArtifactOverrides[$key]
        }
      }
      $depRow = @{
        reason = 'compiler-artifact'
        manifest_path = $manifestPath
        target = @{ kind = @('lib'); crate_types = @('lib'); name = 'razer-hid-helper'; src_path = (Join-Path $sourceDir 'bridge\rust\src\lib.rs'); test = $true }
        filenames = @((Join-Path $depsDir 'librazer_hid_helper.rlib'))
        executable = $null
        fresh = $false
      }
      $scriptRow = @{ reason = 'build-script-executed'; package_id = 'razer-hid-helper@0.1.0' }
      $rows = [Collections.Generic.List[string]]::new()
      $rows.Add(($depRow | ConvertTo-Json -Depth 8 -Compress))
      $rows.Add(($scriptRow | ConvertTo-Json -Depth 8 -Compress))
      $rows.Add(($baseArtifact | ConvertTo-Json -Depth 8 -Compress))
      foreach ($extra in $ExtraRows) {
        if ($extra -is [string]) { $rows.Add($extra) }
        else { $rows.Add(($extra | ConvertTo-Json -Depth 8 -Compress)) }
      }
      if ($null -ne $BuildFinished) { $rows.Add(($BuildFinished | ConvertTo-Json -Depth 8 -Compress)) }
      [IO.File]::WriteAllLines($Path, $rows, [Text.UTF8Encoding]::new($false))
    }
    Write-CargoLog $buildLog
    function New-ValidRust {
      @{ root = $root; childRoot = $childRoot; target = $target; source = $sourceDir; manifestPath = $manifestPath; srcPath = $srcPath; buildLog = $buildLog; commit = $commit; rustVersion = $rustVer; cargoVersion = $cargoVer }
    }
    function New-ValidResult {
      @{ exitCode = 0; targetFilesBefore = 0; executable = $exeRel; sha256 = $expectedSha; versions = @{ rust = $rustVer; cargo = $cargoVer } }
    }

    # Positive test with inert bytes + stripping arbitrary child fields
    $noisyResult = New-ValidResult
    $noisyResult.extra = 'result-extra-sentinel'
    $noisyResult.stderr = 'private-stderr-sentinel'
    $noisyResult.buildLog = 'C:\child-selected\fake.log'
    $noisyResult.versions.extra = 'versions-extra-sentinel'
    $proof = Read-SpikeRustProof (New-ValidRust) $noisyResult
    if ($proof -isnot [Collections.IDictionary] -or @($proof.Keys).Count -ne 6) { throw 'Read-SpikeRustProof did not return exact allowlisted shape' }
    if ($proof.exitCode -isnot [int] -or $proof.exitCode -ne 0 -or $proof.targetFilesBefore -isnot [int] -or $proof.targetFilesBefore -ne 0) { throw 'Read-SpikeRustProof lost typed zero counters' }
    if ($proof.executable -cne $exeRel -or $proof.sha256 -cne $expectedSha -or $proof.rustVersion -cne $rustVer -or $proof.cargoVersion -cne $cargoVer) { throw 'Read-SpikeRustProof returned unexpected field values' }
    if (($proof | ConvertTo-Json -Depth 8) -match 'extra-sentinel|stderr-sentinel|child-selected') { throw 'Read-SpikeRustProof published arbitrary child fields' }

    # Positive normalization: uppercase sha256, backslash executable, mixed slashes in Cargo artifact, minimal 1.100.0 version
    $mixedExe = "$target\debug/deps\contract_server-0123.exe"
    Write-CargoLog $buildLog @{ executable = $mixedExe; filenames = @($mixedExe) }
    $normResult = New-ValidResult
    $normResult.executable = 'debug\deps\contract_server-0123.exe'
    $normResult.sha256 = $expectedSha.ToUpperInvariant()
    $normProof = Read-SpikeRustProof (New-ValidRust) $normResult
    if ($normProof.executable -cne $exeRel -or $normProof.sha256 -cne $expectedSha) { throw 'Read-SpikeRustProof failed normalization' }
    $minRust = New-ValidRust; $minRust.Remove('rustVersion'); $minRust.Remove('cargoVersion')
    $minResult = New-ValidResult; $minResult.versions = @{ rust = '1.100.0'; cargo = '1.100.0' }
    $minProof = Read-SpikeRustProof $minRust $minResult
    if ($minProof.rustVersion -cne '1.100.0' -or $minProof.cargoVersion -cne '1.100.0') { throw 'Read-SpikeRustProof failed minimal 1.100.0 check' }

    # Restore standard valid Cargo log before negative tests
    Write-CargoLog $buildLog

    # Negative: missing/non-dictionary proof & scalar/type rejections
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) $null } 'null result'
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) @((New-ValidResult)) } 'array result'
    Assert-Throws { Read-SpikeRustProof $null (New-ValidResult) } 'null controller metadata'
    foreach ($badCase in @(
      @{ name = 'nonzero exitCode'; edit = { param($x) $x.exitCode = 1 } },
      @{ name = 'missing exitCode'; edit = { param($x) $x.Remove('exitCode') } },
      @{ name = 'string exitCode'; edit = { param($x) $x.exitCode = '0' } },
      @{ name = 'bool exitCode'; edit = { param($x) $x.exitCode = $false } },
      @{ name = 'array exitCode'; edit = { param($x) $x.exitCode = @(0) } },
      @{ name = 'nonzero targetFilesBefore'; edit = { param($x) $x.targetFilesBefore = 1 } },
      @{ name = 'missing targetFilesBefore'; edit = { param($x) $x.Remove('targetFilesBefore') } },
      @{ name = 'array targetFilesBefore'; edit = { param($x) $x.targetFilesBefore = @(0) } },
      @{ name = 'missing executable'; edit = { param($x) $x.Remove('executable') } },
      @{ name = 'empty executable'; edit = { param($x) $x.executable = '  ' } },
      @{ name = 'array executable'; edit = { param($x) $x.executable = @($exeRel) } },
      @{ name = 'rooted drive executable'; edit = { param($x) $x.executable = $exeFull } },
      @{ name = 'rooted slash executable'; edit = { param($x) $x.executable = '/debug/deps/contract_server-0123.exe' } },
      @{ name = 'rooted backslash executable'; edit = { param($x) $x.executable = '\debug\deps\contract_server-0123.exe' } },
      @{ name = 'traversal .. executable'; edit = { param($x) $x.executable = 'debug/../../evil.exe' } },
      @{ name = 'dot segment executable'; edit = { param($x) $x.executable = 'debug/./deps/contract_server-0123.exe' } },
      @{ name = 'ADS colon executable'; edit = { param($x) $x.executable = 'debug/deps/contract_server-0123.exe:stream' } },
      @{ name = 'missing sha256'; edit = { param($x) $x.Remove('sha256') } },
      @{ name = 'array sha256'; edit = { param($x) $x.sha256 = @($expectedSha) } },
      @{ name = 'bad hex sha256'; edit = { param($x) $x.sha256 = 'g' * 64 } },
      @{ name = 'short sha256'; edit = { param($x) $x.sha256 = 'a' * 63 } },
      @{ name = 'mismatched sha256'; edit = { param($x) $x.sha256 = $(if ($expectedSha[0] -eq '0') { '1' } else { '0' }) + $expectedSha.Substring(1) } },
      @{ name = 'missing versions'; edit = { param($x) $x.Remove('versions') } },
      @{ name = 'array versions'; edit = { param($x) $x.versions = @(@{ rust = $rustVer; cargo = $cargoVer }) } },
      @{ name = 'array rust version'; edit = { param($x) $x.versions.rust = @($rustVer) } },
      @{ name = 'array cargo version'; edit = { param($x) $x.versions.cargo = @($cargoVer) } },
      @{ name = 'wrong rust version'; edit = { param($x) $x.versions.rust = 'rustc 1.99.0 (0ef1bc386 2026-11-09)' } },
      @{ name = 'nightly rust version'; edit = { param($x) $x.versions.rust = 'rustc 1.100.0-nightly (0ef1bc386 2026-11-09)' } },
      @{ name = 'wrong cargo version'; edit = { param($x) $x.versions.cargo = 'cargo 1.100.1 (3acc79c0c 2026-11-05)' } },
      @{ name = 'missing cargo version'; edit = { param($x) $x.versions.Remove('cargo') } },
      @{ name = 'minimal version rejected when banner expected'; edit = { param($x) $x.versions.rust = '1.100.0' } },
      @{ name = 'mismatched commit in result'; edit = { param($x) $x.commit = 'a' * 40 } }
    )) {
      $badRes = New-ValidResult
      & $badCase.edit $badRes
      Assert-Throws { Read-SpikeRustProof (New-ValidRust) $badRes } $badCase.name
    }

    # Negative: missing/empty executable on disk & executable mismatch vs artifact
    $otherExe = Join-Path $depsDir 'other_contract_server.exe'
    [IO.File]::WriteAllBytes($otherExe, [Text.Encoding]::ASCII.GetBytes('other'))
    $otherSha = (Get-FileHash -LiteralPath $otherExe -Algorithm SHA256).Hash.ToLowerInvariant()
    $mismatchRes = New-ValidResult; $mismatchRes.executable = 'debug/deps/other_contract_server.exe'; $mismatchRes.sha256 = $otherSha
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) $mismatchRes } 'executable mismatch vs Cargo artifact'
    $emptyExe = Join-Path $depsDir 'empty.exe'
    [IO.File]::WriteAllBytes($emptyExe, [byte[]]@())
    $emptySha = (Get-FileHash -LiteralPath $emptyExe -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-CargoLog $buildLog @{ executable = $emptyExe; filenames = @($emptyExe) }
    $emptyRes = New-ValidResult; $emptyRes.executable = 'debug/deps/empty.exe'; $emptyRes.sha256 = $emptySha
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) $emptyRes } 'zero-byte executable'
    Remove-Item -LiteralPath $emptyExe -Force
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) $emptyRes } 'missing executable file'

    # Negative: Cargo NDJSON log rejections (wrong target name/kind/src_path, multiple artifacts, fresh=true, failed build-finished, outside target, invalid JSON)
    $outsideExe = Join-Path $scratch.FullName 'outside.exe'
    [IO.File]::WriteAllBytes($outsideExe, [Text.Encoding]::ASCII.GetBytes('outside'))
    $outsideSrc = Join-Path $scratch.FullName 'outside_contract_server.rs'
    'fn main() {}' | Set-Content -LiteralPath $outsideSrc
    $wrongSrc = Join-Path $supportDir 'other.rs'
    'fn main() {}' | Set-Content -LiteralPath $wrongSrc

    Write-CargoLog $buildLog @{ target = @{ name = 'other-server' } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'wrong target.name'

    Write-CargoLog $buildLog @{ target = @{ kind = @('bin') } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'wrong target.kind bin'

    Write-CargoLog $buildLog @{ target = @{ kind = 'test' } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'non-array target.kind'

    Write-CargoLog $buildLog @{ target = @{ test = $false } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'target.test false'

    Write-CargoLog $buildLog @{ target = @{ src_path = $wrongSrc } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'wrong target.src_path inside source'

    Write-CargoLog $buildLog @{ target = @{ src_path = $outsideSrc } }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'target.src_path outside source'

    Write-CargoLog $buildLog @{ fresh = $true }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'fresh = true'

    Write-CargoLog $buildLog @{ fresh = 'false' }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'non-bool fresh'

    $dupArtifact = @{ reason = 'compiler-artifact'; manifest_path = $manifestPath; target = @{ kind = @('test'); name = 'contract-server'; src_path = $srcPath; test = $true }; executable = $exeFull; fresh = $false }
    Write-CargoLog $buildLog @{} @{ reason = 'build-finished'; success = $true } @($dupArtifact)
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'multiple contract-server compiler-artifacts'

    Write-CargoLog $buildLog @{} @{ reason = 'build-finished'; success = $false }
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'build-finished success false'

    function Assert-BuildLogReleased([string]$LogPath) {
      $stream = [IO.File]::Open($LogPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
      try { } finally { if ($stream) { $stream.Dispose() } }
      Remove-Item -LiteralPath $LogPath -Force
    }
    Write-CargoLog $buildLog @{ executable = $outsideExe; filenames = @($outsideExe) }
    $outsideSha = (Get-FileHash -LiteralPath $outsideExe -Algorithm SHA256).Hash.ToLowerInvariant()
    & {
      $script:hashedPaths = [Collections.Generic.List[string]]::new()
      $realGetFileHash = Get-Command Get-FileHash -CommandType Cmdlet
      function Get-FileHash {
        param($LiteralPath,$Path,$Algorithm)
        $script:hashedPaths.Add($LiteralPath)
        & $realGetFileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
      }
      $outsideRes = New-ValidResult; $outsideRes.executable = '..\outside.exe'; $outsideRes.sha256 = $outsideSha
      Assert-Throws { Read-SpikeRustProof (New-ValidRust) $outsideRes } 'artifact executable outside target'
      $rootedOutsideRes = New-ValidResult; $rootedOutsideRes.executable = $outsideExe; $rootedOutsideRes.sha256 = $outsideSha
      Assert-Throws { Read-SpikeRustProof (New-ValidRust) $rootedOutsideRes } 'rooted outside executable'
      if ($script:hashedPaths.Count) { throw 'Read-SpikeRustProof hashed a path outside controller target' }
    }
    Assert-BuildLogReleased $buildLog

    Write-CargoLog $buildLog @{} @{ reason = 'build-finished'; success = $true } @('not-valid-json')
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'invalid JSON line in build log'
    Assert-BuildLogReleased $buildLog

    [IO.File]::WriteAllText($buildLog, '')
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'empty build log'
    $decoyLog = Join-Path $root 'decoy-child-build.log'
    Write-CargoLog $decoyLog
    $childSelectedLogRes = New-ValidResult; $childSelectedLogRes.buildLog = $decoyLog
    Assert-Throws { Read-SpikeRustProof (New-ValidRust) $childSelectedLogRes } 'child-selected buildLog ignored when controller buildLog empty'

    # Restore valid Cargo log for controller metadata & reparse-point checks
    Write-CargoLog $buildLog

    # Negative: controller buildLog placement & commit checks
    $badCommitRust = New-ValidRust; $badCommitRust.commit = 'bad-commit'
    Assert-Throws { Read-SpikeRustProof $badCommitRust (New-ValidResult) } 'bad controller commit'
    $targetLog = Join-Path $target 'child-log.json'
    Copy-Item -LiteralPath $buildLog -Destination $targetLog
    $targetLogRust = New-ValidRust; $targetLogRust.buildLog = $targetLog
    Assert-Throws { Read-SpikeRustProof $targetLogRust (New-ValidResult) } 'buildLog inside target'
    $childLog = Join-Path $childRoot 'child-log.json'
    Copy-Item -LiteralPath $buildLog -Destination $childLog
    $childLogRust = New-ValidRust; $childLogRust.buildLog = $childLog
    Assert-Throws { Read-SpikeRustProof $childLogRust (New-ValidResult) } 'buildLog inside childRoot'
    $outsideLog = Join-Path $scratch.FullName 'outside-log.json'
    Copy-Item -LiteralPath $buildLog -Destination $outsideLog
    $outsideLogRust = New-ValidRust; $outsideLogRust.buildLog = $outsideLog
    Assert-Throws { Read-SpikeRustProof $outsideLogRust (New-ValidResult) } 'buildLog outside controller root'
    $missingLogRust = New-ValidRust; $missingLogRust.buildLog = Join-Path $root 'missing-build.log'
    $childLogRes = New-ValidResult; $childLogRes.buildLog = $buildLog
    Assert-Throws { Read-SpikeRustProof $missingLogRust $childLogRes } 'child-selected buildLog ignored'

    # Negative: ReparsePoint / Junction checks (real NTFS junctions, unprivileged)
    function Assert-ReparseRejected([scriptblock]$Action, [string]$Name) {
      $msg = ''
      try { & $Action } catch { $msg = $_.Exception.Message }
      if ($msg -notmatch 'ReparsePoint') { throw "ReparsePoint guard did not reject $Name (message='$msg')" }
    }
    $junctions = [Collections.Generic.List[string]]::new()
    $targetJunction = Join-Path $childRoot 'target-junction'
    New-Item -ItemType Junction -Path $targetJunction -Target $target | Out-Null
    $junctions.Add($targetJunction)
    $jRust = New-ValidRust; $jRust.target = $targetJunction
    Assert-ReparseRejected { Read-SpikeRustProof $jRust (New-ValidResult) } 'target as Junction'

    $junctionDebugParent = Join-Path $scratch.FullName 'real-debug'
    New-Item -ItemType Directory -Path (Join-Path $junctionDebugParent 'deps') | Out-Null
    $junctionExe = Join-Path $junctionDebugParent 'deps\contract_server-0123.exe'
    Copy-Item -LiteralPath $exeFull -Destination $junctionExe
    $subJunctionTarget = Join-Path $childRoot 'target-sub-junction'
    New-Item -ItemType Directory -Path $subJunctionTarget | Out-Null
    $subDebugJunction = Join-Path $subJunctionTarget 'debug'
    New-Item -ItemType Junction -Path $subDebugJunction -Target $junctionDebugParent | Out-Null
    $junctions.Add($subDebugJunction)
    $subLog = Join-Path $root 'sub-junction-build.log'
    $subExe = Join-Path $subDebugJunction 'deps\contract_server-0123.exe'
    $subArtifact = @{ reason = 'compiler-artifact'; manifest_path = $manifestPath; target = @{ kind = @('test'); name = 'contract-server'; src_path = $srcPath; test = $true }; executable = $subExe; fresh = $false }
    [IO.File]::WriteAllLines($subLog, @(($subArtifact | ConvertTo-Json -Depth 8 -Compress), '{"reason":"build-finished","success":true}'), [Text.UTF8Encoding]::new($false))
    $subJRust = New-ValidRust; $subJRust.target = $subJunctionTarget; $subJRust.buildLog = $subLog
    Assert-ReparseRejected { Read-SpikeRustProof $subJRust (New-ValidResult) } 'intermediate target\debug Junction'

    $sourceJunction = Join-Path $root 'source-junction'
    New-Item -ItemType Junction -Path $sourceJunction -Target $sourceDir | Out-Null
    $junctions.Add($sourceJunction)
    $sJRust = New-ValidRust; $sJRust.source = $sourceJunction; $sJRust.manifestPath = Join-Path $sourceJunction 'bridge\rust\Cargo.toml'; $sJRust.srcPath = Join-Path $sourceJunction 'bridge\rust\tests\support\contract_server.rs'
    Assert-ReparseRejected { Read-SpikeRustProof $sJRust (New-ValidResult) } 'source as Junction'

    $logJunctionDir = Join-Path $root 'log-junction'
    $realLogDir = Join-Path $root 'real-log-dir'
    New-Item -ItemType Directory -Path $realLogDir | Out-Null
    Copy-Item -LiteralPath $buildLog -Destination (Join-Path $realLogDir 'cargo-build.log')
    New-Item -ItemType Junction -Path $logJunctionDir -Target $realLogDir | Out-Null
    $junctions.Add($logJunctionDir)
    $lJRust = New-ValidRust; $lJRust.buildLog = Join-Path $logJunctionDir 'cargo-build.log'
    Assert-ReparseRejected { Read-SpikeRustProof $lJRust (New-ValidResult) } 'buildLog inside Junction directory'

    # Leaf ReparsePoint check: try real file SymbolicLink if permitted without privilege, else scoped Get-Item leaf attribute fixture
    $leafSym = Join-Path $depsDir 'sym_contract_server.exe'
    $symCreated = $false
    try {
      New-Item -ItemType SymbolicLink -Path $leafSym -Target $exeFull -ErrorAction Stop | Out-Null
      $symCreated = $true
    } catch { $symCreated = $false }
    if ($symCreated) {
      Write-CargoLog $buildLog @{ executable = $leafSym; filenames = @($leafSym) }
      $symRes = New-ValidResult; $symRes.executable = 'debug/deps/sym_contract_server.exe'
      Assert-ReparseRejected { Read-SpikeRustProof (New-ValidRust) $symRes } 'executable leaf SymbolicLink'
      Remove-Item -LiteralPath $leafSym -Force
    } else {
      & {
        $realGetItem = Get-Command Get-Item -CommandType Cmdlet
        function Get-Item {
          param($LiteralPath,[switch]$Force,$ErrorAction)
          $item = & $realGetItem -LiteralPath $LiteralPath -Force:$Force -ErrorAction:$ErrorAction
          if ($LiteralPath -eq $exeFull) {
            return [pscustomobject]@{ FullName = $item.FullName; PSIsContainer = $false; Attributes = ($item.Attributes -bor [IO.FileAttributes]::ReparsePoint); LinkType = 'SymbolicLink'; Length = $item.Length }
          }
          $item
        }
        Assert-ReparseRejected { Read-SpikeRustProof (New-ValidRust) (New-ValidResult) } 'executable leaf ReparsePoint'
      }
    }
  } finally {
    if ($junctions) {
      foreach ($j in $junctions) {
        if (Test-Path -LiteralPath $j) { [IO.Directory]::Delete($j, $false) }
      }
    }
    $scratch.Delete($true)
  }
}
if ($Focus -ceq 'RustProof') {
  Write-Output 'PASS Read-SpikeRustProof direct checks'
  return
}
if ($Focus -in @('RustNativeSmoke','RustLifetime')) {
  & {
    $repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    $commit = (Invoke-SpikeCleanGit $repoRoot @('rev-parse','HEAD') | Out-String).Trim()
    $scratch = [IO.Directory]::CreateTempSubdirectory('t00-rust-native-smoke-')
    $hasCargoHome = Test-Path -LiteralPath 'Env:CARGO_HOME'
    $savedCargoHome = if ($hasCargoHome) { (Get-Item -LiteralPath 'Env:CARGO_HOME').Value } else { $null }
    try {
      if (!$hasCargoHome -or [string]::IsNullOrWhiteSpace($savedCargoHome)) {
        $defaultCargo = Join-Path ([Environment]::GetEnvironmentVariable('USERPROFILE')) '.cargo'
        if (Test-Path -LiteralPath $defaultCargo) { Set-Item -LiteralPath 'Env:CARGO_HOME' -Value $defaultCargo }
      }
      $root = Join-Path $scratch.FullName 'controller'
      $childRoot = Join-Path $root 'child'
      $null = New-Item -ItemType Directory -Path $childRoot
      $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
      if (!$isAdmin) {
        function Set-SpikeAcl { param($Path,$Sid,$Rights) } # Unprivileged temp smoke cannot SetOwner(Administrators).
        function Assert-SpikeSealed { param($Path,$ControllerSid) } # Unprivileged temp inherits user Modify ACE.
      }
      $manifest = @{ root = $root; childRoot = $childRoot; sid = '' }
      $t0 = [Diagnostics.Stopwatch]::StartNew()
      $rust = Install-SpikeRust $manifest $repoRoot $commit
      $provisionSeconds = [math]::Round($t0.Elapsed.TotalSeconds, 2)

      # Lifetime regression: throwing TextWriter during real Cargo streaming must leave zero live owned Cargo/rustc processes
      if (!('SpikeThrowingTextWriter' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
public sealed class SpikeThrowingTextWriter : TextWriter {
  private readonly int _limit;
  private int _count;
  public SpikeThrowingTextWriter(int limit) { _limit = limit; }
  public override Encoding Encoding => new UTF8Encoding(false);
  public override void WriteLine(string value) {
    if (++_count >= _limit) throw new IOException("Simulated stdout failure at line " + _count);
  }
  public override void Write(char value) {}
}
'@
      }
      $leakTarget = Join-Path $childRoot 'target-leak'
      $null = New-Item -ItemType Directory -Path $leakTarget
      $leakRust = $rust.Clone(); $leakRust.target = $leakTarget
      $escapedRun = [regex]::Escape($scratch.Name)
      $prevOut = [Console]::Out
      $throwingWriter = [SpikeThrowingTextWriter]::new(15)
      $stdoutFailure = ''
      $leaked = @()
      try {
        [Console]::SetOut($throwingWriter)
        try { $null = Invoke-SpikeRustBuild $leakRust } catch { $stdoutFailure = $_.Exception.Message }
      } finally {
        [Console]::SetOut($prevOut)
        $throwingWriter.Dispose()
        $leaked = @(Get-CimInstance Win32_Process | Where-Object {
          $_.ProcessId -ne $PID -and (
            ($_.ExecutablePath -and $_.ExecutablePath -match $escapedRun) -or
            ($_.CommandLine -and $_.CommandLine -match $escapedRun)
          )
        })
        foreach ($orphan in $leaked) {
          $procObj = Get-Process -Id $orphan.ProcessId -ErrorAction SilentlyContinue
          if ($procObj -and !$procObj.HasExited) {
            $procObj.Kill($true)
            $null = $procObj.WaitForExit(5000)
          }
        }
      }
      if ($stdoutFailure -notmatch 'Simulated stdout failure at line 15') {
        throw "Expected simulated stdout failure, got: $stdoutFailure"
      }
      if ($leaked.Count) {
        $summary = ($leaked | ForEach-Object { "$($_.Name)($($_.ProcessId))" }) -join ','
        throw "Owned Cargo process tree leaked $($leaked.Count) live process(es) after exception: $summary"
      }
      if ($Focus -ceq 'RustLifetime') {
        Write-Output "PASS RustLifetime provision=${provisionSeconds}s leaked=0 aclMocked=$(!$isAdmin)"
      } else {
        $smokeEnvKeys = @('RUSTUP_HOME','RUSTUP_TOOLCHAIN','RUSTFLAGS','CARGO_ENCODED_RUSTFLAGS','CARGO_BUILD_TARGET_DIR','RUSTC')
        $savedSmokeEnv = @{}
        foreach ($sk in $smokeEnvKeys) {
          if (Test-Path -LiteralPath "Env:$sk") { $savedSmokeEnv[$sk] = (Get-Item -LiteralPath "Env:$sk").Value }
          Remove-Item -LiteralPath "Env:$sk" -ErrorAction SilentlyContinue
        }
        Set-Item -LiteralPath 'Env:RUSTFLAGS' -Value ''
        Set-Item -LiteralPath 'Env:RUSTUP_TOOLCHAIN' -Value 'sentinel-toolchain'
        $t1 = [Diagnostics.Stopwatch]::StartNew()
        $prevOut = [Console]::Out
        $writer = [IO.StreamWriter]::new($rust.buildLog, $false, [Text.UTF8Encoding]::new($false))
        try {
          [Console]::SetOut($writer)
          $buildResult = Invoke-SpikeRustBuild $rust
          if ((Test-Path -LiteralPath 'Env:RUSTUP_HOME') -or (Test-Path -LiteralPath 'Env:CARGO_ENCODED_RUSTFLAGS') -or
              (Test-Path -LiteralPath 'Env:CARGO_BUILD_TARGET_DIR') -or (Test-Path -LiteralPath 'Env:RUSTC') -or
              !(Test-Path -LiteralPath 'Env:RUSTFLAGS') -or (Get-Item -LiteralPath 'Env:RUSTFLAGS').Value -cne '' -or
              (Get-Item -LiteralPath 'Env:RUSTUP_TOOLCHAIN').Value -cne 'sentinel-toolchain') {
            throw 'Invoke-SpikeRustBuild failed to preserve absent/empty/non-empty environment variables after success'
          }
        } finally {
          [Console]::SetOut($prevOut)
          $writer.Dispose()
          foreach ($sk in $smokeEnvKeys) {
            if ($savedSmokeEnv.ContainsKey($sk)) { Set-Item -LiteralPath "Env:$sk" -Value $savedSmokeEnv[$sk] }
            else { Remove-Item -LiteralPath "Env:$sk" -ErrorAction SilentlyContinue }
          }
        }
        $compileSeconds = [math]::Round($t1.Elapsed.TotalSeconds, 2)

        $t2 = [Diagnostics.Stopwatch]::StartNew()
        $proof = Read-SpikeRustProof $rust $buildResult
        $verifySeconds = [math]::Round($t2.Elapsed.TotalSeconds, 2)

        $exePath = Join-Path $rust.target ($proof.executable.Replace('/', '\'))
        $actualSha = (Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($proof.exitCode -ne 0 -or $proof.targetFilesBefore -ne 0 -or $proof.sha256 -cne $actualSha -or
            $proof.rustVersion -cne $rust.rustVersion -or $proof.cargoVersion -cne $rust.cargoVersion) {
          throw 'RustNativeSmoke proof verification failed'
        }
        Write-Output "PASS RustNativeSmoke provision=${provisionSeconds}s coldBuild=${compileSeconds}s verify=${verifySeconds}s exe=$($proof.executable) sha256=$($proof.sha256) msvc=$($rust.msvcVersion) sdk=$($rust.sdkVersion) aclMocked=$(!$isAdmin)"
      }
    } finally {
      if ($hasCargoHome) { Set-Item -LiteralPath 'Env:CARGO_HOME' -Value $savedCargoHome }
      else { Remove-Item -LiteralPath 'Env:CARGO_HOME' -ErrorAction SilentlyContinue }
      foreach ($f in Get-ChildItem -LiteralPath $scratch.FullName -Recurse -File -Force -ErrorAction SilentlyContinue) {
        if ($f.IsReadOnly) { $f.IsReadOnly = $false }
      }
      $scratch.Delete($true)
    }
  }
  return
}
& {
  $scratch = [IO.Directory]::CreateTempSubdirectory('t00-rust-provision-')
  $savedEnv = @{}
  $trackedEnv = @('RUSTUP_HOME','ProgramFiles(x86)','GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_PREFIX')
  foreach ($k in $trackedEnv) {
    if (Test-Path -LiteralPath "Env:$k") { $savedEnv[$k] = (Get-Item -LiteralPath "Env:$k").Value }
  }
  $junctions = [Collections.Generic.List[string]]::new()
  try {
    $repo = Join-Path $scratch.FullName 'repo'
    $otherRepo = Join-Path $scratch.FullName 'other-repo'
    $null = New-Item -ItemType Directory -Path "$repo\bridge\rust\tests\support","$repo\tests\fixtures",$otherRepo
    '[package]' | Set-Content -LiteralPath "$repo\bridge\rust\Cargo.toml"
    'version = 3' | Set-Content -LiteralPath "$repo\bridge\rust\Cargo.lock"
    'fn main() { /* committed */ }' | Set-Content -LiteralPath "$repo\bridge\rust\tests\support\contract_server.rs"
    '{}' | Set-Content -LiteralPath "$repo\tests\fixtures\adapter-parity.json"
    'channel = "1.100.0"' | Set-Content -LiteralPath "$repo\rust-toolchain.toml"
    'other' | Set-Content -LiteralPath "$otherRepo\marker.txt"

    Invoke-SpikeWithoutGitSelectors {
      foreach ($r in @($repo,$otherRepo)) {
        & git -C $r init --quiet
        & git -C $r config user.email 'test@example.invalid'
        & git -C $r config user.name 'Test'
        & git -C $r add .
        & git -C $r commit --quiet --no-gpg-sign -m 'init'
      }
    }
    $commitA = (Invoke-SpikeCleanGit $repo @('rev-parse','HEAD') | Out-String).Trim()
    $commitB = (Invoke-SpikeCleanGit $otherRepo @('rev-parse','HEAD') | Out-String).Trim()

    # Dirty working tree & untracked file in source must NOT leak into staged source
    'fn main() { /* dirty-uncommitted */ }' | Set-Content -LiteralPath "$repo\bridge\rust\tests\support\contract_server.rs"
    'fn secret() {}' | Set-Content -LiteralPath "$repo\bridge\rust\untracked.rs"

    $root = Join-Path $scratch.FullName 'ctrl'
    $childRoot = Join-Path $root 'child'
    $null = New-Item -ItemType Directory -Path $root,$childRoot
    $manifest = @{ root = $root; childRoot = $childRoot; sid = 'S-1-5-21-1-2-3-1001' }

    # Reject wrong commit
    Assert-Throws { Install-SpikeRust $manifest $repo $commitB } 'wrong commit'

    # Reject preexisting target (empty dir, non-empty dir, file, junction)
    $targetPath = Join-Path $childRoot 'target'
    $null = New-Item -ItemType Directory -Path $targetPath
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'preexisting empty target'
    'stale' | Set-Content -LiteralPath "$targetPath\stale.txt"
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'preexisting non-empty target'
    Remove-Item -LiteralPath $targetPath -Recurse -Force
    'file' | Set-Content -LiteralPath $targetPath
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'preexisting file target'
    Remove-Item -LiteralPath $targetPath -Force
    $jTargetReal = Join-Path $scratch.FullName 'j-real-target'
    $null = New-Item -ItemType Directory -Path $jTargetReal
    $null = New-Item -ItemType Junction -Path $targetPath -Target $jTargetReal
    $junctions.Add($targetPath)
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'junction preexisting target'
    [IO.Directory]::Delete($targetPath, $false)
    $null = $junctions.Remove($targetPath)

    # Inherited GIT_* selectors ignored and preserved on error & success
    Set-Item -LiteralPath 'Env:GIT_DIR' -Value "$otherRepo\.git"
    Set-Item -LiteralPath 'Env:GIT_WORK_TREE' -Value $otherRepo
    Set-Item -LiteralPath 'Env:GIT_INDEX_FILE' -Value "$otherRepo\.git\index"
    Set-Item -LiteralPath 'Env:GIT_PREFIX' -Value 'nested/'
    Assert-Throws { Install-SpikeRust $manifest $repo $commitB } 'inherited GIT_* cannot spoof commit'
    if ($env:GIT_DIR -cne "$otherRepo\.git" -or $env:GIT_WORK_TREE -cne $otherRepo -or $env:GIT_INDEX_FILE -cne "$otherRepo\.git\index" -or $env:GIT_PREFIX -cne 'nested/') {
      throw 'Install-SpikeRust failed to restore inherited GIT_* selectors after rejection'
    }

    # Missing toolchain & missing vswhere fail closed
    $emptyRustup = Join-Path $scratch.FullName 'empty-rustup'
    $null = New-Item -ItemType Directory -Path $emptyRustup
    Set-Item -LiteralPath 'Env:RUSTUP_HOME' -Value $emptyRustup
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'missing 1.100.0 toolchain'
    if ($savedEnv.ContainsKey('RUSTUP_HOME')) { Set-Item -LiteralPath 'Env:RUSTUP_HOME' -Value $savedEnv['RUSTUP_HOME'] }
    else { Remove-Item -LiteralPath 'Env:RUSTUP_HOME' -ErrorAction SilentlyContinue }

    $emptyProgFiles = Join-Path $scratch.FullName 'empty-pf86'
    $null = New-Item -ItemType Directory -Path $emptyProgFiles
    Set-Item -LiteralPath 'Env:ProgramFiles(x86)' -Value $emptyProgFiles
    Assert-Throws { Install-SpikeRust $manifest $repo $commitA } 'missing vswhere'
    if ($savedEnv.ContainsKey('ProgramFiles(x86)')) { Set-Item -LiteralPath 'Env:ProgramFiles(x86)' -Value $savedEnv['ProgramFiles(x86)'] }
    else { Remove-Item -LiteralPath 'Env:ProgramFiles(x86)' -ErrorAction SilentlyContinue }

    # Resolve-SpikeMsvcAndSdk negative checks (missing MSVC, missing link.exe, missing SDK, reparse points)
    $fakeVs = Join-Path $scratch.FullName 'fake-vs'
    $fakeSdk = Join-Path $scratch.FullName 'fake-sdk'
    $null = New-Item -ItemType Directory -Path $fakeVs,$fakeSdk
    Assert-Throws { Resolve-SpikeMsvcAndSdk $fakeVs $fakeSdk } 'missing VC\Tools\MSVC'
    $fakeVcBin = Join-Path $fakeVs 'VC\Tools\MSVC\14.44.35207\bin\Hostx64\x64'
    $null = New-Item -ItemType Directory -Path $fakeVcBin,"$fakeVs\VC\Tools\MSVC\14.44.35207\include","$fakeVs\VC\Tools\MSVC\14.44.35207\lib\x64"
    Assert-Throws { Resolve-SpikeMsvcAndSdk $fakeVs $fakeSdk } 'missing MSVC link.exe'
    'link' | Set-Content -LiteralPath "$fakeVcBin\link.exe"
    Assert-Throws { Resolve-SpikeMsvcAndSdk $fakeVs $fakeSdk } 'missing Windows SDK Lib'
    $null = New-Item -ItemType Directory -Path "$fakeSdk\Lib\10.0.26100.0\ucrt\x64","$fakeSdk\Lib\10.0.26100.0\um\x64","$fakeSdk\Include\10.0.26100.0\ucrt","$fakeSdk\Include\10.0.26100.0\shared","$fakeSdk\Include\10.0.26100.0\um"
    Assert-Throws { Resolve-SpikeMsvcAndSdk $fakeVs $fakeSdk } 'missing Windows SDK kernel32.lib'
    'lib' | Set-Content -LiteralPath "$fakeSdk\Lib\10.0.26100.0\um\x64\kernel32.lib"
    $jSdk = Join-Path $scratch.FullName 'j-sdk'
    $null = New-Item -ItemType Junction -Path $jSdk -Target $fakeSdk
    $junctions.Add($jSdk)
    Assert-Throws { Resolve-SpikeMsvcAndSdk $fakeVs $jSdk } 'junction Windows SDK root'

    # Positive Install-SpikeRust provisioning & metadata check (scoped fast toolchain/vendor mocks; real git archive + config.toml + read-only + Get-SpikeTreeSeal)
    & {
      $mockState = @{ acl = [Collections.Generic.List[string]]::new(); sealed = [Collections.Generic.List[string]]::new() }
      function Set-SpikeAcl([string]$Path, [string]$Sid, [string]$Rights = 'ReadAndExecute') { $mockState.acl.Add("${Path}:${Sid}:$Rights") }
      function Assert-SpikeSealed([string]$Path, [string]$ControllerSid) { $mockState.sealed.Add($Path) }
      function Resolve-SpikeRustToolchainSource { @{ root = "$scratch\fake-tc-src"; rustVersion = 'rustc 1.100.0 (0ef1bc386 2026-11-09)'; cargoVersion = 'cargo 1.100.0 (3acc79c0c 2026-11-05)' } }
      function Resolve-SpikeMsvcAndSdk { @{ msvcVersion = '14.44.35207'; sdkVersion = '10.0.26100.0'; vcBin = $fakeVcBin; linker = "$fakeVcBin\link.exe"; linkerSha256 = 'e' * 64; include = "$fakeVs\VC\Tools\MSVC\14.44.35207\include"; lib = "$fakeVs\VC\Tools\MSVC\14.44.35207\lib\x64" } }
      function mockCargoVendor {
        param($Cmd,$Flag1,$Flag2,$Flag3,$ManifestPath,$VendorOut)
        if ($script:vendorShouldFail) { $global:LASTEXITCODE = 1; return }
        $null = New-Item -ItemType Directory -Path "$VendorOut\hidapi"
        '[package]' | Set-Content -LiteralPath "$VendorOut\hidapi\Cargo.toml"
        $global:LASTEXITCODE = 0
      }
      function Copy-SpikeRustToolchain([string]$SourceRoot, [string]$DestRoot) {
        $null = New-Item -ItemType Directory -Path "$DestRoot\bin"
        'rustc' | Set-Content -LiteralPath "$DestRoot\bin\rustc.exe"
        @{ root = $DestRoot; rustc = "$DestRoot\bin\rustc.exe"; cargo = 'mockCargoVendor'; files = 1; sha256 = 'd' * 64 }
      }
      $rustMeta = Install-SpikeRust $manifest $repo $commitA
      if ($env:GIT_DIR -cne "$otherRepo\.git" -or $env:GIT_WORK_TREE -cne $otherRepo -or $env:GIT_INDEX_FILE -cne "$otherRepo\.git\index" -or $env:GIT_PREFIX -cne 'nested/') {
        throw 'Install-SpikeRust failed to restore inherited GIT_* selectors after success'
      }
      if ($rustMeta.commit -cne $commitA -or $rustMeta.target -cne $targetPath -or $rustMeta.buildLog -cne "$root\Child-before.log") {
        throw 'Install-SpikeRust metadata paths or commit mismatch'
      }
      if (@(Get-ChildItem -LiteralPath $rustMeta.target -Force).Count -ne 0) { throw 'Install-SpikeRust target was not empty' }
      if ((Get-Content -LiteralPath $rustMeta.srcPath -Raw) -match 'dirty-uncommitted' -or (Test-Path -LiteralPath "$($rustMeta.source)\bridge\rust\untracked.rs")) {
        throw 'Install-SpikeRust staged dirty or untracked source files'
      }
      $cfg = Get-Content -LiteralPath "$($rustMeta.cargoHome)\config.toml" -Raw
      if ($cfg -notmatch 'replace-with = "vendored-sources"' -or $cfg -notmatch 'offline = true' -or !(Test-Path -LiteralPath "$($rustMeta.cargoHome)\.package-cache")) {
        throw 'Install-SpikeRust did not configure offline vendored CARGO_HOME'
      }
      foreach ($f in Get-ChildItem -LiteralPath $rustMeta.cargoHome -Recurse -File -Force) {
        if (!$f.IsReadOnly) { throw "Vendored cargo-home file is not ReadOnly: $($f.Name)" }
      }
      if ($mockState.acl -notcontains "$root\rust`:$($manifest.sid)`:ReadAndExecute" -or $mockState.acl -notcontains "$targetPath`:$($manifest.sid)`:Modify") {
        throw 'Install-SpikeRust did not apply expected ACLs'
      }

      # Explicit Install-SpikeRust vendor env preservation (absent/empty/non-empty on success & exception)
      $vKeys = @('CARGO_HOME','RUSTC','PATH')
      $vSaved = @{}
      foreach ($vk in $vKeys) { if (Test-Path -LiteralPath "Env:$vk") { $vSaved[$vk] = (Get-Item -LiteralPath "Env:$vk").Value } }
      try {
        Remove-Item -LiteralPath 'Env:RUSTC' -ErrorAction SilentlyContinue
        Set-Item -LiteralPath 'Env:CARGO_HOME' -Value ''
        $root2 = Join-Path $scratch.FullName 'ctrl2'; $child2 = Join-Path $root2 'child'
        $null = New-Item -ItemType Directory -Path $root2,$child2
        $script:vendorShouldFail = $false
        $null = Install-SpikeRust @{ root = $root2; childRoot = $child2; sid = $manifest.sid } $repo $commitA
        if ((Test-Path -LiteralPath 'Env:RUSTC') -or !(Test-Path -LiteralPath 'Env:CARGO_HOME') -or (Get-Item -LiteralPath 'Env:CARGO_HOME').Value -cne '') {
          throw 'Install-SpikeRust vendor env did not preserve absent/empty values on success'
        }
        Set-Item -LiteralPath 'Env:RUSTC' -Value 'orig-rustc'
        Set-Item -LiteralPath 'Env:CARGO_HOME' -Value (Join-Path ([Environment]::GetEnvironmentVariable('USERPROFILE')) '.cargo')
        $root3 = Join-Path $scratch.FullName 'ctrl3'; $child3 = Join-Path $root3 'child'
        $null = New-Item -ItemType Directory -Path $root3,$child3
        $script:vendorShouldFail = $true
        Assert-Throws { Install-SpikeRust @{ root = $root3; childRoot = $child3; sid = $manifest.sid } $repo $commitA } 'Install-SpikeRust vendor failure'
        if ((Get-Item -LiteralPath 'Env:RUSTC').Value -cne 'orig-rustc' -or (Get-Item -LiteralPath 'Env:CARGO_HOME').Value -cne (Join-Path ([Environment]::GetEnvironmentVariable('USERPROFILE')) '.cargo')) {
          throw 'Install-SpikeRust vendor env did not restore values on exception'
        }
      } finally {
        Remove-Variable -Name vendorShouldFail -Scope Script -ErrorAction SilentlyContinue
        foreach ($vk in $vKeys) {
          if ($vSaved.ContainsKey($vk)) { Set-Item -LiteralPath "Env:$vk" -Value $vSaved[$vk] }
          else { Remove-Item -LiteralPath "Env:$vk" -ErrorAction SilentlyContinue }
        }
      }
    }
  } finally {
    foreach ($k in $trackedEnv) {
      if ($savedEnv.ContainsKey($k)) { Set-Item -LiteralPath "Env:$k" -Value $savedEnv[$k] }
      else { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    }
    foreach ($j in $junctions) { if (Test-Path -LiteralPath $j) { [IO.Directory]::Delete($j, $false) } }
    foreach ($f in Get-ChildItem -LiteralPath $scratch.FullName -Recurse -File -Force -ErrorAction SilentlyContinue) {
      if ($f.IsReadOnly) { $f.IsReadOnly = $false }
    }
    $scratch.Delete($true)
  }
}
& {
  # Explicit env-var preservation regressions for Invoke-SpikeWithoutGitSelectors and Invoke-SpikeRustBuild
  $scratch = [IO.Directory]::CreateTempSubdirectory('t00-rust-env-')
  $allKeys = @('GIT_DIR','RUSTC','CARGO_HOME','CARGO_TARGET_DIR','INCLUDE','LIB','PATH','RUSTUP_HOME','RUSTUP_TOOLCHAIN','RUSTFLAGS','CARGO_ENCODED_RUSTFLAGS','CARGO_BUILD_TARGET_DIR')
  $savedAll = @{}
  foreach ($k in $allKeys) { if (Test-Path -LiteralPath "Env:$k") { $savedAll[$k] = (Get-Item -LiteralPath "Env:$k").Value } }
  try {
    # Invoke-SpikeWithoutGitSelectors: absent, empty '', and non-empty across normal return & exception
    Remove-Item -LiteralPath 'Env:GIT_DIR' -ErrorAction SilentlyContinue
    $null = Invoke-SpikeWithoutGitSelectors { if (Test-Path -LiteralPath 'Env:GIT_DIR') { throw 'GIT_DIR leaked into action' } }
    if (Test-Path -LiteralPath 'Env:GIT_DIR') { throw 'Invoke-SpikeWithoutGitSelectors created empty GIT_DIR on normal return' }
    Assert-Throws { Invoke-SpikeWithoutGitSelectors { throw 'boom' } } 'selector helper normal throw'
    if (Test-Path -LiteralPath 'Env:GIT_DIR') { throw 'Invoke-SpikeWithoutGitSelectors created empty GIT_DIR on exception' }

    Set-Item -LiteralPath 'Env:GIT_DIR' -Value ''
    $null = Invoke-SpikeWithoutGitSelectors { if (Test-Path -LiteralPath 'Env:GIT_DIR') { throw 'empty GIT_DIR was not cleared inside action' } }
    if (!(Test-Path -LiteralPath 'Env:GIT_DIR') -or (Get-Item -LiteralPath 'Env:GIT_DIR').Value -cne '') { throw 'Invoke-SpikeWithoutGitSelectors dropped present empty GIT_DIR on return' }
    Assert-Throws { Invoke-SpikeWithoutGitSelectors { throw 'boom' } } 'selector helper empty throw'
    if (!(Test-Path -LiteralPath 'Env:GIT_DIR') -or (Get-Item -LiteralPath 'Env:GIT_DIR').Value -cne '') { throw 'Invoke-SpikeWithoutGitSelectors dropped present empty GIT_DIR on exception' }

    Set-Item -LiteralPath 'Env:GIT_DIR' -Value 'orig-git-dir'
    $null = Invoke-SpikeWithoutGitSelectors { if (Test-Path -LiteralPath 'Env:GIT_DIR') { throw 'non-empty GIT_DIR was not cleared inside action' } }
    if ((Get-Item -LiteralPath 'Env:GIT_DIR').Value -cne 'orig-git-dir') { throw 'Invoke-SpikeWithoutGitSelectors lost GIT_DIR on return' }
    Assert-Throws { Invoke-SpikeWithoutGitSelectors { throw 'boom' } } 'selector helper non-empty throw'
    if ((Get-Item -LiteralPath 'Env:GIT_DIR').Value -cne 'orig-git-dir') { throw 'Invoke-SpikeWithoutGitSelectors lost GIT_DIR on exception' }

    # Invoke-SpikeRustBuild env restoration on exception (absent, empty '', and non-empty)
    $src = Join-Path $scratch.FullName 'src'
    $tgt = Join-Path $scratch.FullName 'tgt'
    $ch = Join-Path $scratch.FullName 'cargo-home'
    $tcBin = Join-Path $scratch.FullName 'tc\bin'
    $vcBin = Join-Path $scratch.FullName 'vc'
    $null = New-Item -ItemType Directory -Path $src,$tgt,$ch,$tcBin,$vcBin
    $badRustc = Join-Path $tcBin 'rustc.exe'
    $badCargo = Join-Path $tcBin 'cargo.exe'
    'not-pe' | Set-Content -LiteralPath $badRustc,$badCargo
    $badBuildRust = @{ source = $src; target = $tgt; rustc = $badRustc; cargo = $badCargo; cargoHome = $ch; vcBin = $vcBin; include = 'C:\inc'; lib = 'C:\lib' }

    $nonPathKeys = @('RUSTC','CARGO_HOME','CARGO_TARGET_DIR','INCLUDE','LIB','RUSTUP_HOME','RUSTUP_TOOLCHAIN','RUSTFLAGS','CARGO_ENCODED_RUSTFLAGS','CARGO_BUILD_TARGET_DIR')
    foreach ($k in $nonPathKeys) { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    $origPath = (Get-Item -LiteralPath 'Env:PATH').Value
    Assert-Throws { Invoke-SpikeRustBuild $badBuildRust } 'Invoke-SpikeRustBuild absent env failure'
    foreach ($k in $nonPathKeys) {
      if (Test-Path -LiteralPath "Env:$k") { throw "Invoke-SpikeRustBuild created empty $k when originally absent" }
    }
    if ((Get-Item -LiteralPath 'Env:PATH').Value -cne $origPath) { throw 'Invoke-SpikeRustBuild failed to restore PATH' }

    Set-Item -LiteralPath 'Env:RUSTUP_HOME' -Value ''
    Set-Item -LiteralPath 'Env:RUSTFLAGS' -Value ''
    Set-Item -LiteralPath 'Env:RUSTC' -Value ''
    Set-Item -LiteralPath 'Env:RUSTUP_TOOLCHAIN' -Value 'orig-tc'
    Set-Item -LiteralPath 'Env:CARGO_ENCODED_RUSTFLAGS' -Value 'orig-enc'
    Set-Item -LiteralPath 'Env:CARGO_BUILD_TARGET_DIR' -Value 'orig-dir'
    Set-Item -LiteralPath 'Env:CARGO_HOME' -Value 'orig-cargo'
    Assert-Throws { Invoke-SpikeRustBuild $badBuildRust } 'Invoke-SpikeRustBuild present empty/non-empty env failure'
    foreach ($ek in @('RUSTUP_HOME','RUSTFLAGS','RUSTC')) {
      if (!(Test-Path -LiteralPath "Env:$ek") -or (Get-Item -LiteralPath "Env:$ek").Value -cne '') { throw "Invoke-SpikeRustBuild dropped empty $ek on exception" }
    }
    if ((Get-Item -LiteralPath 'Env:RUSTUP_TOOLCHAIN').Value -cne 'orig-tc' -or
        (Get-Item -LiteralPath 'Env:CARGO_ENCODED_RUSTFLAGS').Value -cne 'orig-enc' -or
        (Get-Item -LiteralPath 'Env:CARGO_BUILD_TARGET_DIR').Value -cne 'orig-dir' -or
        (Get-Item -LiteralPath 'Env:CARGO_HOME').Value -cne 'orig-cargo') {
      throw 'Invoke-SpikeRustBuild failed to restore non-empty env vars on exception'
    }
    foreach ($ak in @('CARGO_TARGET_DIR','INCLUDE','LIB')) {
      if (Test-Path -LiteralPath "Env:$ak") { throw "Invoke-SpikeRustBuild leaked absent $ak on exception" }
    }
  } finally {
    foreach ($k in $allKeys) {
      if ($savedAll.ContainsKey($k)) { Set-Item -LiteralPath "Env:$k" -Value $savedAll[$k] }
      else { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    }
    $scratch.Delete($true)
  }
}
& {
  $scratch = [IO.Directory]::CreateTempSubdirectory('t00-browser-seal-')
  $downloadHost = $env:PLAYWRIGHT_DOWNLOAD_HOST
  try {
    $env:PLAYWRIGHT_DOWNLOAD_HOST = 'fixture-download-host'
    $fixtureSource = Join-Path $scratch.FullName 'source'
    New-Item -ItemType Directory -Path "$fixtureSource\scripts","$fixtureSource\node_modules\playwright","$fixtureSource\node_modules\playwright-core" | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../package-lock.json') -Destination "$fixtureSource\package-lock.json"
    'fixture' | Set-Content -LiteralPath "$fixtureSource\scripts\ci-browser-probe.mjs"
    'fixture cli' | Set-Content -LiteralPath "$fixtureSource\node_modules\playwright\cli.js"
    '{"version":"1.64.1"}' | Set-Content -LiteralPath "$fixtureSource\node_modules\playwright\package.json","$fixtureSource\node_modules\playwright-core\package.json"
    '{"browsers":[{"name":"chromium-headless-shell","revision":"1248","browserVersion":"156.0.8078.4"}]}' | Set-Content -LiteralPath "$fixtureSource\node_modules\playwright-core\browsers.json"
    $sealed = [Collections.Generic.List[string]]::new()
    function Assert-SpikeSealed($Path) { $sealed.Add($Path) }
    function installFixture {
      $cache = $env:PLAYWRIGHT_BROWSERS_PATH
      $cli = Join-Path (Split-Path -Parent $cache) 'node_modules\playwright\cli.js'
      if ($env:PLAYWRIGHT_DOWNLOAD_HOST -or $sealed -notcontains $cli -or $args.Count -ne 4 -or $args[0] -cne $cli -or ($args[1..3] -join ' ') -cne 'install --only-shell chromium') { throw 'Unexpected shell installer invocation or environment' }
      $shell = "$cache\chromium_headless_shell-1248"
      New-Item -ItemType Directory -Path "$shell\chrome-headless-shell-win64","$cache\.links" | Out-Null
      'fixture shell' | Set-Content -LiteralPath "$shell\chrome-headless-shell-win64\chrome-headless-shell.exe"
      '' | Set-Content -LiteralPath "$shell\INSTALLATION_COMPLETE"
      $cli | Set-Content -LiteralPath "$cache\.links\$([IO.Path]::GetFileName((Split-Path -Parent $cache)))"
      $global:LASTEXITCODE = 0
    }
    $first = New-Item -ItemType Directory -Path (Join-Path $scratch.FullName 'first')
    $second = New-Item -ItemType Directory -Path (Join-Path $scratch.FullName 'second')
    $before = Install-SpikeBrowser $first.FullName 'installFixture' $fixtureSource
    $after = Install-SpikeBrowser $second.FullName 'installFixture' $fixtureSource
    if ($before.cacheSha256 -cne $after.cacheSha256 -or $before.cacheFiles -ne 2) { throw 'Chromium cache seal depends on absolute paths in registry link metadata' }
    if ($before.packageSha256 -cne $after.packageSha256 -or $before.packageFiles -ne 4 -or $before.lockSha256 -cne (Get-FileHash -LiteralPath "$fixtureSource\package-lock.json").Hash.ToLowerInvariant()) { throw 'Chromium package or lock evidence is incomplete' }
    if ($sealed -notcontains "$($first.FullName)\playwright-cache\.links\first" -or $env:PLAYWRIGHT_DOWNLOAD_HOST -cne 'fixture-download-host') { throw 'Chromium registry metadata ACL or installer environment restoration was skipped' }
  } finally {
    $env:PLAYWRIGHT_DOWNLOAD_HOST = $downloadHost
    $scratch.Delete($true)
  }
}
$script:bindingFailure = ''; $script:bindingQueries = 0
function Get-NetAdapter {
  param([switch]$IncludeHidden)
  foreach ($row in @(@('Ethernet','Hosted Ethernet',4), @('Ethernet (Kernel Debugger)','Kernel Debugger',5), @('Hidden Without Bindings','Empty Binding Adapter',6))) {
    if ($IncludeHidden -or $row[2] -eq 4) { [pscustomobject]@{ Name = $row[0]; InterfaceDescription = $row[1]; InterfaceGuid = [guid]("00000000-0000-0000-0000-00000000000" + ($row[2] - 3)); PnPDeviceID = "device-$($row[2])"; ifIndex = $row[2]; AdminStatus = 'Up'; Status = 'Disconnected' } }
  }
}
function Get-NetAdapterBinding {
  param($Name,[switch]$IncludeHidden,[switch]$AllBindings,$ErrorAction)
  $script:bindingQueries++
  if ($script:bindingFailure -eq 'provider') { throw 'Simulated binding provider failure' }
  if ($Name -and $Name -ne 'Ethernet' -and !$IncludeHidden) { throw "No MSFT_NetAdapterBindingSettingData found for hidden adapter '$Name'" }
  $rows = @([pscustomobject]@{ Name = 'Ethernet'; InterfaceDescription = 'Hosted Ethernet'; ComponentID = 'ms_tcpip'; Enabled = $true })
  if ($IncludeHidden) { $rows += [pscustomobject]@{ Name = 'Ethernet (Kernel Debugger)'; InterfaceDescription = 'Kernel Debugger'; ComponentID = 'ms_tcpip6'; Enabled = $true } }
  if ($script:bindingFailure -eq 'unaccounted') { $rows += [pscustomobject]@{ Name = 'Unexpected Tunnel'; InterfaceDescription = 'Unknown'; ComponentID = 'ms_tcpip'; Enabled = $true } }
  $rows | Where-Object { !$Name -or $_.Name -like $Name }
}
function Get-NetIPInterface { foreach ($index in @(1,4,5,6)) { [pscustomobject]@{ InterfaceIndex = $index } } }
function Get-NetRoute { [pscustomobject]@{ InterfaceIndex = 4 } }
function Get-NetIPAddress { param($InterfaceIndex) foreach ($address in @('127.0.0.1','::1')) { [pscustomobject]@{ IPAddress = $address } } }
$hiddenInventory = Get-SpikeInventory
if ($hiddenInventory.adapters.Count -ne 3 -or $hiddenInventory.adapters[1].bindings[0].ComponentID -ne 'ms_tcpip6' -or $hiddenInventory.adapters[2].bindings.Count -ne 0 -or $hiddenInventory.adapters[2].admin -ne 'Up' -or $script:bindingQueries -ne 1) { throw 'Hidden adapter bindings or exact empty binding evidence was lost' }
$script:bindingFailure = 'provider'
Assert-Throws { Get-SpikeInventory } 'binding provider failure cannot become empty binding evidence'
$script:bindingFailure = 'unaccounted'
Assert-Throws { Get-SpikeInventory } 'binding for an unaccounted external interface'
Remove-Item Function:\Get-NetAdapter,Function:\Get-NetAdapterBinding,Function:\Get-NetIPInterface,Function:\Get-NetRoute,Function:\Get-NetIPAddress
function Start-Process {
  param($FilePath,$ArgumentList,$WorkingDirectory,$WindowStyle,[switch]$PassThru,$RedirectStandardOutput,$RedirectStandardError,$Credential,[switch]$LoadUserProfile,$Environment)
  $script:launch = $PSBoundParameters
}
$launchManifest = @{ root = 'C:\Program Files\T00-sealed'; childRoot = 'C:\Program Files\T00-sealed\child'; pwsh = 'C:\Program Files\T00-sealed\powershell\pwsh.exe'; node = 'C:\Program Files\T00-sealed\node.exe'; script = 'C:\Program Files\T00-sealed\controller.ps1' }
$mockCredential = [pscredential]::new('mock-only-user', [Security.SecureString]::new())
foreach ($launchStage in @('before','during','after')) {
  $null = Start-SpikeMode $launchManifest 'Child' $mockCredential $launchStage
  if ($script:launch.RedirectStandardOutput -cne "$($launchManifest.root)\Child-$launchStage.log" -or $script:launch.RedirectStandardError -cne "$($launchManifest.root)\Child-$launchStage.stderr") { throw 'Elevated standard-user launch opened a child-controlled redirection path' }
}
foreach ($launchMode in @('Supervisor','Monitor')) {
  $null = Start-SpikeMode $launchManifest $launchMode $null
  if ($script:launch.RedirectStandardOutput -cne "$($launchManifest.root)\$launchMode-before.log" -or $script:launch.RedirectStandardError -cne "$($launchManifest.root)\$launchMode-before.stderr") { throw 'Elevated controller launch used a writable redirection path' }
}
Remove-Item Function:\Start-Process
function Get-SpikePlatform { @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = 'refs/heads/codex/t00-offline-spike' } }
Assert-SpikeHost (Get-SpikePlatform)
foreach ($field in @('windows','admin','actions','runner','workflow','job','temp','branch')) {
  $context = Get-SpikePlatform
  $context[$field] = if ($context[$field] -is [bool]) { $false } else { '' }
  Assert-Throws { Assert-SpikeHost $context } "host $field"
}
$script:inventory = @(
  [pscustomobject]@{ guid = '00000000-0000-0000-0000-000000000001'; device = 'pci1'; index = 4; admin = 'Up'; status = 'Up' },
  [pscustomobject]@{ guid = '00000000-0000-0000-0000-000000000002'; device = 'pci2'; index = 5; admin = 'Up'; status = 'Disconnected' },
  [pscustomobject]@{ guid = '00000000-0000-0000-0000-000000000003'; device = 'pci3'; index = 6; admin = 'Down'; status = 'Disabled' }
)
for ($i = 0; $i -lt $script:inventory.Count; $i++) {
  $item = $script:inventory[$i]
  $item | Add-Member NoteProperty identityProperties @{ deviceId = "logical-device-$i"; interfaceName = "interface-$i"; netLuid = "100$i"; interfaceIndex = $item.index; interfaceAdminStatus = $(if ($item.admin -eq 'Up') { 1 } else { 2 }); hidden = ($i -eq 2); virtual = ($i -ne 0); hardware = ($i -eq 0) }
  $item | Add-Member NoteProperty bindings @()
}
$manifest = @{ schema = 1; seconds = 15; adapters = $script:inventory; scriptHash = ('a' * 64); mainPid = 100 }
Assert-SpikeManifest $manifest
$logicalManifest = $manifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
$logicalManifest.adapters[1].device = $null; $logicalManifest.adapters[2].device = $null
Assert-SpikeManifest $logicalManifest
foreach ($logicalFailure in @('physical','ambiguous','unknown-hardware','whitespace','empty-pnp','device-id','interface-name','luid-zero','luid-overflow','luid-fraction','guid','index','index-inconsistent','admin-inconsistent','duplicate-guid','duplicate-device','duplicate-interface','duplicate-luid')) {
  $invalidLogical = $logicalManifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
  $target = $invalidLogical.adapters[1]; $properties = $target.identityProperties
  switch ($logicalFailure) {
    'physical' { $properties.hardware = $true }
    'ambiguous' { $properties.virtual = 'true' }
    'unknown-hardware' { $properties.hardware = $null }
    'whitespace' { $target.device = ' ' }
    'empty-pnp' { $target.device = '' }
    'device-id' { $properties.deviceId = $null }
    'interface-name' { $properties.interfaceName = ' ' }
    'luid-zero' { $properties.netLuid = '0' }
    'luid-overflow' { $properties.netLuid = '18446744073709551616' }
    'luid-fraction' { $properties.netLuid = '1.5' }
    'guid' { $target.guid = '' }
    'index' { $target.index = 0 }
    'index-inconsistent' { $properties.interfaceIndex = 99 }
    'admin-inconsistent' { $properties.interfaceAdminStatus = 2 }
    'duplicate-guid' { $target.guid = $invalidLogical.adapters[0].guid }
    'duplicate-device' { $properties.deviceId = $invalidLogical.adapters[0].identityProperties.deviceId }
    'duplicate-interface' { $properties.interfaceName = $invalidLogical.adapters[0].identityProperties.interfaceName }
    'duplicate-luid' { $properties.netLuid = $invalidLogical.adapters[0].identityProperties.netLuid }
  }
  Assert-Throws { Assert-SpikeManifest $invalidLogical } "logical identity: $logicalFailure"
}
$disabledSnapshot = $logicalManifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
foreach ($adapter in $disabledSnapshot.adapters) { $adapter.admin = 'Down'; $adapter.identityProperties.interfaceAdminStatus = 2 }
Assert-SpikeSnapshot $logicalManifest $disabledSnapshot $true
$disabledSnapshot.adapters[2].admin = 'Up'
Assert-Throws { Assert-SpikeSnapshot $logicalManifest $disabledSnapshot $true } 'initially disabled adapter became enabled during isolation'
$manifest = $logicalManifest
$receiptArm = @{ tick = 100; deadline = 100 + 15 * [Diagnostics.Stopwatch]::Frequency; supervisor = @{ id = 41; start = 122 } }
$receiptInventory = $manifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
foreach ($adapter in $receiptInventory.adapters) { $adapter.admin = 'Down'; $adapter.identityProperties.interfaceAdminStatus = 2 }
$receiptInventory.tick = 150; $receiptInventory.interfaces = @(@{ InterfaceIndex = 44 },@{ InterfaceIndex = 5 },@{ InterfaceIndex = 6 }); $receiptInventory.routes = @(@{ InterfaceIndex = 44 })
$receiptInventory.adapters[0].index = 44; $receiptInventory.adapters[0].identityProperties.interfaceIndex = 44
$validCompletion = @{ armTick = 100; deadline = $receiptArm.deadline; supervisor = $receiptArm.supervisor; scriptHash = $manifest.scriptHash; completedTick = 200; inventory = $receiptInventory }
$script:completionReceipt = $validCompletion; $script:testFence = $false; $script:testRelease = $true
function Test-Path { param($LiteralPath) if ($LiteralPath -like '*recovery-fence.json') { return $script:testFence }; if ($LiteralPath -like '*release.json') { if ($script:fenceOnRelease) { $script:testFence = $true }; return $script:testRelease }; $true }
function Read-SpikeJson { param($Path) $script:completionReceipt }
if (!(& $completionImplementation $manifest $receiptArm)) { throw 'Coherent index drift blocked an otherwise complete recovery fence' }
Assert-Throws { Assert-SpikeSnapshot $manifest $receiptInventory $true } 'coherent index drift cannot pass strict disconnected proof'
foreach ($receiptFailure in @('arm','deadline','supervisor','script','late','index','duplicate-index','missing-index','admin','logical','route','bindings')) {
  $script:completionReceipt = $validCompletion | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
  switch ($receiptFailure) {
    'arm' { $script:completionReceipt.armTick++ }
    'deadline' { $script:completionReceipt.deadline++ }
    'supervisor' { $script:completionReceipt.supervisor.start++ }
    'script' { $script:completionReceipt.scriptHash = 'changed' }
    'late' { $script:completionReceipt.completedTick = $receiptArm.deadline }
    'index' { $script:completionReceipt.inventory.adapters[0].identityProperties.interfaceIndex = 45 }
    'duplicate-index' { $script:completionReceipt.inventory.adapters[0].index = 5; $script:completionReceipt.inventory.adapters[0].identityProperties.interfaceIndex = 5 }
    'missing-index' { $script:completionReceipt.inventory.adapters[0].identityProperties.Remove('interfaceIndex') | Out-Null }
    'admin' { $script:completionReceipt.inventory.adapters[0].identityProperties.interfaceAdminStatus = 1 }
    'logical' { $script:completionReceipt.inventory.adapters[0].identityProperties.deviceId = 'changed' }
    'route' { $script:completionReceipt.inventory.routes[0].InterfaceIndex = 999 }
    'bindings' { $script:completionReceipt.inventory.adapters[0].Remove('bindings') | Out-Null }
  }
  if (& $completionImplementation $manifest $receiptArm) { throw "Malformed completion receipt allowed recovery: $receiptFailure" }
}
function Get-SpikeTick { $script:tick }
$script:tick = 100
if (!(Wait-SpikeProbeRelease $manifest $receiptArm)) { throw 'Valid probe release was rejected' }
$script:fenceOnRelease = $true
if (Wait-SpikeProbeRelease $manifest $receiptArm) { throw 'Fence appearing during release observation allowed a probe' }
$script:fenceOnRelease = $false; $script:testFence = $false; $script:tick = $receiptArm.deadline
if (Wait-SpikeProbeRelease $manifest $receiptArm) { throw 'Deadline allowed a late probe release' }
$script:tick = 100; $script:testFence = $true; $script:testRelease = $false
if (Wait-SpikeProbeRelease $manifest $receiptArm) { throw 'Never-released child ignored the recovery fence' }
Remove-Item Function:\Test-Path,Function:\Read-SpikeJson
$unexpectedInventory = $receiptInventory | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
$extra = $unexpectedInventory.adapters[0] | ConvertTo-Json -Depth 6 | ConvertFrom-Json -AsHashtable
$extra.guid = '00000000-0000-0000-0000-000000000009'; $extra.index = 99; $extra.identityProperties.interfaceIndex = 99; $extra.identityProperties.deviceId = 'new-device'; $extra.identityProperties.interfaceName = 'new-interface'; $extra.identityProperties.netLuid = '9999'
$unexpectedInventory.adapters += $extra
Assert-Throws { Assert-SpikeSnapshot $manifest $unexpectedInventory $true $false } 'new interface cannot satisfy the completion fence'
foreach ($invalidField in @('guid','device','index','admin','duplicate')) {
  $invalidManifest = $manifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
  switch ($invalidField) {
    'guid' { $invalidManifest.adapters[0].guid = $null; $expectedIssue = 'guid-missing-or-invalid' }
    'device' { $invalidManifest.adapters[0].device = $null; $expectedIssue = 'pnp-device-missing' }
    'index' { $invalidManifest.adapters[0].index = 0; $expectedIssue = 'interface-index-invalid' }
    'admin' { $invalidManifest.adapters[0].admin = 'Unknown'; $expectedIssue = 'admin-state-unknown' }
    'duplicate' { $invalidManifest.adapters[1].guid = $invalidManifest.adapters[0].guid; $expectedIssue = 'duplicate-guid' }
  }
  $diagnostic = ''
  try { Assert-SpikeManifest $invalidManifest } catch { $diagnostic = $_.Exception.Message }
  if ($diagnostic -notmatch "fields=.*$expectedIssue" -or $diagnostic -notmatch 'row=\d+ category=') { throw "Adapter failure lost its field/category: $invalidField" }
}
$invalidManifest.adapters[0].device = $null; $invalidManifest.adapters[1].device = ''; $invalidManifest.adapters[2].device = ' '
$failureProof = @{ pass = $false; error = 'pnp-device-missing'; beforeInventory = @{ adapters = $invalidManifest.adapters } }
$publicFailure = Protect-SpikeEvidence ($failureProof | ConvertTo-Json -Depth 10) $invalidManifest 'C:\controller'
$publicFailureObject = $publicFailure | ConvertFrom-Json
if ($publicFailureObject.error -ne 'pnp-device-missing' -or $publicFailureObject.beforeInventory.adapters.Count -ne 3 -or $publicFailure -match '00000000-0000-0000-0000-000000000001' -or $publicFailureObject.pass) { throw 'Null/empty identities masked the original failed proof or escaped redaction' }
$opaqueManifest = @{ adapters = @(@{ guid = '00000000-0000-0000-0000-000000000004'; device = 'PCI\opaque-pnp'; identityProperties = @{ deviceId = 'opaque-device'; interfaceName = 'NDIS\opaque-interface'; netLuid = '987654321012345' } }) }
$opaquePublic = Protect-SpikeEvidence ($opaqueManifest | ConvertTo-Json -Depth 6) $opaqueManifest 'C:\controller'
if ($opaquePublic -match 'opaque-|987654321012345' -or ($opaquePublic | ConvertFrom-Json).adapters[0].identityProperties.netLuid -notmatch '^sha256:[a-f0-9]{64}$') { throw 'Additional adapter identifiers escaped public evidence redaction' }
$opaqueManifest.adapters[0].identityProperties.netLuid = '1234'
$collision = @{ tick = 123456; pid = 1234; netLuid = '1234'; error = 'luid=1234 tick=123456' }
$collisionJson = Protect-SpikeEvidence ($collision | ConvertTo-Json) $opaqueManifest 'C:\controller'
$publicCollision = $collisionJson | ConvertFrom-Json -AsHashtable
if ($publicCollision.tick -is [string] -or $publicCollision.tick -ne 123456 -or $publicCollision.pid -is [string] -or $publicCollision.pid -ne 1234 -or $publicCollision.netLuid -notmatch '^sha256:[a-f0-9]{64}$' -or $publicCollision.error -cne "luid=$($publicCollision.netLuid) tick=123456") { throw 'Evidence redaction damaged numeric state or exposed a numeric identifier' }
if ((Protect-SpikeEvidence $collision.error $opaqueManifest 'C:\controller' -PlainText) -cne $publicCollision.error) { throw 'stderr numeric identifier redaction differs from JSON diagnostics' }
$escapedLog = Protect-SpikeEvidence 'Path C:\\controller\\log for PCI\\opaque-pnp' $opaqueManifest 'C:\controller' -PlainText
if ($escapedLog -cnotmatch '^Path \[controller\]\\\\log for sha256:[a-f0-9]{64}$') { throw 'JSON-escaped path or identifier escaped stderr redaction' }
$siblingManifest = @{ adapters = @(@{ device = 'PCI\interface1' }, @{ device = 'PCI\interface10' }) }
$longHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('PCI\interface10'))).ToLowerInvariant()
$siblingLog = Protect-SpikeEvidence 'PCI\\interface10 PCI\interface10' $siblingManifest '' -PlainText
if ($siblingLog -cne "sha256:$longHash sha256:$longHash") { throw 'Redaction matched a shorter sibling and exposed the remaining identifier suffix' }
foreach ($change in @({ $bad.seconds = 0 }, { $bad.adapters = @() }, { $bad.adapters[0].guid = 'garbage' }, { $bad.adapters[0].admin = 'Unknown' })) {
  $bad = $manifest | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
  & $change
  Assert-Throws { Assert-SpikeManifest $bad } 'malformed manifest'
}
$ack = @{ pid = 99; sid = 'S-1-5-18'; trackingAbsent = $true; independent = $true; snapshot = (Get-SpikeAdapterKey $manifest.adapters) }
Assert-SpikeAck $ack $manifest
foreach ($field in @('pid','sid','trackingAbsent','independent','snapshot')) {
  $badAck = $ack.Clone(); $badAck[$field] = $null
  Assert-Throws { Assert-SpikeAck $badAck $manifest } "watchdog ACK $field"
}
Assert-Throws { Assert-SpikeAck $null $manifest } 'missing watchdog ACK'
function Get-SpikeInventory {
  if ($script:failure -eq 'delayed-monitor') { $script:tick += 30 * [Diagnostics.Stopwatch]::Frequency }
  $rows = $script:inventory | ConvertTo-Json | ConvertFrom-Json
  if ($script:failure -eq 'restore-mismatch' -and @($script:events | Where-Object { $_ -like '*:True' }).Count) { $rows[0].admin = 'Down' }
  @{ adapters = $rows }
}
function Set-SpikeAdapter($Adapter, [bool]$Enable) {
  $script:events.Add("$($Adapter.guid):$Enable")
  $row = $script:inventory | Where-Object guid -eq $Adapter.guid
  $row.admin = if ($Enable) { 'Up' } else { 'Down' }; $row.identityProperties.interfaceAdminStatus = if ($Enable) { 1 } else { 2 }
}
function Stop-SpikeChild($Child, [bool]$RequireCleanExit = $false) { $script:events.Add('child-stop'); if ($script:stopFails -or ($script:failure -eq 'supervisor-kill-fails' -and $Child.id -eq 41)) { throw 'termination failed' }; $true }
function Test-SpikeProcess($Identity) { $Identity.id -eq 41 -and $script:failure -in @('supervisor-hung','supervisor-kill-fails','late-disable') }
function Test-SpikeRelease($Manifest) { $script:failure -ne 'supervisor-died-mid-disable' }
function Get-SpikeTick { $script:tick }
function Wait-SpikeTick([long]$Deadline) { $script:tick = [Math]::Max($script:tick, $Deadline) }
function Save-SpikeJson($Value, [string]$Path) { $script:saved[$Path] = $Value }
foreach ($failure in @('supervisor-died-mid-disable','', 'child', 'mismatch', 'restore-mismatch', 'late', 'supervisor-hung','supervisor-kill-fails','late-disable','delayed-monitor')) {
  $script:failure = $failure
  $script:inventory = $manifest.adapters | ConvertTo-Json | ConvertFrom-Json
  $script:inventory | Where-Object admin -eq 'Up' | ForEach-Object { $_.admin = 'Down'; $_.identityProperties.interfaceAdminStatus = 2 }
  $script:events = [Collections.Generic.List[string]]::new(); $script:saved = @{}
  $script:stopFails = $failure -eq 'child'; $script:tick = 100
  $arm = @{ tick = 100; deadline = 100 + 15 * [Diagnostics.Stopwatch]::Frequency; child = @{ id = 42; start = 123 }; supervisor = @{ id = 41; start = 122 } }
  if ($failure -eq 'late') { $script:tick = $arm.deadline + [Diagnostics.Stopwatch]::Frequency * 3 }
  if ($failure -eq 'mismatch') { $script:inventory[0].device = 'replaced' }
  $result = Invoke-SpikeRecovery $manifest $arm 'receipt'
  if ($result.pass -ne ($failure -in @('','delayed-monitor'))) { throw "Wrong recovery verdict: $failure" }
  if ($script:events[0] -ne 'child-stop') { throw 'Restoration preceded child termination attempt' }
  $mustHold = $failure -in @('child','supervisor-hung','supervisor-kill-fails','late-disable','supervisor-died-mid-disable')
  $enabled = @($script:events | Where-Object { $_ -like '*:True' }).Count
  if ($mustHold -and $enabled) { throw "Recovery enabled networking with unconfirmed termination: $failure" }
  if (!$mustHold -and $failure -ne 'mismatch' -and ($script:events -notcontains '00000000-0000-0000-0000-000000000002:True')) { throw 'Link-down enabled adapter was not restored' }
  if ($failure -eq 'delayed-monitor' -and $result.restoreStart -gt $arm.deadline) { throw 'Delayed inventory blocked the recovery timer' }
  if ($script:events -contains '00000000-0000-0000-0000-000000000003:True') { throw 'Initially disabled adapter was enabled' }
}
Assert-Throws { Assert-SpikeArm @{ tick = 100; deadline = 101; child = @{ id = 42; start = 123 }; supervisor = @{ id = 41; start = 122 } } $manifest } 'invalid deadline'
Assert-Throws { Assert-SpikeProbe @{ connected = $true; loopback = $true } $false } 'external connection during disconnection'
Assert-Throws { Assert-SpikeProbe @{ connected = $false; loopback = $false } $false } 'broken loopback'
$script:events.Clear(); $script:failure = ''; $script:saved = @{}
function Wait-SpikeFile([string]$Path, [int]$Seconds = 30) { throw 'No watchdog acknowledgement' }
Assert-Throws { Invoke-SpikeSupervisor $manifest } 'missing ACK at supervisor boundary'
if ($script:events.Count -or $script:saved.Count) { throw 'Supervisor mutated state without acknowledgement' }
function Wait-SpikeFile([string]$Path, [int]$Seconds = 30) { @{ pid = 99; sid = 'S-1-5-18'; trackingAbsent = $true; independent = $true; snapshot = 'wrong-adapters' } }
Assert-Throws { Invoke-SpikeSupervisor $manifest } 'wrong ACK at supervisor boundary'
if ($script:events.Count -or $script:saved.Count) { throw 'Supervisor mutated state with mismatched acknowledgement' }
function Get-SpikeSid { 'S-1-5-21-100' }
Assert-Throws { Invoke-SpikeWatchdog $manifest } 'recovery from non-SYSTEM identity'
if ($script:events.Count -or $script:saved.Count) { throw 'Non-SYSTEM recovery mutated state' }
$fakeProcess = [pscustomobject]@{ HasExited = $true; ExitCode = 0; StartTime = [DateTime]::new(123, [DateTimeKind]::Utc) }
$fakeProcess | Add-Member ScriptMethod Kill { if ($script:killFails) { throw 'Kill denied' }; $this.HasExited = $true }
$fakeProcess | Add-Member ScriptMethod WaitForExit { param($Milliseconds) if ($Milliseconds -gt 500) { throw 'Unbounded termination wait' }; if ($script:cooperativeExit) { $this.HasExited = $true }; $this.HasExited -and !$script:waitFails }
$script:spikeHandles['42'] = $fakeProcess
if (!(& $stopImplementation @{ id = 42; start = 123 } $true)) { throw 'Clean recorded child exit was rejected' }
$fakeProcess.ExitCode = 1
if (& $stopImplementation @{ id = 42; start = 123 } $true) { throw 'Abnormal child exit was accepted as clean' }
$fakeProcess.HasExited = $false; $fakeProcess.ExitCode = 0
if (& $stopImplementation @{ id = 42; start = 123 } $true) { throw 'Forced probe termination was treated as proof of descendant cleanup' }
$fakeProcess.HasExited = $false; $script:cooperativeExit = $true
if (!(& $stopImplementation @{ id = 42; start = 123 } $true)) { throw 'Cooperative clean child cancellation was rejected' }
$script:cooperativeExit = $false
$fakeProcess.HasExited = $false; $script:killFails = $true
Assert-Throws { & $stopImplementation @{ id = 42; start = 123 } $true } 'failed native termination'
$script:killFails = $false; $script:waitFails = $true
Assert-Throws { & $stopImplementation @{ id = 42; start = 123 } $true } 'termination confirmation timeout'
$script:waitFails = $false; $script:spikeHandles.Clear()
function New-CimFixture($Record, [int]$Index = 0) {
  $p = $Record.identityProperties; if (!$Index) { $Index = $Record.index }
  [pscustomobject]@{ InterfaceGuid = [guid]$Record.guid; PnPDeviceID = $Record.device; DeviceID = $p.deviceId; InterfaceName = $p.interfaceName; NetLuid = [uint64]$p.netLuid; Virtual = $p.virtual; HardwareInterface = $p.hardware; Hidden = $p.hidden; ifIndex = $Index; InterfaceIndex = $Index; AdminStatus = 'Down'; InterfaceAdminStatus = 2 }
}
$cachedAdapter = New-CimFixture $manifest.adapters[0] 44
$script:spikeAdapterHandles[$manifest.adapters[0].guid] = $cachedAdapter
$script:enableCount = 0; $script:queryForbidden = $true; $script:enabledObjects = [Collections.Generic.List[object]]::new()
function Get-NetAdapter { param([switch]$IncludeHidden) if ($script:queryForbidden) { throw 'Inventory query entered the restoration path' }; $script:adapterCandidates }
function Enable-NetAdapter { param([Parameter(ValueFromPipeline)]$InputObject,[switch]$Confirm) process { $script:enableCount++; $script:enabledObjects.Add($InputObject) } }
& $setImplementation $manifest.adapters[0] $true
if ($script:enableCount -ne 1 -or ![object]::ReferenceEquals($cachedAdapter, $script:enabledObjects[0])) { throw 'Changed index prevented restoration of the exact cached logical adapter' }
foreach ($mismatch in @('InterfaceGuid','PnPDeviceID','DeviceID','InterfaceName','NetLuid','Virtual','HardwareInterface','Hidden')) {
  $badCache = $cachedAdapter.PSObject.Copy()
  $badCache.$mismatch = switch ($mismatch) { 'InterfaceGuid' { [guid]'00000000-0000-0000-0000-000000000009' } 'Virtual' { $true } 'HardwareInterface' { $false } 'Hidden' { $true } default { 'changed' } }
  $script:spikeAdapterHandles[$manifest.adapters[0].guid] = $badCache
  Assert-Throws { & $setImplementation $manifest.adapters[0] $true } "cached identity mismatch: $mismatch"
}
$script:spikeAdapterHandles[$manifest.adapters[2].guid] = New-CimFixture $manifest.adapters[2]
Assert-Throws { & $setImplementation $manifest.adapters[2] $true } 'initially Down adapter mutation'
if ($script:enableCount -ne 1) { throw 'Invalid or initially Down cached adapter was enabled' }
$script:spikeAdapterHandles.Clear()
$script:enabledObjects.Clear(); $script:enableCount = 0; $script:failure = 'index-change'; $script:stopFails = $false; $script:tick = 100; $script:saved = @{}
$script:inventory = $manifest.adapters | ConvertTo-Json -Depth 8 | ConvertFrom-Json
foreach ($row in $script:inventory) { $row.admin = 'Down'; $row.identityProperties.interfaceAdminStatus = 2 }
$script:inventory[0].index = 44; $script:inventory[0].identityProperties.interfaceIndex = 44
foreach ($row in $manifest.adapters | Where-Object admin -eq 'Up') { $script:spikeAdapterHandles[$row.guid] = New-CimFixture $row $(if ($row.index -eq 4) { 44 } else { $row.index }) }
function Set-SpikeAdapter($Adapter, [bool]$Enable) { & $setImplementation $Adapter $Enable; $row = $script:inventory | Where-Object guid -eq $Adapter.guid; $row.admin = 'Up'; $row.identityProperties.interfaceAdminStatus = 1 }
$indexRecovery = Invoke-SpikeRecovery $manifest $arm 'index-recovery'
if ($indexRecovery.pass -or $indexRecovery.networkHeld -or $script:enableCount -ne 2 -or $indexRecovery.after.adapters[0].admin -ne 'Up') { throw 'Coherent changed-index recovery did not restore exact adapters and then fail strict proof' }
foreach ($row in $manifest.adapters | Where-Object admin -eq 'Up') { if (@($script:enabledObjects | Where-Object { [object]::ReferenceEquals($_, $script:spikeAdapterHandles[$row.guid]) }).Count -ne 1) { throw 'Recovery did not pass the exact cached CIM object to Enable-NetAdapter' } }
$script:spikeAdapterHandles.Clear(); $script:queryForbidden = $false; $script:adapterCandidates = @($cachedAdapter,$cachedAdapter.PSObject.Copy()); $script:disableCount = 0
function Disable-NetAdapter { param([Parameter(ValueFromPipeline)]$InputObject,[switch]$Confirm) process { $script:disableCount++; $script:disabledObject = $InputObject } }
Assert-Throws { & $setImplementation $manifest.adapters[0] $false } 'duplicate live logical identity'
if ($script:disableCount) { throw 'Ambiguous logical match reached adapter mutation' }
$script:adapterCandidates = @($cachedAdapter)
& $setImplementation $manifest.adapters[0] $false
if ($script:disableCount -ne 1 -or ![object]::ReferenceEquals($script:disabledObject, $cachedAdapter)) { throw 'Disable did not receive the exact unique logical CIM match' }
Remove-Item Function:\Get-NetAdapter,Function:\Enable-NetAdapter,Function:\Disable-NetAdapter
function Test-Path { param([string]$Path) $script:fence }
function Get-Process { param($Id,$ErrorAction) $fakeProcess }
function Read-SpikeJson([string]$Path) { if ($Path -like '*child.json') { @{ id = 42; start = 123 } } else { @{ id = 41; start = 122 } } }
function Wait-SpikeFile([string]$Path, [int]$Seconds = 30) {
  if ($Path -like '*ack.json') { return $ack }
  if ($script:failure -eq 'fenced') { $script:fence = $true }
  $script:saved['C:\sealed\arm.json']
}
function Set-SpikeAdapter($Adapter, [bool]$Enable) {
  $script:events.Add("disable:$($Adapter.index)")
  $script:tick = $script:saved['C:\sealed\arm.json'].deadline
}
$manifest.root = 'C:\sealed'
foreach ($fenceCase in @('fenced','deadline-during-disable')) {
  $script:failure = $fenceCase; $script:fence = $false; $script:tick = 100; $script:saved = @{}; $script:events.Clear()
  Assert-Throws { Invoke-SpikeSupervisor $manifest } $fenceCase
  $expectedCount = if ($fenceCase -eq 'fenced') { 0 } else { 1 }
  if ($script:events.Count -ne $expectedCount -or $script:saved.ContainsKey('C:\sealed\release.json')) { throw 'Supervisor disabled an adapter after recovery fenced it' }
}
Remove-Item Function:\Test-Path,Function:\Get-Process
$adminSid = 'S-1-5-32-544'; $usersSid = 'S-1-5-32-545'; $controllerSid = 'S-1-5-21-500'
function New-AclRule([string]$Sid, [string]$Rights, [string]$Propagation = 'None') {
  [pscustomobject]@{ IdentityReference = [pscustomobject]@{ Value = $Sid }; FileSystemRights = [Security.AccessControl.FileSystemRights]$Rights; AccessControlType = 'Allow'; PropagationFlags = [Security.AccessControl.PropagationFlags]$Propagation }
}
function New-AclFixture([string]$Owner, $Rules) {
  $acl = [pscustomobject]@{ owner = $Owner; rules = @($Rules); sddl = 'D:' }
  $acl | Add-Member ScriptMethod GetAccessRules { param($Explicit,$Inherited,$IdentityType) $this.rules }
  $acl | Add-Member ScriptMethod GetOwner { param($IdentityType) [pscustomobject]@{ Value = $this.owner } }
  $acl | Add-Member ScriptMethod GetSecurityDescriptorSddlForm { param($Sections) $this.sddl }
  $acl
}
$aclParent = [pscustomobject]@{ FullName = 'C:\Program Files'; PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory; Parent = $null }
$aclLeaf = [pscustomobject]@{ FullName = 'C:\Program Files\T00-test'; PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory; Parent = $aclParent }
$script:aclRows = @{
  $aclLeaf.FullName = (New-AclFixture $usersSid @((New-AclRule $adminSid 'FullControl')))
  $aclParent.FullName = (New-AclFixture $adminSid @((New-AclRule $adminSid 'FullControl')))
}
function Get-Item { param($LiteralPath) $aclLeaf }
function Get-Acl { param($LiteralPath) $script:aclRows[$LiteralPath] }
Assert-Throws { & $sealedImplementation $aclLeaf.FullName $controllerSid } 'untrusted owner can replace the controller DACL'
$script:aclRows[$aclLeaf.FullName] = New-AclFixture $adminSid @((New-AclRule $adminSid 'FullControl'))
foreach ($unsafeRight in @('DeleteSubdirectoriesAndFiles','Delete','ChangePermissions','TakeOwnership')) {
  $script:aclRows[$aclParent.FullName] = New-AclFixture $adminSid @((New-AclRule $usersSid $unsafeRight))
  Assert-Throws { & $sealedImplementation $aclLeaf.FullName $controllerSid } "ancestor $unsafeRight"
}
$script:aclRows[$aclParent.FullName] = New-AclFixture $adminSid @((New-AclRule $usersSid 'WriteData,AppendData'),(New-AclRule $usersSid 'Modify' 'InheritOnly'))
& $sealedImplementation $aclLeaf.FullName $controllerSid
$script:aclRows[$aclLeaf.FullName] = New-AclFixture $adminSid @((New-AclRule $usersSid 'WriteData'))
Assert-Throws { & $sealedImplementation $aclLeaf.FullName $controllerSid } 'write permission on controller leaf'
$script:aclRows[$aclLeaf.FullName] = New-AclFixture $adminSid @((New-AclRule $adminSid 'FullControl'))
$script:aclRows[$aclLeaf.FullName].sddl = 'D:NO_ACCESS_CONTROL'
Assert-Throws { & $sealedImplementation $aclLeaf.FullName $controllerSid } 'null controller DACL'
$script:aclRows[$aclLeaf.FullName].sddl = ''
Assert-Throws { & $sealedImplementation $aclLeaf.FullName $controllerSid } 'missing controller DACL'
$script:aclRows[$aclLeaf.FullName].sddl = 'D:'
$trustedInstaller = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$script:aclRows[$aclParent.FullName] = New-AclFixture $trustedInstaller @((New-AclRule $trustedInstaller 'FullControl'),(New-AclRule $usersSid 'ReadAndExecute'))
& $sealedImplementation $aclLeaf.FullName $controllerSid
$aclParent.FullName = 'C:\Users\private-profile\mutable-tool-cache'
$aclLeaf.FullName = Join-Path $aclParent.FullName 'powershell'
$script:aclRows[$aclLeaf.FullName] = New-AclFixture $adminSid @((New-AclRule $adminSid 'FullControl'))
$script:aclRows[$aclParent.FullName] = New-AclFixture $adminSid @((New-AclRule $usersSid 'DeleteSubdirectoriesAndFiles'))
$message = ''
try { & $sealedImplementation $aclLeaf.FullName $controllerSid } catch { $message = $_.Exception.Message }
if ($message -notmatch 'principal=S-1-5-32-545' -or $message -notmatch 'rights=DeleteSubdirectoriesAndFiles' -or $message -notmatch 'category=ancestor' -or $message -match 'private-profile' -or $message -notmatch '\[profile\]') { throw 'ACL failure diagnostics did not identify and redact the rejected ancestor' }
$script:accountAttempts = 0; $script:toolChecked = $false; $script:saved = @{}
function Save-SpikeJson($Value, [string]$Path) { if ($Path -like '*proof.json') { throw 'Simulated evidence export failure' }; $script:saved[$Path] = $Value }
function Test-Path { param($LiteralPath,$Path) $false }
function New-Item { param($ItemType,$Path) }
function Set-SpikeAcl { param($Path,$Sid,$Rights) }
function Assert-SpikeSealed { param($Path,$ControllerSid) }
function Get-ChildItem { param($LiteralPath,[switch]$File,$Filter,$ErrorAction) }
function Install-SpikeTools {
  param($Root,$Pwsh,$Node)
  $script:toolChecked = $true
  & $sealedImplementation $aclLeaf.FullName $controllerSid
}
function New-LocalUser { param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires) $script:accountAttempts++; throw 'Account creation preceded immutable tool preparation' }
$oldTemp = $env:RUNNER_TEMP; $env:RUNNER_TEMP = 'C:\mutable-runner-temp'
try { Invoke-SpikeRun 1>$null 3>$null } catch { $setupError = $_.Exception.Message } finally { $env:RUNNER_TEMP = $oldTemp }
if (!$script:toolChecked -or $script:accountAttempts -ne 0 -or $setupError -notmatch 'category=ancestor') { throw 'Setup reached account creation before rejecting the replaceable bootstrap runtime' }
Remove-Item Function:\Test-Path,Function:\New-Item,Function:\Get-ChildItem,Function:\New-LocalUser
Remove-Item Function:\Get-Item,Function:\Get-Acl
$script:sealedPaths = [Collections.Generic.List[string]]::new(); $script:copies = [Collections.Generic.List[string]]::new(); $script:copyMismatch = $false
$script:runtimeFixture = @('pwsh.exe','engine.dll','Modules\fixture.psm1')
function Assert-SpikeSealed([string]$Path) { $script:sealedPaths.Add($Path); if ($Path -like 'C:\mutable-runtime*') { throw 'Mutable bootstrap runtime rejected' } }
function Get-Item([string]$LiteralPath) { [pscustomobject]@{ FullName = $LiteralPath; Attributes = [IO.FileAttributes]::Normal; PSIsContainer = $LiteralPath -notmatch '\.exe$' } }
function Get-ChildItem([string]$LiteralPath, [switch]$Recurse, [switch]$Force) {
  foreach ($relative in $script:runtimeFixture) { [pscustomobject]@{ FullName = (Join-Path $LiteralPath $relative); PSIsContainer = $false } }
}
function New-Item { param($ItemType,$Path) }
function Copy-Item { param($LiteralPath,$Destination,[switch]$Recurse,[Parameter(ValueFromPipeline)]$InputObject) process { $script:copies.Add($Destination) } }
function Get-FileHash([string]$LiteralPath) {
  $digit = switch ([IO.Path]::GetFileName($LiteralPath)) { 'fixture.psm1' { 'C' } 'engine.dll' { 'B' } default { 'A' } }
  if ($script:copyMismatch -and $LiteralPath -eq 'C:\Program Files\T00-sealed\powershell\engine.dll') { $digit = 'D' }
  @{ Hash = $digit * 64 }
}
$installed = & $installImplementation 'C:\Program Files\T00-sealed' 'C:\sealed-bootstrap\pwsh.exe' 'D:\mutable-cache\node.exe'
if ($installed.node -cne 'C:\Program Files\T00-sealed\node.exe' -or $installed.pwsh -cne 'C:\Program Files\T00-sealed\powershell\pwsh.exe' -or $installed.runtimeFiles -ne 3 -or $installed.runtimeHash -notmatch '^[a-f0-9]{64}$') { throw 'Tools escaped the sealed run root or omitted runtime dependencies' }
$expectedManifest = '{"schema":1,"files":{"Modules/fixture.psm1":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","engine.dll":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","pwsh.exe":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'
$expectedHash = '7ec711547ea816345580875e380472652c1b05a8f7f2320f2c163e59cda8ca1b'
if (!$installed.runtimeManifest) { throw 'Missing retained PowerShell runtime manifest' }
if ($installed.runtimeManifest -cne $expectedManifest -or $installed.runtimeHash -cne $expectedHash) { throw 'PowerShell runtime manifest bytes or SHA-256 differ from the canonical fixture' }
[array]::Reverse($script:runtimeFixture)
$reordered = & $installImplementation 'C:\Program Files\T00-sealed' 'C:\sealed-bootstrap\pwsh.exe' 'D:\mutable-cache\node.exe'
if ($reordered.runtimeManifest -cne $expectedManifest -or $reordered.runtimeHash -cne $expectedHash) { throw 'PowerShell runtime manifest depends on file enumeration order' }
foreach ($target in @('C:\Program Files\T00-sealed\powershell\engine.dll','C:\Program Files\T00-sealed\powershell\Modules\fixture.psm1','C:\Program Files\T00-sealed\node.exe')) { if ($script:sealedPaths -notcontains $target) { throw 'Copied tool dependency ACL was not verified' } }
$script:copyMismatch = $true
Assert-Throws { & $installImplementation 'C:\Program Files\T00-sealed' 'C:\sealed-bootstrap\pwsh.exe' 'D:\mutable-cache\node.exe' } 'changed runtime copy bytes'
$script:copies.Clear()
Assert-Throws { & $installImplementation 'C:\Program Files\T00-sealed' 'C:\mutable-runtime\pwsh.exe' 'D:\mutable-cache\node.exe' } 'replaceable parent bootstrap runtime'
if ($script:copies.Count) { throw 'Tool copying started before bootstrap trust validation' }
Remove-Item Function:\Get-Item,Function:\Get-ChildItem,Function:\New-Item,Function:\Copy-Item,Function:\Get-FileHash
$script:rejectAck = $true; $script:mainAncestor = $true; $script:supervisorAncestor = $true; $script:sealedChecks = [Collections.Generic.List[string]]::new()
$script:fakeMain = $PID + 100000; $script:fakeSupervisor = $PID + 200000; $script:fakeChild = $PID + 300000
$manifest.mainPid = $script:fakeMain; $manifest.root = 'C:\sealed'; $manifest.controllerSid = 'S-1-5-21-500'
$manifest.script = $script:spikeSource; $manifest.pwsh = 'C:\sealed\pwsh.exe'; $manifest.node = 'C:\sealed\node.exe'
$State = 'C:\sealed\manifest.json'; $Mode = 'Watchdog'
function Get-SpikeSid { 'S-1-5-18' }
function Assert-SpikeSealed($Path, $ControllerSid) { $script:sealedChecks.Add($Path) }
function Get-ChildItem { param($Path) if ($script:overrideEnv) { $script:environmentRows } elseif ($script:rejectAck) { [pscustomobject]@{ Name = 'GITHUB_TEST_SECRET'; Value = 'secret-value-sentinel' }; [pscustomobject]@{ Name = 'UNRELATED'; Value = 'other-secret-value-sentinel' } } }
function Get-CimInstance {
  param($ClassName,$Filter)
  $parent = if ($Filter -eq "ProcessId=$PID" -and $script:rejectAck) { if ($script:mainAncestor) { $script:fakeMain } elseif ($script:supervisorAncestor) { $script:fakeSupervisor } else { 0 } } elseif ($Filter -eq "ProcessId=$script:fakeMain" -and $script:supervisorAncestor) { $script:fakeSupervisor } else { 0 }
  [pscustomobject]@{ ParentProcessId = $parent }
}
function Get-FileHash { param($Path) @{ Hash = ('a' * 64) } }
function Read-SpikeJson([string]$Path) { @{ id = $(if ($Path -like '*supervisor.json') { $script:fakeSupervisor } else { $script:fakeChild }); start = 123 } }
function Get-Process { param($Id,$ErrorAction) [pscustomobject]@{ StartTime = [DateTime]::new(123, [DateTimeKind]::Utc); Handle = 42 } }
function Get-NetAdapter { param([switch]$IncludeHidden) [pscustomobject]@{ mock = $true } }
function Get-SpikeAdapterMatches($Adapter,$Objects) { [pscustomobject]@{ mock = $true } }
function Get-SpikeInventory { @{ adapters = $(if ($script:rejectAck) { @($manifest.adapters[0],$manifest.adapters[1]) } else { @($manifest.adapters) }) } }
function Wait-SpikeFile { param($Path,$Seconds) @{ tick = 100; deadline = 100 + 15 * [Diagnostics.Stopwatch]::Frequency; child = @{ id = $script:fakeChild; start = 123 }; supervisor = @{ id = $script:fakeSupervisor; start = 123 } } }
function New-T00ContainmentJob { param($Identity,$ActiveProcessLimit,$JobMemoryLimitBytes) @{ targetPid = $Identity.id; isProcessInJob = $true; limits = @{ limitFlags = '0x2208' } } }
function Close-T00ContainmentJob { param($Job) }
function Invoke-SpikeRecovery { param($Manifest,$Arm,$Path,$ContainmentJob) @{ pass = $true } }
$parseTokens = $null; $parseErrors = $null
$sourceAst = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$parseTokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'Unable to parse watchdog dispatch' }
$dispatch = $sourceAst.EndBlock.Statements[-1].Extent.Text
$script:saved = @{}
try { Invoke-Expression $dispatch } catch { $watchdogError = $_.Exception.Message }
$failure = $script:saved['C:\sealed\watchdog-error.json']
if (!$failure.ackFailure) { throw "Watchdog ACK failure diagnostics are missing: $watchdogError" }
if ($watchdogError -cne 'Missing or invalid independent SYSTEM watchdog acknowledgement: tracking,ancestry,snapshot' -or $failure.error -cne $watchdogError) { throw 'Watchdog did not retain each rejected ACK predicate' }
if ($script:saved.Count -ne 1 -or $script:sealedChecks[-1] -cne $manifest.root) { throw 'Rejected ACK was published or the watchdog failure path was not sealed' }
$detail = $failure.ackFailure
if (@($detail.trackingNames).Count -ne 1 -or $detail.trackingNames[0] -cne 'GITHUB_TEST_SECRET' -or !$detail.mainInAncestors -or !$detail.supervisorInAncestors) { throw 'ACK failure lost tracking names or ancestor membership' }
if ($detail.expectedAdapterCount -ne 3 -or $detail.actualAdapterCount -ne 2) { throw 'ACK failure lost adapter counts' }
$expectedKey = Get-SpikeAdapterKey $manifest.adapters; $actualKey = Get-SpikeAdapterKey @($manifest.adapters[0],$manifest.adapters[1])
$expectedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedKey))).ToLowerInvariant()
$actualHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($actualKey))).ToLowerInvariant()
if ($detail.expectedKeyHash -cne $expectedHash -or $detail.actualKeyHash -cne $actualHash -or $expectedHash -ceq $actualHash) { throw 'ACK failure did not hash both canonical keys' }
$failureJson = $failure | ConvertTo-Json -Depth 16
$publicFailureJson = Protect-SpikeEvidence $failureJson $manifest $manifest.root
if ($failureJson.Contains('secret-value-sentinel') -or $failureJson.Contains($expectedKey) -or $failureJson.Contains($actualKey) -or $publicFailureJson.Contains('secret-value-sentinel') -or $publicFailureJson.Contains($expectedKey) -or $publicFailureJson.Contains($actualKey)) { throw 'ACK diagnostics exposed a value or canonical key' }
$publicDetail = ($publicFailureJson | ConvertFrom-Json -AsHashtable).ackFailure
if ($publicDetail.expectedKeyHash -cne $expectedHash -or $publicDetail.actualKeyHash -cne $actualHash) { throw 'Evidence redaction changed the canonical key hashes' }
foreach ($role in @('main','supervisor')) {
  $script:mainAncestor = $role -eq 'main'; $script:supervisorAncestor = $role -eq 'supervisor'; $script:saved = @{}; $script:ackFailure = $null
  try { Invoke-Expression $dispatch } catch { }
  $roleDetail = $script:saved['C:\sealed\watchdog-error.json'].ackFailure
  if ($roleDetail.mainInAncestors -ne $script:mainAncestor -or $roleDetail.supervisorInAncestors -ne $script:supervisorAncestor) { throw "ACK diagnostics confused the $role ancestor" }
}
$script:rejectAck = $false; $script:saved = @{}; $script:ackFailure = $null
Invoke-Expression $dispatch
$validAck = $script:saved['C:\sealed\ack.json']
if (!$validAck -or $script:saved.ContainsKey('C:\sealed\watchdog-error.json') -or !$script:saved.ContainsKey('C:\sealed\armed.json')) { throw 'Valid watchdog ACK path did not reach armed state' }
Assert-SpikeAck $validAck $manifest
if (@($validAck.Keys).Count -ne 6 -or !$validAck.trackingAbsent -or !$validAck.independent -or $validAck.snapshot -cne $expectedKey) { throw 'Valid ACK fields or snapshot changed' }
foreach ($case in @(@('missing',''),@('pid','pid'),@('sid','sid'),@('tracking','trackingAbsent'),@('ancestry','independent'),@('snapshot','snapshot'))) {
  $badAck = if ($case[0] -eq 'missing') { $null } else { $ack.Clone() }
  if ($badAck) { $badAck[$case[1]] = $null }
  $diagnostic = $null; try { Assert-SpikeAck $badAck $manifest } catch { $diagnostic = $_.Exception.Message }
  if ($diagnostic -cne "Missing or invalid independent SYSTEM watchdog acknowledgement: $($case[0])") { throw "Incorrect ACK failure label: $($case[0])" }
}
$cacheVariable = [pscustomobject]@{ Name = 'ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE' }
$script:cacheValueReads = 0
$cacheVariable | Add-Member -MemberType ScriptProperty -Name Value -Value { $script:cacheValueReads++; 'cache-value-sentinel' }
$null = $cacheVariable.Value; if ($script:cacheValueReads -ne 1) { throw 'Cache value read sentinel is not working' }; $script:cacheValueReads = 0
$script:overrideEnv = $true; $script:environmentRows = @($cacheVariable); $script:saved = @{}; $script:ackFailure = $null
$cacheError = $null; try { Invoke-Expression $dispatch } catch { $cacheError = $_.Exception.Message }
if (!$script:saved.ContainsKey('C:\sealed\armed.json')) { throw "Cache-only watchdog did not arm: $cacheError" }
if (!$script:saved['C:\sealed\ack.json'].trackingAbsent -or $script:saved.ContainsKey('C:\sealed\watchdog-error.json')) { throw 'Cache-only watchdog published an invalid ACK' }
if ($script:cacheValueReads -ne 0 -or ($script:saved | ConvertTo-Json -Depth 16).Contains('cache-value-sentinel')) { throw 'Watchdog read or published the cache value' }
foreach ($name in @('RUNNER_TRACKING_ID','GITHUB_TOKEN','ACTIONS_RUNTIME_TOKEN','ACTIONS_UNKNOWN_MARKER','ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE_SUFFIX','actions_runner_action_archive_cache')) {
  $script:environmentRows = @($cacheVariable,[pscustomobject]@{ Name = $name; Value = 'tracking-value-sentinel' }); $script:saved = @{}; $script:ackFailure = $null
  try { Invoke-Expression $dispatch } catch { }
  $blocked = $script:saved['C:\sealed\watchdog-error.json']
  if ($script:saved.Count -ne 1 -or $blocked.error -cne 'Missing or invalid independent SYSTEM watchdog acknowledgement: tracking' -or @($blocked.ackFailure.trackingNames).Count -ne 1 -or $blocked.ackFailure.trackingNames[0] -cne $name) { throw "Tracking marker was accepted or misreported: $name" }
  $blockedJson = $blocked | ConvertTo-Json -Depth 16; $publicBlocked = Protect-SpikeEvidence $blockedJson $manifest $manifest.root
  if ($script:cacheValueReads -ne 0 -or $blockedJson.Contains('tracking-value-sentinel') -or $publicBlocked.Contains('tracking-value-sentinel') -or $blockedJson.Contains('cache-value-sentinel') -or $publicBlocked.Contains('cache-value-sentinel')) { throw 'Environment value was read or escaped diagnostics' }
}
& {
  $Scenario = 'connected-preflight'; $Output = 'C:\mock-connected-evidence'
  $expectedSid = 'S-1-5-21-123-456-789-1001'; $expectedCommit = 'b' * 40
  $expectedRuntime = '{"schema":1,"files":{"pwsh.exe":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}'
  $expectedRuntimeHash = '490828f682c48cfc7e395bb036df34e1dd02001ee565673c7951da26bfacdbd5'
  $shell = 'chromium_headless_shell-1248\chrome-headless-shell-win64\chrome-headless-shell.exe'
  $browser = @{ playwright = '1.64.1'; revision = '1248'; version = '156.0.8078.4'; lockSha256 = 'b' * 64; probeSha256 = 'a' * 64
    executable = $shell; sha256 = 'c' * 64; packageFiles = 20; packageSha256 = 'd' * 64; cacheFiles = 30; cacheSha256 = 'e' * 64 }
  $rustReceipt = @{ exitCode = 0; targetFilesBefore = 0; executable = 'debug/deps/contract_server-0123.exe'; sha256 = 'f' * 64 }
  $fixture = @{ branch = 'refs/heads/codex/t00-preflight'; receipt = @{}; launched = @(); forbidden = @(); removed = @() }
  $childResult = @{ sid = $expectedSid; pid = 1234; canaryDenied = $true; outputWritable = $true; profileWritable = $true; start = 102; end = 102
    versions = @{ powershell = '7.5.4'; node = 'v24.19.0' }; probe = @{ connected = $true; loopback = $true }
    browser = @{ version = '156.0.8078.4'; executable = $shell; sha256 = 'c' * 64; profilePrivate = $true; dom = $true } }
  function Get-SpikePlatform { @{ windows = $true; admin = $true; actions = 'true'; runner = 'github-hosted'; workflow = 'T00 disconnect feasibility'; job = 'spike'; temp = 'C:\runner\temp'; branch = $fixture.branch } }
  function Get-SpikeSid { 'S-1-5-21-123-456-789-500' }
  function Test-Path { param($LiteralPath,$Path) $false }
  function Get-ChildItem { param($LiteralPath,[switch]$File,$Filter) if ($Filter -eq '*.stderr') { $fixture.forbidden += 'arbitrary child stderr' } }
  function New-Item { param($ItemType,$Path) }
  function Copy-Item { param($LiteralPath,$Destination) }
  function Set-Content { param($LiteralPath,[Parameter(ValueFromPipeline)]$Value) process {} }
  function New-LocalUser { param($Name,$Password,[switch]$AccountNeverExpires,[switch]$PasswordNeverExpires) @{ SID = @{ Value = $expectedSid } } }
  function Add-LocalGroupMember { param($SID,$Member) if ($SID -cne 'S-1-5-32-545' -or $Member.SID.Value -cne $expectedSid) { throw 'Unexpected mock group membership' } }
  function Get-LocalGroup { @{ SID = @{ Value = 'S-1-5-32-545' } } }
  function Get-LocalGroupMember { param($SID) @{ SID = @{ Value = $expectedSid } } }
  function Remove-LocalUser { param($Name) $fixture.removed += $Name }
  function Get-Command { param($Name) @{ Source = $Name } }
  function Set-SpikeAcl { param($Path,$Sid,$Rights) }
  function Assert-SpikeSealed { param($Path,$ControllerSid) }
  function Install-SpikeTools { param($Root,$Pwsh,$Node) @{ pwsh = "$Root\powershell\pwsh.exe"; node = 'nodeFixture'; runtimeFiles = 1; runtimeManifest = $expectedRuntime; runtimeHash = $expectedRuntimeHash } }
  function Install-SpikeBrowser($Root, $Node, $Source) { $browser + @{ cache = "$Root\playwright-cache"; packages = "$Root\node_modules"; lock = "$Root\package-lock.json"; probe = "$Root\browser-probe.mjs" } }
  function Install-SpikeRust($Manifest, $Source, $Commit) { @{ target = "$($Manifest.childRoot)\target"; commit = $Commit } }
  function Read-SpikeRustProof($Rust, $Result) {
    if ($Rust.commit -cne $expectedCommit -or $Result -ne $rustReceipt) { throw 'Missing observed Cargo result or commit in preparation' }
    $rustReceipt
  }
  function Get-SpikeTreeSeal($Path) {
    if ($Path -like '*\node_modules') { return @{ files = 20; sha256 = 'd' * 64 } }
    if ($Path -like '*\playwright-cache') { return @{ files = 30; sha256 = 'e' * 64 } }
    throw 'Unexpected browser tree seal check'
  }
  function Get-FileHash { param($Path,$LiteralPath) @{ Hash = $(if ($LiteralPath -like '*\package-lock.json') { 'B' * 64 } else { 'A' * 64 }) } }
  function git { param($Command,$Revision) $global:LASTEXITCODE = 0; $expectedCommit }
  function nodeFixture { $global:LASTEXITCODE = 0; 'v24.19.0' }
  function Resolve-DnsName { param($Name,$Type) @{ IPAddress = '192.0.2.10' } }
  function Save-SpikeJson($Value, $Path) { $fixture.receipt[[IO.Path]::GetFileName($Path)] = $Value }
  function Read-SpikeJson($Path) {
    if ($Path -notlike '*\child\before.json') { throw 'Unexpected receipt read' }
    if ($fixture.parseError) { throw 'Malformed JSON at parse-extra-sentinel' }
    $childResult.Clone()
  }
  function Get-SpikeTick { 102 }
  function Start-SpikeMode($Manifest, $ChildMode, $Credential, $ChildStage) {
    $fixture.launched += "$ChildMode/$ChildStage"
    if ($ChildMode -cne 'Child' -or $ChildStage -cne 'before' -or !$Credential -or $Manifest.sid -cne $expectedSid) { throw 'Unexpected mock launcher inputs' }
    $process = [pscustomobject]@{ Id = 1234; ExitCode = 0; HasExited = !$fixture.timeout; State = $fixture }
    $process | Add-Member ScriptMethod Kill { param($Tree) $this.State.kills += @($Tree); $this.HasExited = !$this.State.stuck }
    $process | Add-Member ScriptMethod WaitForExit { param($Timeout) $this.State.waits += @($Timeout); $this.HasExited }
    $process
  }
  function Get-SpikeInventory { $fixture.forbidden += 'inventory'; throw 'Connected preparation reached the NIC inventory' }
  function Set-SpikeAdapter { $fixture.forbidden += 'NIC mutation'; throw 'Connected preparation reached NIC mutation' }
  function New-ScheduledTaskAction { $fixture.forbidden += 'watchdog setup'; throw 'Connected preparation reached watchdog setup' }
  function Register-ScheduledTask { $fixture.forbidden += 'watchdog registration'; throw 'Connected preparation reached watchdog registration' }
  function Start-ScheduledTask { $fixture.forbidden += 'watchdog start'; throw 'Connected preparation reached watchdog start' }
  function Unregister-ScheduledTask { $fixture.forbidden += 'watchdog removal'; throw 'Connected preparation reached watchdog removal' }
  $oldSha = $env:GITHUB_SHA; $env:GITHUB_SHA = $expectedCommit
  try {
    $childResult.rust = $rustReceipt
    $childResult.extra = 'receipt-extra-sentinel'
    $childResult.probe.extra = 'probe-extra-sentinel'
    $childResult.versions.extra = 'versions-extra-sentinel'
    Invoke-SpikeRun 1>$null
    $receipt = $fixture.receipt['connected-preparation.json']
    if (($receipt | ConvertTo-Json -Depth 16) -match 'extra-sentinel') { throw 'Connected receipt published arbitrary child fields' }
    if (!$receipt.pass -or $receipt.schema -ne 1 -or $receipt.kind -cne 'connected-preparation' -or $receipt.sources.commit -cne $expectedCommit -or $receipt.sources.controller -cne ('a' * 64) -or $receipt.sources.probe -cne ('a' * 64)) { throw 'Missing or malformed connected preparation receipt' }
    if ($receipt.tools.runtimeManifest -cne $expectedRuntime -or $receipt.tools.runtimeFiles -ne 1 -or $receipt.tools.runtimeHash -cne $expectedRuntimeHash -or $receipt.tools.powershellVersion -cne '7.5.4' -or $receipt.tools.nodeVersion -cne 'v24.19.0') { throw 'Incorrect runtime manifest in connected receipt' }
    if ($receipt.before.sid -cne $expectedSid -or !$receipt.before.canaryDenied -or !$receipt.before.probe.connected -or !$receipt.before.probe.loopback) { throw 'Connected receipt lost the standard-user baseline' }
    if (!$receipt.browser.dom -or !$receipt.browser.profilePrivate -or $receipt.browser.executable -cne "[controller]\playwright-cache\$shell" -or $receipt.browser.version -cne '156.0.8078.4' -or $receipt.browser.playwright -cne '1.64.1' -or $receipt.browser.revision -cne '1248' -or $receipt.browser.sha256 -cne ('c' * 64) -or $receipt.browser.lockSha256 -cne ('b' * 64) -or $receipt.browser.packageSha256 -cne ('d' * 64) -or $receipt.browser.cacheSha256 -cne ('e' * 64) -or $receipt.before.browser) { throw 'Chromium headless shell proof is missing or invalid' }
    if (!$receipt.rust -or $receipt.rust.exitCode -ne 0 -or $receipt.rust.targetFilesBefore -ne 0 -or $receipt.rust.executable -cne 'debug/deps/contract_server-0123.exe' -or $receipt.rust.sha256 -cne ('f' * 64) -or $receipt.before.rust) { throw 'Connected receipt does not prove a cold contract-server link under the standard account' }
    if (($fixture.launched -join ',') -cne 'Child/before' -or $fixture.forbidden.Count -or $fixture.removed.Count -ne 1 -or $fixture.receipt.ContainsKey('proof.json')) { throw 'Connected preparation reached a disconnect operation or proof path' }
    $childResult.probe.loopback = $false; $fixture.receipt.Clear()
    Assert-Throws { Invoke-SpikeRun 1>$null } 'connected preparation with a failed loopback'
    if (!$fixture.receipt.ContainsKey('connected-preparation.json') -or $fixture.receipt['connected-preparation.json'].pass -or $fixture.forbidden.Count -or $fixture.removed.Count -ne 2) { throw 'Failed connected probe did not retain failed preparation evidence and clean up' }
    $childResult.probe.loopback = $true; $childResult.browser.sha256 = 'f' * 64; $childResult.browser.untrusted = 'child-log-secret-sentinel'; $fixture.receipt.Clear()
    Assert-Throws { Invoke-SpikeRun 1>$null } 'connected Chromium with mismatched executable hash'
    $failed = $fixture.receipt['connected-preparation.json']
    if (!$failed -or $failed.pass -or $failed.browser -or $fixture.forbidden.Count -or $fixture.removed.Count -ne 3 -or ($failed | ConvertTo-Json -Depth 16).Contains('child-log-secret-sentinel')) { throw 'Invalid Chromium evidence passed or leaked child output' }
    $Scenario = 'normal'
    Assert-Throws { Invoke-SpikeRun 1>$null } 'disconnect on connected-preflight branch'
    $fixture.branch = 'refs/heads/codex/t00-offline-spike'; $Scenario = 'connected-preflight'
    Assert-Throws { Invoke-SpikeRun 1>$null } 'connected preparation on offline spike branch'
    if ($fixture.launched.Count -ne 3 -or $fixture.forbidden.Count) { throw 'Cross-branch scenario advanced past its host guard' }
    $fixture.branch = 'refs/heads/codex/t00-preflight'
    $childResult.browser.sha256 = $browser.sha256
    $validBrowser = $childResult.browser.Clone()
    foreach ($field in @('version','executable','sha256','browser')) {
      $childResult.browser = $validBrowser.Clone()
      if ($field -eq 'browser') { $childResult.browser = @($validBrowser) }
      else { $childResult.browser[$field] = @($validBrowser[$field]) }
      $fixture.receipt.Clear()
      Assert-Throws { Invoke-SpikeRun 1>$null } "connected Chromium array in $field"
      $failed = $fixture.receipt['connected-preparation.json']
      if (!$failed -or $failed.pass -or $failed.browser -or $failed.before -or ($failed | ConvertTo-Json -Depth 16) -match 'extra-sentinel') { throw "Malformed Chromium $field produced child evidence" }
    }
    $fixture.parseError = $true; $fixture.receipt.Clear()
    Assert-Throws { Invoke-SpikeRun 1>$null } 'malformed connected JSON'
    $failed = $fixture.receipt['connected-preparation.json']
    if ($failed.error -cne 'Connected preparation receipt could not be read' -or $failed.before -or ($failed | ConvertTo-Json -Depth 16) -match 'extra-sentinel') { throw 'Malformed child JSON escaped error redaction' }
    $fixture.parseError = $false; $fixture.timeout = $true
    foreach ($stuck in @($false,$true)) {
      $fixture.stuck = $stuck; $fixture.kills = @(); $fixture.waits = @(); $fixture.receipt.Clear()
      Assert-Throws { Invoke-SpikeRun 1>$null } 'connected Chromium baseline timeout'
      $failed = $fixture.receipt['connected-preparation.json']
      if (!$failed -or $failed.pass -or $failed.before -or [bool]$failed.cleanupError -ne $stuck -or
          $fixture.kills.Count -ne 1 -or $fixture.kills[0] -ne $true -or $fixture.waits.Count -ne 2 -or $fixture.waits[1] -le 0) { throw 'Connected timeout did not terminate the owned process tree and check parent exit' }
    }
    $fixture.timeout = $false; $childResult.browser = $validBrowser.Clone()
    $childResult.Remove('rust'); $fixture.receipt.Clear()
    Assert-Throws { Invoke-SpikeRun 1>$null } 'connected preparation missing rust result'
    $failed = $fixture.receipt['connected-preparation.json']
    if (!$failed -or $failed.pass -or $failed.rust -or $failed.before -or $failed.browser -or ($failed | ConvertTo-Json -Depth 16) -match 'extra-sentinel') { throw 'Missing child Rust proof published partial connected receipt' }
    $childResult.rust = @{ exitCode = 1; untrusted = 'rust-secret-sentinel' }; $fixture.receipt.Clear()
    Assert-Throws { Invoke-SpikeRun 1>$null } 'connected preparation invalid rust result'
    $failed = $fixture.receipt['connected-preparation.json']
    if (!$failed -or $failed.pass -or $failed.rust -or $failed.before -or $failed.browser -or ($failed | ConvertTo-Json -Depth 16) -match 'rust-secret-sentinel|extra-sentinel') { throw 'Invalid child Rust proof leaked or published partial connected receipt' }
  } finally { $env:GITHUB_SHA = $oldSha }
}
Write-Output 'PASS hosted spike guards, recovery fences, deadline independence, immutable-path ACL checks and connected preparation (platform operations mocked)'
