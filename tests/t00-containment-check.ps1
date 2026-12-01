#requires -Version 7.5
$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '../scripts/t00-containment.ps1'
if (!(Test-Path -LiteralPath $modulePath)) {
  throw "Missing containment module: $modulePath"
}
. $modulePath

function Assert-True([bool]$Condition, [string]$Message) {
  if (!$Condition) { throw "Assertion failed: $Message" }
}

function Assert-Throws([scriptblock]$Action, [string]$Name) {
  $threw = $false
  try { & $Action } catch { $threw = $true }
  if (!$threw) { throw "Expected exception was not thrown: $Name" }
}

function Wait-ForFile([string]$Path, [int]$TimeoutMs = 30000, $Process = $null) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while (!(Test-Path -LiteralPath $Path)) {
    if ($Process -and $Process.HasExited) {
      throw "Child process exited (code=$($Process.ExitCode)) before creating: $Path"
    }
    if ($sw.ElapsedMilliseconds -gt $TimeoutMs) {
      throw "Timed out waiting for file: $Path"
    }
    Start-Sleep -Milliseconds 25
  }
}

function Read-JsonFile([string]$Path) {
  Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
}

$pwshExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($pwshExe)) {
  $pwshExe = (Get-Command pwsh.exe -ErrorAction Stop).Source
}

$scratch = [IO.Directory]::CreateTempSubdirectory('t00-containment-check-')
try {
  Write-Host "[t00-containment-check] Scratch: $($scratch.FullName)"

  # ---------------------------------------------------------------------------
  # 1. Descendant tree kill test (child + detached grandchild) + anti-PID-reuse
  # ---------------------------------------------------------------------------
  $treeDir = Join-Path $scratch.FullName 'tree-kill'
  New-Item -ItemType Directory -Path $treeDir | Out-Null
  $goFlag = Join-Path $treeDir 'go.flag'
  $gcInfo = Join-Path $treeDir 'grandchild.json'
  $childScript = Join-Path $treeDir 'child.ps1'
  $gcScript = Join-Path $treeDir 'grandchild.ps1'

  @'
Start-Sleep -Seconds 120
'@ | Set-Content -LiteralPath $gcScript -Encoding UTF8

  @"
`$ErrorActionPreference = 'Stop'
while (!(Test-Path -LiteralPath '$goFlag')) { Start-Sleep -Milliseconds 20 }
`$psi = [Diagnostics.ProcessStartInfo]::new('$pwshExe')
`$psi.ArgumentList.Add('-NoProfile')
`$psi.ArgumentList.Add('-File')
`$psi.ArgumentList.Add('$gcScript')
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
`$gc = [Diagnostics.Process]::Start(`$psi)
@{ pid = `$gc.Id; start = `$gc.StartTime.ToUniversalTime().Ticks } | ConvertTo-Json | Set-Content -LiteralPath '$gcInfo' -Encoding UTF8
Start-Sleep -Seconds 120
"@ | Set-Content -LiteralPath $childScript -Encoding UTF8

  $childProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $childScript) -WindowStyle Hidden -PassThru
  $childIdentity = @{ id = $childProc.Id; start = $childProc.StartTime.ToUniversalTime().Ticks }

  # Verify anti-PID-reuse rejects mismatched StartTime ticks
  Assert-Throws {
    $bad = New-T00ContainmentJob -Identity @{ id = $childProc.Id; start = ($childIdentity.start + 12345) }
    Close-T00ContainmentJob -Job $bad
  } 'anti-PID-reuse mismatched StartTime'

  $job1 = New-T00ContainmentJob -Identity $childIdentity
  try {
    Assert-True ($job1.isProcessInJob -eq $true) 'Child must be in job (IsProcessInJob == $true)'
    Assert-True ($job1.limits.killOnJobClose -eq $true) 'KILL_ON_JOB_CLOSE must be enabled'
    Assert-True ($job1.limits.breakawayAllowed -eq $false) 'Breakaway flags must NEVER be set'
    Assert-True (($job1.limits.limitFlagsValue -band 0x1800) -eq 0) 'BREAKAWAY_OK / SILENT_BREAKAWAY_OK must be 0'
    Assert-True ($job1.limits.activeProcessLimit -eq 128) 'Default ActiveProcessLimit must be 128'
    Assert-True ($job1.limits.jobMemoryLimitBytes -eq 6442450944) 'Default JobMemoryLimit must be 6 GiB'
    Assert-True ($job1.activeProcesses -ge 1) 'Initial ActiveProcesses >= 1'

    'go' | Set-Content -LiteralPath $goFlag -Encoding UTF8
    Wait-ForFile $gcInfo
    $gcData = Read-JsonFile $gcInfo
    $gcProc = Get-Process -Id ([int]$gcData.pid) -ErrorAction Stop
    Assert-True ($gcProc.StartTime.ToUniversalTime().Ticks -eq [long]$gcData.start) 'Grandchild identity mismatch'
    Assert-True (!$childProc.HasExited -and !$gcProc.HasExited) 'Both child and detached grandchild must be alive before Stop-T00ContainmentJob'

    $receipt1 = Stop-T00ContainmentJob -Job $job1 -RequireForce
    Assert-True ($receipt1.terminated -eq $true) 'Stop-T00ContainmentJob must terminate tree'
    Assert-True ($receipt1.activeProcessesAfter -eq 0) "Expected activeProcessesAfter == 0, got $($receipt1.activeProcessesAfter)"
    Assert-True ($receipt1.allExited -eq $true) 'Expected allExited == $true'
    Assert-True ($receipt1.totalProcesses -ge 2) "Expected totalProcesses >= 2, got $($receipt1.totalProcesses)"
    Assert-True ([int]$childProc.Id -in @($receipt1.observedChildPids)) 'observedChildPids must include child PID'
    Assert-True ([int]$gcData.pid -in @($receipt1.observedChildPids)) 'observedChildPids must include grandchild PID'
    Assert-True ($receipt1.peakJobMemoryBytes -gt 0) "Expected peakJobMemoryBytes > 0, got $($receipt1.peakJobMemoryBytes)"
    $childProc.Refresh(); $gcProc.Refresh()
    Assert-True ($childProc.HasExited -and $gcProc.HasExited) 'Both child and detached grandchild must be exited'
  } finally {
    Close-T00ContainmentJob -Job $job1
    Close-T00ContainmentJob -Job $job1 # idempotent close check
    if ($childProc -and !$childProc.HasExited) { try { $childProc.Kill() } catch {} }
    if ($gcProc -and !$gcProc.HasExited) { try { $gcProc.Kill() } catch {} }
  }
  Write-Host "[PASS] 1. Descendant tree kill + anti-PID-reuse (totalProcesses=$($receipt1.totalProcesses), peakBytes=$($receipt1.peakJobMemoryBytes))"

  # ---------------------------------------------------------------------------
  # 1b. Non-forced Stop-T00ContainmentJob when parent exits but grandchild lingers
  # ---------------------------------------------------------------------------
  $lingerDir = Join-Path $scratch.FullName 'linger-kill'
  New-Item -ItemType Directory -Path $lingerDir | Out-Null
  $lingerGo = Join-Path $lingerDir 'go.flag'
  $lingerGcInfo = Join-Path $lingerDir 'grandchild.json'
  $lingerChildScript = Join-Path $lingerDir 'child.ps1'

  @"
`$ErrorActionPreference = 'Stop'
while (!(Test-Path -LiteralPath '$lingerGo')) { Start-Sleep -Milliseconds 20 }
`$psi = [Diagnostics.ProcessStartInfo]::new('$pwshExe')
`$psi.ArgumentList.Add('-NoProfile')
`$psi.ArgumentList.Add('-File')
`$psi.ArgumentList.Add('$gcScript')
`$psi.UseShellExecute = `$false
`$psi.CreateNoWindow = `$true
`$gc = [Diagnostics.Process]::Start(`$psi)
@{ pid = `$gc.Id; start = `$gc.StartTime.ToUniversalTime().Ticks } | ConvertTo-Json | Set-Content -LiteralPath '$lingerGcInfo' -Encoding UTF8
exit 0
"@ | Set-Content -LiteralPath $lingerChildScript -Encoding UTF8

  $lingerProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $lingerChildScript) -WindowStyle Hidden -PassThru
  $job1b = New-T00ContainmentJob -Identity @{ id = $lingerProc.Id; start = $lingerProc.StartTime.ToUniversalTime().Ticks }
  $lingerGcProc = $null
  try {
    'go' | Set-Content -LiteralPath $lingerGo -Encoding UTF8
    Wait-ForFile $lingerGcInfo
    $lingerGcData = Read-JsonFile $lingerGcInfo
    $lingerProc.WaitForExit(5000) | Out-Null
    Assert-True ($lingerProc.HasExited) 'Parent should have exited cleanly on its own'
    $lingerGcProc = Get-Process -Id ([int]$lingerGcData.pid) -ErrorAction Stop
    Assert-True (!$lingerGcProc.HasExited) 'Detached grandchild should still be alive before Stop-T00ContainmentJob'

    $receipt1b = Stop-T00ContainmentJob -Job $job1b
    Assert-True ($receipt1b.terminated -eq $true) 'Stop-T00ContainmentJob without -RequireForce must still terminate lingering grandchild'
    Assert-True ($receipt1b.activeProcessesAfter -eq 0) 'Linger test activeProcessesAfter must be 0'
    Assert-True ($receipt1b.allExited -eq $true) 'Linger test allExited must be $true'
    $lingerGcProc.Refresh()
    Assert-True ($lingerGcProc.HasExited) 'Detached grandchild must be dead after Stop-T00ContainmentJob'
  } finally {
    Close-T00ContainmentJob -Job $job1b
    if ($lingerProc -and !$lingerProc.HasExited) { try { $lingerProc.Kill() } catch {} }
    if ($lingerGcProc -and !$lingerGcProc.HasExited) { try { $lingerGcProc.Kill() } catch {} }
  }
  Write-Host "[PASS] 1b. Lingering detached grandchild killed even after parent exited (terminated=$($receipt1b.terminated))"

  # ---------------------------------------------------------------------------
  # 2. Anti-breakaway test (CREATE_BREAKAWAY_FROM_JOB = 0x01000000)
  # ---------------------------------------------------------------------------
  $brkDir = Join-Path $scratch.FullName 'breakaway'
  New-Item -ItemType Directory -Path $brkDir | Out-Null
  $brkGo = Join-Path $brkDir 'go.flag'
  $brkOut = Join-Path $brkDir 'result.json'
  $brkScript = Join-Path $brkDir 'breakaway.ps1'

  $brkCs = Join-Path $brkDir 'BreakawayProbe.cs'
  @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class BreakawayProbe {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct STARTUPINFO {
    public int cb;
    public IntPtr lpReserved;
    public IntPtr lpDesktop;
    public IntPtr lpTitle;
    public int dwX;
    public int dwY;
    public int dwXSize;
    public int dwYSize;
    public int dwXCountChars;
    public int dwYCountChars;
    public int dwFillAttribute;
    public int dwFlags;
    public short wShowWindow;
    public short cbReserved2;
    public IntPtr lpReserved2;
    public IntPtr hStdInput;
    public IntPtr hStdOutput;
    public IntPtr hStdError;
  }
  [StructLayout(LayoutKind.Sequential)]
  public struct PROCESS_INFORMATION {
    public IntPtr hProcess;
    public IntPtr hThread;
    public int dwProcessId;
    public int dwThreadId;
  }
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  private static extern bool CreateProcessW(
    string lpApplicationName,
    StringBuilder lpCommandLine,
    IntPtr lpProcessAttributes,
    IntPtr lpThreadAttributes,
    bool bInheritHandles,
    uint dwCreationFlags,
    IntPtr lpEnvironment,
    string lpCurrentDirectory,
    ref STARTUPINFO lpStartupInfo,
    out PROCESS_INFORMATION lpProcessInformation);

  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern bool CloseHandle(IntPtr hObject);

  public static int TrySpawn(string app, string cmdLine, uint flags, out int pid) {
    var si = new STARTUPINFO();
    si.cb = Marshal.SizeOf<STARTUPINFO>();
    PROCESS_INFORMATION pi;
    var sb = new StringBuilder(cmdLine);
    bool ok = CreateProcessW(app, sb, IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, null, ref si, out pi);
    int err = ok ? 0 : Marshal.GetLastWin32Error();
    pid = ok ? pi.dwProcessId : 0;
    if (ok) {
      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
    }
    return err;
  }
}
'@ | Set-Content -LiteralPath $brkCs -Encoding UTF8

  $brkScriptTemplate = @'
$ErrorActionPreference = 'Stop'
while (!(Test-Path -LiteralPath '__GO__')) { Start-Sleep -Milliseconds 20 }
Add-Type -Path '__CS__'
$normalPid = 0
$normalErr = [BreakawayProbe]::TrySpawn('__PWSH__', ('"' + '__PWSH__' + '" -NoProfile -Command "exit 0"'), 0, [ref]$normalPid)
$brkPid = 0
$brkErr = [BreakawayProbe]::TrySpawn('__PWSH__', ('"' + '__PWSH__' + '" -NoProfile -Command "Start-Sleep -Seconds 60"'), 0x01000000, [ref]$brkPid)
@{ normalErr = $normalErr; normalPid = $normalPid; created = ($brkErr -eq 0); lastError = $brkErr; pid = $brkPid } | ConvertTo-Json | Set-Content -LiteralPath '__OUT__' -Encoding UTF8
Start-Sleep -Seconds 30
'@
  $brkScriptText = $brkScriptTemplate.Replace('__GO__', $brkGo).Replace('__CS__', $brkCs).Replace('__PWSH__', $pwshExe).Replace('__OUT__', $brkOut)
  $brkScriptText | Set-Content -LiteralPath $brkScript -Encoding UTF8

  $brkProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $brkScript) -WindowStyle Hidden -PassThru
  $job2 = New-T00ContainmentJob -Identity @{ id = $brkProc.Id; start = $brkProc.StartTime.ToUniversalTime().Ticks }
  $escapedProc = $null
  try {
    'go' | Set-Content -LiteralPath $brkGo -Encoding UTF8
    Wait-ForFile $brkOut 30000 $brkProc
    $brkRes = Read-JsonFile $brkOut
    Assert-True ($brkRes.normalErr -eq 0) "Expected normal CreateProcessW inside job to succeed (err=0), got $($brkRes.normalErr)"
    if ($brkRes.created) {
      # Even if an outer nested job had silent breakaway, child must not escape OUR job
      $escapedProc = Get-Process -Id ([int]$brkRes.pid) -ErrorAction SilentlyContinue
      Assert-True ($null -ne $escapedProc) 'Breakaway reported created=true without live process'
      $inJob = [T00Win32Job]::IsProcessInJob($escapedProc.Handle, $job2.jobHandle)
      Assert-True ($inJob -eq $true) "Breakaway child PID $($brkRes.pid) escaped Job Object!"
    } else {
      Assert-True ($brkRes.lastError -eq 5) "Expected ERROR_ACCESS_DENIED (5) on CREATE_BREAKAWAY_FROM_JOB, got $($brkRes.lastError)"
    }
    $receipt2 = Stop-T00ContainmentJob -Job $job2 -RequireForce
    Assert-True ($receipt2.activeProcessesAfter -eq 0) 'Breakaway test activeProcessesAfter must be 0'
    Assert-True ($receipt2.allExited -eq $true) 'Breakaway test allExited must be $true'
    if ($escapedProc) {
      $escapedProc.Refresh()
      Assert-True ($escapedProc.HasExited) 'Breakaway child was not killed by Job Object'
    }
  } finally {
    Close-T00ContainmentJob -Job $job2
    if ($brkProc -and !$brkProc.HasExited) { try { $brkProc.Kill() } catch {} }
    if ($escapedProc -and !$escapedProc.HasExited) { try { $escapedProc.Kill() } catch {} }
  }
  Write-Host "[PASS] 2. Anti-breakaway enforced (created=$($brkRes.created), lastError=$($brkRes.lastError))"

  # ---------------------------------------------------------------------------
  # 3. ActiveProcessLimit = 3 enforcement without hanging harness
  # ---------------------------------------------------------------------------
  $limDir = Join-Path $scratch.FullName 'proc-limit'
  New-Item -ItemType Directory -Path $limDir | Out-Null
  $limGo = Join-Path $limDir 'go.flag'
  $limOut = Join-Path $limDir 'result.json'
  $limScript = Join-Path $limDir 'limit.ps1'

  @"
`$ErrorActionPreference = 'Stop'
while (!(Test-Path -LiteralPath '$limGo')) { Start-Sleep -Milliseconds 20 }
`$children = @()
for (`$i = 1; `$i -le 2; `$i++) {
  `$psi = [Diagnostics.ProcessStartInfo]::new('$pwshExe')
  `$psi.ArgumentList.Add('-NoProfile')
  `$psi.ArgumentList.Add('-Command')
  `$psi.ArgumentList.Add('Start-Sleep -Seconds 60')
  `$psi.UseShellExecute = `$false
  `$psi.CreateNoWindow = `$false
  `$children += [Diagnostics.Process]::Start(`$psi)
}
`$fourthBlocked = `$false
`$fourthError = ''
`$fourthHresult = 0
try {
  `$psi4 = [Diagnostics.ProcessStartInfo]::new('$pwshExe')
  `$psi4.ArgumentList.Add('-NoProfile')
  `$psi4.ArgumentList.Add('-Command')
  `$psi4.ArgumentList.Add('Start-Sleep -Seconds 60')
  `$psi4.UseShellExecute = `$false
  `$psi4.CreateNoWindow = `$false
  `$p4 = [Diagnostics.Process]::Start(`$psi4)
  try { `$p4.Kill() } catch {}
} catch {
  `$fourthBlocked = `$true
  `$fourthError = `$_.Exception.Message
  if (`$_.Exception.InnerException -is [ComponentModel.Win32Exception]) {
    `$fourthHresult = `$_.Exception.InnerException.NativeErrorCode
  } elseif (`$_.Exception -is [ComponentModel.Win32Exception]) {
    `$fourthHresult = `$_.Exception.NativeErrorCode
  }
}
@{
  spawnedCount = `$children.Count
  childPids = @(`$children | ForEach-Object Id)
  fourthBlocked = `$fourthBlocked
  fourthError = `$fourthError
  fourthNativeError = `$fourthHresult
} | ConvertTo-Json | Set-Content -LiteralPath '$limOut' -Encoding UTF8
Start-Sleep -Seconds 30
"@ | Set-Content -LiteralPath $limScript -Encoding UTF8

  $limProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $limScript) -WindowStyle Hidden -PassThru
  $job3 = New-T00ContainmentJob -Identity @{ id = $limProc.Id; start = $limProc.StartTime.ToUniversalTime().Ticks } -ActiveProcessLimit 3
  try {
    Assert-True ($job3.limits.activeProcessLimit -eq 3) 'ActiveProcessLimit must be configured to 3'
    'go' | Set-Content -LiteralPath $limGo -Encoding UTF8
    Wait-ForFile $limOut 20000
    $limRes = Read-JsonFile $limOut
    Assert-True ($limRes.spawnedCount -eq 2) "Expected 2 allowed child processes (total 3 with parent), got $($limRes.spawnedCount)"
    Assert-True ($limRes.fourthBlocked -eq $true) "4th process must be blocked by ActiveProcessLimit=3 (error=$($limRes.fourthError))"
    Assert-True ($limRes.fourthNativeError -eq 1816 -or $limRes.fourthError -match 'quota') "Expected ERROR_NOT_ENOUGH_QUOTA (1816), got native=$($limRes.fourthNativeError), err=$($limRes.fourthError)"
    $snapBefore3 = Get-T00ContainmentSnapshot -Job $job3
    $nonConhost3 = @($snapBefore3.processIds | Where-Object {
      try { (Get-Process -Id $_ -ErrorAction Stop).ProcessName -cne 'conhost' } catch { $false }
    })
    Assert-True ($nonConhost3.Count -le 3) "Non-conhost processes in Job must be <= 3, got $($nonConhost3.Count)"
    $receipt3 = Stop-T00ContainmentJob -Job $job3 -RequireForce
    Assert-True ($receipt3.activeProcessesAfter -eq 0) 'ActiveProcessLimit test activeProcessesAfter must be 0'
    Assert-True ($receipt3.allExited -eq $true) 'ActiveProcessLimit test allExited must be $true'
    Assert-True ($receipt3.totalProcesses -ge 3) "Expected totalProcesses >= 3, got $($receipt3.totalProcesses)"
  } finally {
    Close-T00ContainmentJob -Job $job3
    if ($limProc -and !$limProc.HasExited) { try { $limProc.Kill() } catch {} }
  }
  Write-Host "[PASS] 3. ActiveProcessLimit=3 enforced cleanly (totalProcesses=$($receipt3.totalProcesses), nativeErr=$($limRes.fourthNativeError))"

  # ---------------------------------------------------------------------------
  # 4. peakJobMemoryBytes > 0 accounting & JobMemoryLimit enforcement
  # ---------------------------------------------------------------------------
  $memDir = Join-Path $scratch.FullName 'mem-limit'
  New-Item -ItemType Directory -Path $memDir | Out-Null
  $memGo = Join-Path $memDir 'go.flag'
  $memOut = Join-Path $memDir 'result.json'
  $memScript = Join-Path $memDir 'mem.ps1'

  # Set JobMemoryLimit = 128 MiB; child attempts to commit 256 MiB in 16 MiB touched chunks
  $memLimitBytes = [int64](128 * 1024 * 1024)
  @"
`$ErrorActionPreference = 'Stop'
while (!(Test-Path -LiteralPath '$memGo')) { Start-Sleep -Milliseconds 20 }
`$chunks = [Collections.Generic.List[byte[]]]::new()
`$blocked = `$false
`$errType = ''
try {
  for (`$i = 0; `$i -lt 16; `$i++) {
    `$buf = [byte[]]::new(16 * 1024 * 1024)
    for (`$off = 0; `$off -lt `$buf.Length; `$off += 4096) { `$buf[`$off] = 1 }
    `$chunks.Add(`$buf)
  }
} catch {
  `$blocked = `$true
  `$errType = `$_.Exception.GetType().FullName
}
@{
  chunksAllocated = `$chunks.Count
  blocked = `$blocked
  errorType = `$errType
} | ConvertTo-Json | Set-Content -LiteralPath '$memOut' -Encoding UTF8
Start-Sleep -Seconds 30
"@ | Set-Content -LiteralPath $memScript -Encoding UTF8

  $memProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', $memScript) -WindowStyle Hidden -PassThru
  $job4 = New-T00ContainmentJob -Identity @{ id = $memProc.Id; start = $memProc.StartTime.ToUniversalTime().Ticks } -JobMemoryLimitBytes $memLimitBytes
  try {
    Assert-True ($job4.limits.jobMemoryLimitBytes -eq $memLimitBytes) 'JobMemoryLimitBytes must match configured limit'
    'go' | Set-Content -LiteralPath $memGo -Encoding UTF8
    $swMem = [Diagnostics.Stopwatch]::StartNew()
    while (!(Test-Path -LiteralPath $memOut) -and !$memProc.HasExited -and $swMem.ElapsedMilliseconds -lt 20000) {
      Start-Sleep -Milliseconds 25
    }
    $memBlocked = $false
    $memDetail = 'process-exited-on-oom'
    if (Test-Path -LiteralPath $memOut) {
      $memRes = Read-JsonFile $memOut
      $memBlocked = [bool]$memRes.blocked
      $memDetail = "chunks=$($memRes.chunksAllocated), err=$($memRes.errorType)"
    } elseif ($memProc.HasExited -and $memProc.ExitCode -ne 0) {
      $memBlocked = $true
      $memDetail = "exitCode=$($memProc.ExitCode)"
    }
    $receipt4 = Stop-T00ContainmentJob -Job $job4 -RequireForce
    Assert-True ($memBlocked) "Expected JobMemoryLimit ($memLimitBytes bytes) to block 256 MiB commit ($memDetail)"
    Assert-True ($receipt4.peakJobMemoryBytes -gt 0) "Expected peakJobMemoryBytes > 0, got $($receipt4.peakJobMemoryBytes)"
    Assert-True ($receipt4.peakJobMemoryBytes -le $memLimitBytes) "Expected peakJobMemoryBytes <= $memLimitBytes, got $($receipt4.peakJobMemoryBytes)"
    Assert-True ($receipt4.activeProcessesAfter -eq 0) 'Memory limit test activeProcessesAfter must be 0'
    Assert-True ($receipt4.allExited -eq $true) 'Memory limit test allExited must be $true'
  } finally {
    Close-T00ContainmentJob -Job $job4
    if ($memProc -and !$memProc.HasExited) { try { $memProc.Kill() } catch {} }
  }
  Write-Host "[PASS] 4. JobMemoryLimit enforced & accounted ($memDetail, peakBytes=$($receipt4.peakJobMemoryBytes), limit=$memLimitBytes)"

  # ---------------------------------------------------------------------------
  # 5. Idempotent dot-source, clean-exit non-forced receipt & KILL_ON_JOB_CLOSE
  # ---------------------------------------------------------------------------
  . $modulePath # second dot-source must not fail Add-Type
  $cleanDir = Join-Path $scratch.FullName 'clean-exit'
  New-Item -ItemType Directory -Path $cleanDir | Out-Null
  $cleanFlag = Join-Path $cleanDir 'done.flag'
  $cleanProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-Command', "while (!(Test-Path -LiteralPath '$cleanFlag')) { Start-Sleep -Milliseconds 20 }") -WindowStyle Hidden -PassThru
  $job5 = New-T00ContainmentJob -Identity @{ id = $cleanProc.Id; start = $cleanProc.StartTime.ToUniversalTime().Ticks }
  try {
    'done' | Set-Content -LiteralPath $cleanFlag -Encoding UTF8
    $cleanProc.WaitForExit(10000) | Out-Null
    $receipt5 = Stop-T00ContainmentJob -Job $job5
    Assert-True ($receipt5.terminated -eq $false) 'Clean exit without -RequireForce should report terminated=$false'
    Assert-True ($receipt5.activeProcessesAfter -eq 0) 'Clean exit activeProcessesAfter must be 0'
    Assert-True ($receipt5.allExited -eq $true) 'Clean exit allExited must be $true'
  } finally {
    Close-T00ContainmentJob -Job $job5
    if ($cleanProc -and !$cleanProc.HasExited) { try { $cleanProc.Kill() } catch {} }
  }

  $kocProc = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 60') -WindowStyle Hidden -PassThru
  $job6 = New-T00ContainmentJob -Identity @{ id = $kocProc.Id; start = $kocProc.StartTime.ToUniversalTime().Ticks }
  try {
    Assert-True (!$kocProc.HasExited) 'KILL_ON_JOB_CLOSE target must be alive before close'
    Close-T00ContainmentJob -Job $job6
    $exitedOnClose = $kocProc.WaitForExit(5000)
    Assert-True ($exitedOnClose -and $kocProc.HasExited) 'Closing Job handle must kill contained process via KILL_ON_JOB_CLOSE'
  } finally {
    Close-T00ContainmentJob -Job $job6
    if ($kocProc -and !$kocProc.HasExited) { try { $kocProc.Kill() } catch {} }
  }
  Write-Host '[PASS] 5. Idempotent dot-source, clean-exit receipt & KILL_ON_JOB_CLOSE verified'

  Write-Host '[t00-containment-check] ALL CHECKS PASSED'
} finally {
  try { [IO.Directory]::Delete($scratch.FullName, $true) } catch {}
}
