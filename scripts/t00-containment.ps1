#requires -Version 7.5

if (-not ('T00Win32Job' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class T00Win32Job {
  public const int JobObjectBasicAccountingInformation = 1;
  public const int JobObjectBasicProcessIdList = 3;
  public const int JobObjectExtendedLimitInformation = 9;

  public const uint JOB_OBJECT_LIMIT_ACTIVE_PROCESS = 0x00000008u;
  public const uint JOB_OBJECT_LIMIT_JOB_MEMORY = 0x00000200u;
  public const uint JOB_OBJECT_LIMIT_BREAKAWAY_OK = 0x00000800u;
  public const uint JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK = 0x00001000u;
  public const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000u;

  public const uint PROCESS_TERMINATE = 0x0001u;
  public const uint PROCESS_SET_QUOTA = 0x0100u;
  public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000u;
  public const uint SYNCHRONIZE = 0x00100000u;
  public const uint DEFAULT_PROCESS_ACCESS = PROCESS_TERMINATE | PROCESS_SET_QUOTA | PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE;

  private const int ERROR_MORE_DATA = 234;

  [StructLayout(LayoutKind.Sequential)]
  public struct JOBOBJECT_BASIC_LIMIT_INFORMATION {
    public long PerProcessUserTimeLimit;
    public long PerJobUserTimeLimit;
    public uint LimitFlags;
    public UIntPtr MinimumWorkingSetSize;
    public UIntPtr MaximumWorkingSetSize;
    public uint ActiveProcessLimit;
    public UIntPtr Affinity;
    public uint PriorityClass;
    public uint SchedulingClass;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct IO_COUNTERS {
    public ulong ReadOperationCount;
    public ulong WriteOperationCount;
    public ulong OtherOperationCount;
    public ulong ReadTransferCount;
    public ulong WriteTransferCount;
    public ulong OtherTransferCount;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION {
    public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
    public IO_COUNTERS IoInfo;
    public UIntPtr ProcessMemoryLimit;
    public UIntPtr JobMemoryLimit;
    public UIntPtr PeakProcessMemoryUsed;
    public UIntPtr PeakJobMemoryUsed;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct JOBOBJECT_BASIC_ACCOUNTING_INFORMATION {
    public long TotalUserTime;
    public long TotalKernelTime;
    public long ThisPeriodTotalUserTime;
    public long ThisPeriodTotalKernelTime;
    public uint TotalPageFaultCount;
    public uint TotalProcesses;
    public uint ActiveProcesses;
    public uint TotalTerminatedProcesses;
  }

  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  public static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string lpName);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool SetInformationJobObject(
    IntPtr hJob,
    int JobObjectInfoClass,
    IntPtr lpJobObjectInfo,
    uint cbJobObjectInfoLength);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool QueryInformationJobObject(
    IntPtr hJob,
    int JobObjectInfoClass,
    IntPtr lpJobObjectInfo,
    uint cbJobObjectInfoLength,
    out uint lpReturnLength);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool IsProcessInJob(IntPtr ProcessHandle, IntPtr JobHandle, out bool Result);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool CloseHandle(IntPtr hObject);

  public static void ConfigureExtendedLimits(
    IntPtr hJob,
    uint limitFlags,
    uint activeProcessLimit,
    ulong jobMemoryLimitBytes) {
    if ((limitFlags & (JOB_OBJECT_LIMIT_BREAKAWAY_OK | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK)) != 0) {
      throw new ArgumentException("Breakaway flags are strictly forbidden on containment jobs.");
    }
    var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
    info.BasicLimitInformation.LimitFlags = limitFlags;
    info.BasicLimitInformation.ActiveProcessLimit = activeProcessLimit;
    info.JobMemoryLimit = new UIntPtr(jobMemoryLimitBytes);

    int size = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
    IntPtr ptr = Marshal.AllocHGlobal(size);
    try {
      Marshal.StructureToPtr(info, ptr, false);
      if (!SetInformationJobObject(hJob, JobObjectExtendedLimitInformation, ptr, (uint)size)) {
        throw new Win32Exception(Marshal.GetLastWin32Error(), "SetInformationJobObject failed.");
      }
    } finally {
      Marshal.FreeHGlobal(ptr);
    }
  }

  public static JOBOBJECT_BASIC_ACCOUNTING_INFORMATION QueryAccounting(IntPtr hJob) {
    int size = Marshal.SizeOf<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>();
    IntPtr ptr = Marshal.AllocHGlobal(size);
    try {
      uint retLen;
      if (!QueryInformationJobObject(hJob, JobObjectBasicAccountingInformation, ptr, (uint)size, out retLen)) {
        throw new Win32Exception(Marshal.GetLastWin32Error(), "QueryInformationJobObject(BasicAccounting) failed.");
      }
      return Marshal.PtrToStructure<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>(ptr);
    } finally {
      Marshal.FreeHGlobal(ptr);
    }
  }

  public static JOBOBJECT_EXTENDED_LIMIT_INFORMATION QueryExtendedLimits(IntPtr hJob) {
    int size = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
    IntPtr ptr = Marshal.AllocHGlobal(size);
    try {
      uint retLen;
      if (!QueryInformationJobObject(hJob, JobObjectExtendedLimitInformation, ptr, (uint)size, out retLen)) {
        throw new Win32Exception(Marshal.GetLastWin32Error(), "QueryInformationJobObject(ExtendedLimit) failed.");
      }
      return Marshal.PtrToStructure<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>(ptr);
    } finally {
      Marshal.FreeHGlobal(ptr);
    }
  }

  public static int[] QueryProcessIds(IntPtr hJob) {
    int capacity = 128;
    for (int attempt = 0; attempt < 5; attempt++) {
      int size = 8 + capacity * IntPtr.Size;
      IntPtr ptr = Marshal.AllocHGlobal(size);
      try {
        uint retLen;
        bool ok = QueryInformationJobObject(hJob, JobObjectBasicProcessIdList, ptr, (uint)size, out retLen);
        int err = Marshal.GetLastWin32Error();
        if (ok) {
          uint inList = (uint)Marshal.ReadInt32(ptr, 4);
          int count = (int)Math.Min(inList, (uint)capacity);
          int[] pids = new int[count];
          for (int i = 0; i < count; i++) {
            pids[i] = Marshal.ReadIntPtr(ptr, 8 + i * IntPtr.Size).ToInt32();
          }
          return pids;
        }
        if (err == ERROR_MORE_DATA) {
          uint assigned = (uint)Marshal.ReadInt32(ptr, 0);
          capacity = Math.Max(capacity * 2, (int)assigned + 16);
          continue;
        }
        throw new Win32Exception(err, "QueryInformationJobObject(BasicProcessIdList) failed.");
      } finally {
        Marshal.FreeHGlobal(ptr);
      }
    }
    throw new InvalidOperationException("Exceeded retries querying JobObjectBasicProcessIdList.");
  }
}
'@
}

function Get-T00ContainmentIdentity {
  param($Identity, [int]$ProcessId = 0, [long]$StartTicks = 0)
  if ($null -ne $Identity) {
    $idVal = if ($Identity -is [Collections.IDictionary]) { $Identity['id'] } else { $Identity.id }
    $startVal = if ($Identity -is [Collections.IDictionary]) { $Identity['start'] } else { $Identity.start }
    if ($null -eq $idVal -or $null -eq $startVal) {
      throw 'Containment identity must provide id and start properties.'
    }
    $ProcessId = [int]$idVal
    $StartTicks = [long]$startVal
  }
  if ($ProcessId -le 0 -or $StartTicks -le 0) {
    throw "Invalid containment process identity (id=$ProcessId, start=$StartTicks)."
  }
  return @{ id = $ProcessId; start = $StartTicks }
}

function Get-T00ContainmentSnapshot {
  param([Parameter(Mandatory)]$Job)
  if ($null -eq $Job -or $Job.closed -or $Job.jobHandle -eq [IntPtr]::Zero) {
    throw 'Containment job handle is closed or invalid.'
  }
  $accounting = [T00Win32Job]::QueryAccounting($Job.jobHandle)
  $extended = [T00Win32Job]::QueryExtendedLimits($Job.jobHandle)
  $pids = @([T00Win32Job]::QueryProcessIds($Job.jobHandle))
  return @{
    activeProcesses          = [int]$accounting.ActiveProcesses
    totalProcesses           = [int]$accounting.TotalProcesses
    totalTerminatedProcesses = [int]$accounting.TotalTerminatedProcesses
    processIds               = $pids
    peakJobMemoryBytes       = [int64]$extended.PeakJobMemoryUsed.ToUInt64()
    peakProcessMemoryBytes   = [int64]$extended.PeakProcessMemoryUsed.ToUInt64()
  }
}

function New-T00ContainmentJob {
  [CmdletBinding()]
  param(
    [Parameter(Position = 0)]$Identity,
    [int]$ProcessId = 0,
    [long]$StartTicks = 0,
    [ValidateRange(1, 65535)][int]$ActiveProcessLimit = 128,
    [Alias('JobMemoryLimit')]
    [ValidateRange(1048576, [int64]::MaxValue)][int64]$JobMemoryLimitBytes = 6442450944,
    [string]$Name = $null
  )
  $resolved = Get-T00ContainmentIdentity -Identity $Identity -ProcessId $ProcessId -StartTicks $StartTicks
  $targetPid = [int]$resolved.id
  $expectedStart = [long]$resolved.start

  $limitFlags = (
    [T00Win32Job]::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE -bor
    [T00Win32Job]::JOB_OBJECT_LIMIT_ACTIVE_PROCESS -bor
    [T00Win32Job]::JOB_OBJECT_LIMIT_JOB_MEMORY
  )
  if (($limitFlags -band ([T00Win32Job]::JOB_OBJECT_LIMIT_BREAKAWAY_OK -bor [T00Win32Job]::JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK)) -ne 0) {
    throw 'Breakaway flags are prohibited on T00 containment jobs.'
  }

  $proc = $null
  $procHandle = [IntPtr]::Zero
  $jobHandle = [IntPtr]::Zero
  try {
    try {
      $proc = [Diagnostics.Process]::GetProcessById($targetPid)
    } catch {
      throw "Target process $targetPid does not exist."
    }
    if ($proc.HasExited) {
      throw "Target process $targetPid already exited before containment attach."
    }
    if ($proc.StartTime.ToUniversalTime().Ticks -ne $expectedStart) {
      throw "Target PID $targetPid was reused (StartTime mismatch)."
    }

    $procHandle = [T00Win32Job]::OpenProcess([T00Win32Job]::DEFAULT_PROCESS_ACCESS, $false, [uint32]$targetPid)
    if ($procHandle -eq [IntPtr]::Zero) {
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      throw ([ComponentModel.Win32Exception]::new($err, "OpenProcess failed for PID $targetPid"))
    }
    # Re-verify while holding $proc so PID reuse between GetProcessById and OpenProcess is impossible.
    if ($proc.HasExited -or $proc.StartTime.ToUniversalTime().Ticks -ne $expectedStart) {
      throw "Target PID $targetPid exited or changed during OpenProcess."
    }

    $jobName = if ([string]::IsNullOrWhiteSpace($Name)) { $null } else { $Name }
    $jobHandle = [T00Win32Job]::CreateJobObjectW([IntPtr]::Zero, $jobName)
    if ($jobHandle -eq [IntPtr]::Zero) {
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      throw ([ComponentModel.Win32Exception]::new($err, 'CreateJobObjectW failed'))
    }

    [T00Win32Job]::ConfigureExtendedLimits($jobHandle, [uint32]$limitFlags, [uint32]$ActiveProcessLimit, [uint64]$JobMemoryLimitBytes)

    if (-not [T00Win32Job]::AssignProcessToJobObject($jobHandle, $procHandle)) {
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      throw ([ComponentModel.Win32Exception]::new($err, "AssignProcessToJobObject failed for PID $targetPid"))
    }

    $inJob = $false
    if (-not [T00Win32Job]::IsProcessInJob($procHandle, $jobHandle, [ref]$inJob)) {
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      throw ([ComponentModel.Win32Exception]::new($err, "IsProcessInJob failed for PID $targetPid"))
    }
    if (-not $inJob) {
      throw "Process $targetPid was not confirmed inside containment Job Object."
    }

    $limits = [ordered]@{
      limitFlags          = ('0x{0:X4}' -f $limitFlags)
      limitFlagsValue     = [int]$limitFlags
      killOnJobClose      = $true
      activeProcessLimit  = [int]$ActiveProcessLimit
      jobMemoryLimitBytes = [int64]$JobMemoryLimitBytes
      breakawayAllowed    = $false
    }
    $jobObj = [ordered]@{
      jobHandle          = $jobHandle
      closed             = $false
      targetPid          = $targetPid
      targetStartTicks   = $expectedStart
      isProcessInJob     = $true
      activeProcesses    = 0
      totalProcesses     = 0
      processIds         = @()
      peakJobMemoryBytes = [int64]0
      limits             = $limits
      snapshot           = $null
    }
    $snap = Get-T00ContainmentSnapshot -Job $jobObj
    $jobObj.activeProcesses = $snap.activeProcesses
    $jobObj.totalProcesses = $snap.totalProcesses
    $jobObj.processIds = $snap.processIds
    $jobObj.peakJobMemoryBytes = $snap.peakJobMemoryBytes
    $jobObj.snapshot = $snap
    $jobHandle = [IntPtr]::Zero # ownership transferred to returned object
    return $jobObj
  } catch {
    if ($jobHandle -ne [IntPtr]::Zero) {
      [T00Win32Job]::CloseHandle($jobHandle) | Out-Null
    }
    throw
  } finally {
    if ($procHandle -ne [IntPtr]::Zero) {
      [T00Win32Job]::CloseHandle($procHandle) | Out-Null
    }
    if ($null -ne $proc) {
      $proc.Dispose()
    }
  }
}

function Test-T00ObservedPidExited {
  param([int]$ProcessId, [long]$KnownStartTicks = 0)
  $p = $null
  try {
    $p = [Diagnostics.Process]::GetProcessById($ProcessId)
    if ($p.HasExited) { return $true }
    if ($KnownStartTicks -gt 0 -and $p.StartTime.ToUniversalTime().Ticks -ne $KnownStartTicks) {
      return $true
    }
    return $false
  } catch {
    return $true
  } finally {
    if ($null -ne $p) { $p.Dispose() }
  }
}

function Stop-T00ContainmentJob {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Job,
    [switch]$RequireForce,
    [ValidateRange(50, 60000)][int]$TimeoutMs = 5000
  )
  if ($null -eq $Job -or $Job.closed -or $Job.jobHandle -eq [IntPtr]::Zero) {
    throw 'Cannot stop a null or closed containment job.'
  }

  $observed = [Collections.Generic.HashSet[int]]::new()
  $startTicksByPid = @{}
  if ($Job.targetPid -gt 0) {
    $null = $observed.Add([int]$Job.targetPid)
    if ($Job.targetStartTicks -gt 0) { $startTicksByPid[[int]$Job.targetPid] = [long]$Job.targetStartTicks }
  }
  foreach ($initialPid in @($Job.processIds)) {
    if ($initialPid -gt 0) { $null = $observed.Add([int]$initialPid) }
  }

  $recordPids = {
    param([int[]]$PidList)
    foreach ($p in @($PidList)) {
      if ($p -le 0) { continue }
      $null = $observed.Add($p)
      if (-not $startTicksByPid.ContainsKey($p)) {
        $procObj = $null
        try {
          $procObj = [Diagnostics.Process]::GetProcessById($p)
          if (-not $procObj.HasExited) {
            $startTicksByPid[$p] = $procObj.StartTime.ToUniversalTime().Ticks
          }
        } catch {} finally {
          if ($null -ne $procObj) { $procObj.Dispose() }
        }
      }
    }
  }

  $before = Get-T00ContainmentSnapshot -Job $Job
  & $recordPids $before.processIds

  $anyBeforeLive = $false
  foreach ($p in $observed) {
    $known = if ($startTicksByPid.ContainsKey($p)) { [long]$startTicksByPid[$p] } else { [long]0 }
    if (-not (Test-T00ObservedPidExited -ProcessId $p -KnownStartTicks $known)) {
      $anyBeforeLive = $true
      break
    }
  }

  $terminated = $false
  if ($RequireForce -or $before.activeProcesses -gt 0 -or $anyBeforeLive) {
    if (-not [T00Win32Job]::TerminateJobObject($Job.jobHandle, 1)) {
      $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
      throw ([ComponentModel.Win32Exception]::new($err, 'TerminateJobObject failed'))
    }
    $terminated = $true
  }

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $snap = $before
  $remainingPids = @()
  $allExited = $false

  while ($true) {
    $snap = Get-T00ContainmentSnapshot -Job $Job
    & $recordPids $snap.processIds

    $liveList = [Collections.Generic.List[int]]::new()
    foreach ($p in $observed) {
      $known = if ($startTicksByPid.ContainsKey($p)) { [long]$startTicksByPid[$p] } else { [long]0 }
      if (($p -in $snap.processIds) -or (-not (Test-T00ObservedPidExited -ProcessId $p -KnownStartTicks $known))) {
        $liveList.Add($p)
      }
    }
    $remainingPids = @($liveList | Sort-Object)
    $allExited = ($snap.activeProcesses -eq 0) -and ($remainingPids.Count -eq 0)
    if ($allExited -or $sw.ElapsedMilliseconds -ge $TimeoutMs) {
      break
    }
    Start-Sleep -Milliseconds 25
  }

  $sortedObserved = @($observed | Sort-Object)
  return [ordered]@{
    terminated               = [bool]$terminated
    activeProcessesAfter     = [int]$snap.activeProcesses
    totalProcesses           = [int]$snap.totalProcesses
    totalTerminatedProcesses = [int]$snap.totalTerminatedProcesses
    peakJobMemoryBytes       = [int64]$snap.peakJobMemoryBytes
    observedChildPids        = $sortedObserved
    remainingPids            = $remainingPids
    allExited                = [bool]$allExited
    limits                   = $Job.limits
  }
}

function Close-T00ContainmentJob {
  [CmdletBinding()]
  param($Job)
  if ($null -eq $Job -or $Job.closed) { return }
  if ($Job.jobHandle -ne [IntPtr]::Zero) {
    [T00Win32Job]::CloseHandle($Job.jobHandle) | Out-Null
    $Job.jobHandle = [IntPtr]::Zero
  }
  $Job.closed = $true
}
