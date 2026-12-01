#requires -Version 7.5
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../scripts/ci.ps1"
$candidate = (Get-Command node.exe).Source
$artifact = @{reason='compiler-artifact'; target=@{name='contract-server'; kind=@('test')}; executable=$candidate} | ConvertTo-Json -Compress
if ((Get-CargoExecutable @($artifact) 'contract-server' 'test') -cne $candidate) { throw 'Wrong test executable' }
foreach ($rows in @(@('invalid-json'), @('{}'), @($artifact, $artifact), @(($artifact.Replace($candidate.Replace('\', '\\'), 'Z:/missing-contract.exe'))))) {
  $rejected = $false
  try { Get-CargoExecutable $rows 'contract-server' 'test' | Out-Null } catch { $rejected = $true }
  if (!$rejected) { throw 'Invalid Cargo artifact was accepted' }
}
$temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item -ItemType Directory $temp | Out-Null
$savedGitEnvironment = @{}
try {
  # Git hooks can export paths that override even an explicit git -C.
  foreach ($key in $gitRepositorySelectors) {
    if (Test-Path -LiteralPath "Env:$key") {
      $savedGitEnvironment[$key] = (Get-Item -LiteralPath "Env:$key").Value
      Remove-Item -LiteralPath "Env:$key"
    }
  }
  $script:Output = $temp
  foreach ($key in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE')) {
    $rejectedOutput = Join-Path $temp "rejected-$key"
    Set-Item -LiteralPath "Env:$key" -Value 'fixture-selector'
    try {
      $failure = ''
      try { & "$PSScriptRoot/../scripts/ci.ps1" -Suite hardware -Output $rejectedOutput }
      catch { $failure = $_.Exception.Message }
      if ($failure -cne "CI requires $key to be unset to verify this checkout" -or
          (Test-Path -LiteralPath $rejectedOutput) -or [Environment]::GetEnvironmentVariable($key) -cne 'fixture-selector') {
        throw "CI did not reject $key before creating evidence or changed the caller environment"
      }
    } finally { Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue }
  }
  $script:phases = [Collections.Generic.List[object]]::new()
  $rejected = $false
  try { Invoke-Phase 'failing-fixture' 'node' @('-e', 'process.exit(17)') } catch { $rejected = $true }
  if (!$rejected -or $script:phases[0].exitCode -ne 17) { throw 'Failed command did not fail the gate' }

  $repo = New-Item -ItemType Directory (Join-Path $temp 'unicode-repo')
  Push-Location -LiteralPath $repo.FullName
  try {
    git init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize Unicode source fixture' }
    git config core.quotePath true
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure Unicode source fixture' }
    $name = 'cấu-hình[1].txt'
    $decomposed = $name.Normalize([Text.NormalizationForm]::FormD)
    Set-Content -LiteralPath $name -Value 'unicode source'
    Set-Content -LiteralPath $decomposed -Value 'decomposed source'
    $previousEncoding = [Console]::OutputEncoding
    try {
      [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(1252)
      $entries = @(Get-Sources)
      if ([Console]::OutputEncoding.CodePage -ne 1252) { throw 'Git enumeration changed the console encoding' }
    } finally { [Console]::OutputEncoding = $previousEncoding }
    if ($entries.Count -ne 2) { throw 'Git source manifest merged distinct Unicode filenames' }
    foreach ($expected in @($name, $decomposed)) {
      $match = @($entries | Where-Object { $_.path.Equals($expected, [StringComparison]::Ordinal) })
      if ($match.Count -ne 1 -or $match[0].sha256 -cne (Get-FileHash -LiteralPath $expected).Hash.ToLowerInvariant()) {
        throw 'Git source manifest lost the literal Unicode filename or its hash'
      }
    }
  } finally { Pop-Location }

  & {
    $savedSelectors = @{}
    $probe = @{inspected = $false}
    try {
      foreach ($key in $gitRepositorySelectors) {
        if (Test-Path -LiteralPath "Env:$key") { $savedSelectors[$key] = (Get-Item -LiteralPath "Env:$key").Value }
        Set-Item -LiteralPath "Env:$key" -Value "fixture-$key"
      }
      function git {
        if ($args[0] -ne 'init') { throw 'Unexpected Git operation before fixture initialization' }
        foreach ($key in $gitRepositorySelectors) {
          if (Test-Path -LiteralPath "Env:$key") { throw "Fixture git init inherited $key" }
        }
        $probe.inspected = $true
        throw 'Git environment inspection complete'
      }
      # Stop the nested run before it can reach this probe, while running its real cleanup.
      try { & $PSCommandPath } catch { if ($_.Exception.Message -cne 'Git environment inspection complete') { throw } }
      if (!$probe.inspected) { throw 'Fixture Git environment was not inspected' }
      foreach ($key in $gitRepositorySelectors) {
        if ([Environment]::GetEnvironmentVariable($key) -cne "fixture-$key") {
          throw "Fixture did not restore $key after error"
        }
      }
    } finally {
      foreach ($key in $gitRepositorySelectors) {
        if ($savedSelectors.ContainsKey($key)) { Set-Item -LiteralPath "Env:$key" -Value $savedSelectors[$key] }
        else { Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue }
      }
    }
  }

  Push-Location "$PSScriptRoot/.."
  try {
    $sources = @(Get-Sources)
    $previousEncoding = [Console]::OutputEncoding
    try {
      [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
      $paths = (git ls-files -z -c --others --exclude-standard).TrimEnd([char]0).Split([char]0)
    } finally { [Console]::OutputEncoding = $previousEncoding }
    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $paths = [Linq.Enumerable]::Distinct[string]($paths)
    if ($LASTEXITCODE -ne 0 -or !$paths.Count -or ![string]::Equals(($sources.path -join "`n"), ($paths -join "`n"), [StringComparison]::Ordinal)) {
      throw 'Source manifest is missing paths or is not in deterministic order'
    }
    foreach ($source in $sources) {
      if ($source.sha256 -cne (Get-FileHash -LiteralPath $source.path -Algorithm SHA256).Hash.ToLowerInvariant()) {
        throw "Source manifest has an incorrect hash for $($source.path)"
      }
    }

    $failures = [Collections.Generic.List[string]]::new()
    $oldGitDir = $env:GIT_DIR
    try {
      $env:GIT_DIR = Join-Path $temp 'missing-git-directory'
      $rejected = $false
      try { Get-Sources 2>$null | Out-Null } catch { $rejected = $true }
      if (!$rejected) { $failures.Add('invalid GIT_DIR was accepted') }
    } finally { $env:GIT_DIR = $oldGitDir }

    $global:ciRunnerGit = (Get-Command git.exe).Source
    $global:ciRunnerGitMode = 'real'
    $global:ciRunnerVersionTool = ''
    $global:ciRunnerVersionMode = ''
    $global:ciRunnerMissingSource = "ci-runner-missing-$([guid]::NewGuid()).txt"
    function git {
      if ($args[0] -eq 'ls-files') {
        switch ($global:ciRunnerGitMode) {
          'fail' { $global:LASTEXITCODE = 17; return }
          'partial' { $global:LASTEXITCODE = 17; "README.md`0"; return }
          'empty' { $global:LASTEXITCODE = 0; return }
          'missing' { $global:LASTEXITCODE = 0; "README.md`0$global:ciRunnerMissingSource`0"; return }
          'fixture' { $global:LASTEXITCODE = 0; "README.md`0"; return }
          'rename' { $global:LASTEXITCODE = 0; $global:ciRunnerRenamePaths.Dequeue() + [char]0; return }
        }
      }
      if ($args[0] -eq 'rev-parse' -and $global:ciRunnerVersionTool -eq 'git') {
        if ($global:ciRunnerVersionMode -eq 'exit') { $global:LASTEXITCODE = 17; 'partial' }
        else { $global:LASTEXITCODE = 0 }
        return
      }
      & $global:ciRunnerGit @args
    }
    foreach ($mode in @('fail', 'partial', 'empty', 'missing')) {
      $global:ciRunnerGitMode = $mode
      $rejected = $false
      try { Get-Sources | Out-Null } catch { $rejected = $true }
      if (!$rejected) { $failures.Add("Git $mode enumeration was accepted") }
    }

    function Write-FakeVersion([string]$tool, [object[]]$arguments) {
      if ($arguments[0] -eq '--version' -and $global:ciRunnerVersionTool -eq $tool) {
        if ($global:ciRunnerVersionMode -eq 'exit') { $global:LASTEXITCODE = 17; 'partial' }
        else { $global:LASTEXITCODE = 0 }
      } else { $global:LASTEXITCODE = 0; 'fixture-version' }
    }
    function node { Write-FakeVersion 'node' $args }
    function npm { Write-FakeVersion 'npm' $args }
    function rustc { Write-FakeVersion 'rustc' $args }
    function cargo {
      if ($args[0] -eq 'build') {
        $global:LASTEXITCODE = 0
        if ($args -contains '--message-format=json') { $global:ciReleaseRows }
      } elseif ($args -contains 'contract-server') { $global:LASTEXITCODE = 0; $artifact }
      else { Write-FakeVersion 'cargo' $args }
    }
    $global:ciRunnerGitMode = 'fixture'
    foreach ($tool in @('git', 'node', 'npm', 'rustc', 'cargo')) {
      foreach ($mode in @('exit', 'empty')) {
        $global:ciRunnerVersionTool = $tool
        $global:ciRunnerVersionMode = $mode
        $output = Join-Path $temp "version-$tool-$mode"
        $failure = ''
        try { & "$PSScriptRoot/../scripts/ci.ps1" -Suite hardware -Output $output | Out-Null } catch { $failure = $_.Exception.Message }
        if ($failure -notlike "$tool *" -or !(Test-Path -LiteralPath (Join-Path $output 'source-before.json')) -or (Test-Path -LiteralPath (Join-Path $output 'receipt.json'))) {
          $failures.Add("$tool $mode version metadata was accepted or produced a receipt")
        }
      }
    }
    $global:ciRunnerGitMode = 'rename'
    $global:ciRunnerVersionTool = ''
    $global:ciRunnerRenamePaths = [Collections.Generic.Queue[string]]::new()
    foreach ($filename in @($name, $decomposed)) {
      $file = Join-Path $repo.FullName $filename
      Set-Content -LiteralPath $file -Value 'unchanged bytes'
      $global:ciRunnerRenamePaths.Enqueue($file)
    }
    $output = Join-Path $temp 'renamed-source'
    $failure = ''
    try { & "$PSScriptRoot/../scripts/ci.ps1" -Suite hardware -Output $output | Out-Null } catch { $failure = $_.Exception.Message }
    $receipt = Get-Content -LiteralPath (Join-Path $output 'receipt.json') -Raw | ConvertFrom-Json
    if ($failure -ne 'Source changed during CI verification' -or $receipt.sourceStable -ne $false) {
      $failures.Add('A source renamed between NFC and NFD with unchanged bytes was accepted')
    }
    $global:ciRunnerGitMode = 'fixture'
    function pwsh { $global:LASTEXITCODE = 0 }
    $fixtureScripts = New-Item -ItemType Directory (Join-Path $repo.FullName 'scripts')
    $fixtureRunner = Join-Path $fixtureScripts.FullName 'ci.ps1'
    Copy-Item -LiteralPath "$PSScriptRoot/../scripts/ci.ps1" -Destination $fixtureRunner
    Set-Content -LiteralPath (Join-Path $repo.FullName 'README.md') -Value 'fixture'
    git -C $repo.FullName config --local commit.gpgsign true
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure signing for release fixture' }
    git -C $repo.FullName config --local gpg.program (Join-Path $temp 'unavailable-signer.exe')
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure the release fixture signer' }
    git -C $repo.FullName -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit --quiet --allow-empty -m fixture
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize release fixture HEAD' }
    $defaultRelease = New-Item -ItemType Directory (Join-Path $repo.FullName 'bridge/rust/target/release') -Force
    Set-Content -LiteralPath (Join-Path $defaultRelease.FullName 'razer-companion.exe') -Value 'stale'
    $actual = Join-Path $temp 'custom-release.exe'
    Set-Content -LiteralPath $actual -Value 'current'
    $release = @{reason='compiler-artifact'; target=@{name='razer-companion'; kind=@('bin')}; executable=$actual} | ConvertTo-Json -Compress
    foreach ($case in @('current', 'missing', 'wrong-name', 'wrong-kind', 'duplicate')) {
      $global:ciReleaseRows = switch ($case) {
        'current' { $artifact; $release }
        'missing' { '{}' }
        'wrong-name' { $release.Replace('razer-companion', 'other-target') }
        'wrong-kind' { $release.Replace('"bin"', '"test"') }
        'duplicate' { $release; $release }
      }
      $output = Join-Path $temp "release-$case"
      $failure = ''
      try { & $fixtureRunner -Suite core -Output $output | Out-Null } catch { $failure = $_.Exception.Message }
      $receiptPath = Join-Path $output 'production-binary.json'
      if ($case -eq 'current') {
        if ($failure -or !(Test-Path -LiteralPath $receiptPath) -or
            (Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json).Hash -cne (Get-FileHash -LiteralPath $actual).Hash) {
          $failures.Add("Receipt missed the executable reported by Cargo ($failure)")
        }
      } elseif ($failure -notlike '*razer-companion*' -or (Test-Path -LiteralPath $receiptPath)) {
        $failures.Add("Invalid $case release evidence was accepted ($failure)")
      }
    }
    if ($failures.Count) { throw ($failures -join '; ') }
  } finally { Pop-Location }
} finally {
  foreach ($key in $savedGitEnvironment.Keys) { Set-Item -LiteralPath "Env:$key" -Value $savedGitEnvironment[$key] }
  Remove-Item -LiteralPath $temp -Recurse -Force
}
Write-Output 'PASS Cargo artifact, command, source evidence, and version metadata gates'
& "$PSScriptRoot/ci-network-check.ps1"
