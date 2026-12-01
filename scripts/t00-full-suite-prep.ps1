#requires -Version 7.5
[CmdletBinding()]
param([switch]$SelfTest)
$ErrorActionPreference = 'Stop'

if (!(Get-Command Invoke-SpikeWithoutGitSelectors -ErrorAction SilentlyContinue)) {
  $script:t00GitSelectors = @('GIT_DIR','GIT_COMMON_DIR','GIT_WORK_TREE','GIT_IMPLICIT_WORK_TREE',
    'GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES','GIT_QUARANTINE_PATH',
    'GIT_NAMESPACE','GIT_PREFIX','GIT_SHALLOW_FILE','GIT_GRAFT_FILE','GIT_REPLACE_REF_BASE',
    'GIT_NO_REPLACE_OBJECTS','GIT_CEILING_DIRECTORIES','GIT_DISCOVERY_ACROSS_FILESYSTEM')
  function Invoke-SpikeWithoutGitSelectors([scriptblock]$Action) {
    $saved = @{}; foreach ($n in $script:t00GitSelectors) { if (Test-Path "Env:$n") { $saved[$n] = (Get-Item "Env:$n").Value; Remove-Item "Env:$n" } }
    try { & $Action } finally {
      foreach ($n in $script:t00GitSelectors) { if ($saved.ContainsKey($n)) { Set-Item "Env:$n" $saved[$n] } else { Remove-Item "Env:$n" -EA SilentlyContinue } }
    }
  }
}
if (!(Get-Command Assert-SpikeRegularPath -ErrorAction SilentlyContinue)) {
  function Assert-SpikeRegularPath($Path, [ValidateSet('File','Directory')][string]$Kind, [string]$Label) {
    if ([string]::IsNullOrWhiteSpace($Path) -or ![IO.Path]::IsPathFullyQualified($Path) -or $Path.StartsWith('\\') -or $Path -match '(^|[\\/])\.\.?($|[\\/])') { throw "Invalid $Label path" }
    $item = Get-Item -LiteralPath ([IO.Path]::GetFullPath($Path).TrimEnd('\','/')) -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unsafe $Label reparse point" }
    if (($Kind -eq 'Directory' -and !$item.PSIsContainer) -or ($Kind -eq 'File' -and $item.PSIsContainer)) { throw "$Label kind mismatch" }
    $item.FullName
  }
}
if (!(Get-Command Test-SpikeRelativeSubpath -ErrorAction SilentlyContinue)) {
  function Test-SpikeRelativeSubpath($Path, [string]$Label) {
    if ([string]::IsNullOrWhiteSpace($Path) -or [IO.Path]::IsPathRooted($Path) -or $Path.Contains(':')) { throw "Invalid $Label relative path" }
    $segs = $Path -split '[/\\]'
    foreach ($s in $segs) { if ([string]::IsNullOrWhiteSpace($s) -or $s -eq '.' -or $s -eq '..') { throw "Unsafe $Label segment" } }
    $segs -join '/'
  }
}
if (!(Get-Command Set-SpikeAcl -ErrorAction SilentlyContinue)) {
  function Set-SpikeAcl([string]$Path, [string]$Sid, [string]$Rights = 'ReadAndExecute') {
    $acl = [Security.AccessControl.DirectorySecurity]::new(); $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
    foreach ($e in @(@('S-1-5-18','FullControl'), @('S-1-5-32-544','FullControl'), @($Sid,$Rights))) {
      if ($e[0]) { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]$e[0], $e[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow')) }
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
  }
}
if (!(Get-Command Assert-SpikeSealed -ErrorAction SilentlyContinue)) {
  function Assert-SpikeSealed([string]$Path, [string]$ControllerSid = ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
    if ((Get-Item -LiteralPath $Path -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unsafe reparse point at $Path" }
  }
}
if (!(Get-Command Get-SpikeTreeSeal -ErrorAction SilentlyContinue)) {
  function Get-SpikeTreeSeal([string]$Path, [switch]$SkipRegistryLinks) {
    Assert-SpikeSealed $Path
    $files = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($item in Get-ChildItem -LiteralPath $Path -Recurse -Force) {
      Assert-SpikeSealed $item.FullName
      if (!$item.PSIsContainer) {
        $rel = [IO.Path]::GetRelativePath($Path, $item.FullName).Replace('\', '/')
        if ($SkipRegistryLinks -and $rel -cmatch '^\.links/[^/]+$') { continue }
        $files.Add($rel, (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant())
      }
    }
    if (!$files.Count) { throw "Empty tree seal at $Path" }
    @{ files = $files.Count; sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $files -Compress)))).ToLowerInvariant() }
  }
}
if (!(Get-Command Read-SpikeJson -ErrorAction SilentlyContinue)) {
  function Read-SpikeJson([string]$Path, [switch]$NoEnumerate) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate:$NoEnumerate }
}

function Copy-T00NodeAndNpm([string]$Root, [string]$SourceNodeExe, [string]$Sid) {
  $resolvedNode = Assert-SpikeRegularPath $SourceNodeExe 'File' 'Source node.exe'
  $srcDir = Split-Path -Parent $resolvedNode
  $nodeDest = Join-Path $Root 'node'
  if (!(Test-Path -LiteralPath $nodeDest)) { $null = New-Item -ItemType Directory -Path $nodeDest }
  Copy-Item -LiteralPath $resolvedNode -Destination (Join-Path $nodeDest 'node.exe') -Force
  foreach ($cli in @('npm','npm.cmd','npm.ps1','npx','npx.cmd','npx.ps1')) {
    $srcCli = Join-Path $srcDir $cli
    if (Test-Path -LiteralPath $srcCli) {
      $null = Assert-SpikeRegularPath $srcCli 'File' "Node CLI $cli"
      Copy-Item -LiteralPath $srcCli -Destination (Join-Path $nodeDest $cli) -Force
    }
  }
  $npmPkgSrc = Assert-SpikeRegularPath (Join-Path $srcDir 'node_modules\npm') 'Directory' 'npm CLI package'
  $npmPkgDst = Join-Path $nodeDest 'node_modules\npm'
  $null = New-Item -ItemType Directory -Path (Split-Path -Parent $npmPkgDst) -Force
  Copy-Item -LiteralPath $npmPkgSrc -Destination $npmPkgDst -Recurse -Force
  $stagedNode = Assert-SpikeRegularPath (Join-Path $nodeDest 'node.exe') 'File' 'Staged node.exe'
  $stagedNpmCmd = Assert-SpikeRegularPath (Join-Path $nodeDest 'npm.cmd') 'File' 'Staged npm.cmd'
  $null = Assert-SpikeRegularPath (Join-Path $npmPkgDst 'bin\npm-cli.js') 'File' 'Staged npm-cli.js'
  $nodeSha = (Get-FileHash -LiteralPath $stagedNode -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($nodeSha -cne (Get-FileHash -LiteralPath $resolvedNode -Algorithm SHA256).Hash.ToLowerInvariant()) { throw 'Staged node.exe hash mismatch' }
  $nodeVer = (& $stagedNode --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($nodeVer)) { throw 'Staged node --version failed' }
  $npmVer = (& $stagedNode (Join-Path $npmPkgDst 'bin\npm-cli.js') --version | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($npmVer)) { throw 'Staged npm --version failed' }
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $nodeDest $Sid 'ReadAndExecute' }
  Assert-SpikeSealed $nodeDest; Assert-SpikeSealed $stagedNode; Assert-SpikeSealed $stagedNpmCmd
  @{ dir = $nodeDest; node = $stagedNode; npm = $stagedNpmCmd; nodeVersion = $nodeVer; npmVersion = $npmVer; nodeSha256 = $nodeSha }
}

function Copy-T00MinimalGit([string]$Root, [string]$SourceGitExe, [string]$Sid) {
  $resolvedGit = Assert-SpikeRegularPath $SourceGitExe 'File' 'Source git.exe'
  $gitInstallRoot = Split-Path -Parent (Split-Path -Parent $resolvedGit)
  $flavor = @('mingw64','ucrt64') | Where-Object { Test-Path -LiteralPath (Join-Path $gitInstallRoot "$_\bin\git.exe") } | Select-Object -First 1
  if (!$flavor) { throw "Unsupported Git for Windows layout at $gitInstallRoot" }
  $gitStage = Join-Path $Root 'git'; $cmdDest = Join-Path $gitStage 'cmd'; $binDest = Join-Path $gitStage "$flavor\bin"
  $null = New-Item -ItemType Directory -Path $cmdDest,$binDest -Force
  $cmdSrc = Join-Path $gitInstallRoot 'cmd\git.exe'
  Copy-Item -LiteralPath $(if (Test-Path -LiteralPath $cmdSrc) { $cmdSrc } else { $resolvedGit }) -Destination (Join-Path $cmdDest 'git.exe') -Force
  foreach ($binName in @('git.exe','git-upload-pack.exe')) {
    Copy-Item -LiteralPath (Assert-SpikeRegularPath (Join-Path $gitInstallRoot "$flavor\bin\$binName") 'File' "Git $binName") -Destination (Join-Path $binDest $binName) -Force
  }
  foreach ($dllPattern in @('lib*.dll','zlib1.dll')) {
    Get-ChildItem -LiteralPath (Join-Path $gitInstallRoot "$flavor\bin") -Filter $dllPattern -File | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $binDest $_.Name) -Force }
  }
  $tplSrc = Join-Path $gitInstallRoot "$flavor\share\git-core\templates"
  if (Test-Path -LiteralPath $tplSrc) {
    $gitCoreShare = Join-Path $gitStage "$flavor\share\git-core"
    $null = New-Item -ItemType Directory -Path $gitCoreShare -Force
    Copy-Item -LiteralPath $tplSrc -Destination $gitCoreShare -Recurse -Force
  }
  $stagedGit = Assert-SpikeRegularPath (Join-Path $cmdDest 'git.exe') 'File' 'Staged git.exe'
  $gitVer = Invoke-SpikeWithoutGitSelectors { (& $stagedGit --version | Out-String).Trim() }
  if ($LASTEXITCODE -ne 0 -or $gitVer -notmatch '^git version ') { throw 'Staged git --version failed' }
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $gitStage $Sid 'ReadAndExecute' }
  Assert-SpikeSealed $gitStage; Assert-SpikeSealed $stagedGit
  @{ root = $gitStage; dir = $cmdDest; exe = $stagedGit; flavor = $flavor; version = $gitVer; sha256 = (Get-FileHash -LiteralPath $stagedGit -Algorithm SHA256).Hash.ToLowerInvariant() }
}

function Assert-T00RustComponents([Collections.IDictionary]$Rust) {
  $tcRoot = Assert-SpikeRegularPath ([string]$Rust['toolchain']) 'Directory' 'Staged Rust toolchain'
  $tcBin = Assert-SpikeRegularPath (Join-Path $tcRoot 'bin') 'Directory' 'Staged Rust bin'
  $cargoHome = Assert-SpikeRegularPath ([string]$Rust['cargoHome']) 'Directory' 'Staged CARGO_HOME'
  $cfgText = Get-Content -LiteralPath (Assert-SpikeRegularPath (Join-Path $cargoHome 'config.toml') 'File' 'CARGO_HOME config.toml') -Raw
  if ($cfgText -notmatch 'replace-with\s*=\s*"vendored-sources"' -or $cfgText -notmatch 'offline\s*=\s*true') { throw 'CARGO_HOME not configured for offline vendored builds' }
  $vcBin = Assert-SpikeRegularPath ([string]$Rust['vcBin']) 'Directory' 'MSVC vcBin'
  $null = Assert-SpikeRegularPath (Join-Path $vcBin 'link.exe') 'File' 'MSVC link.exe'
  if ([string]::IsNullOrWhiteSpace([string]$Rust['include']) -or [string]::IsNullOrWhiteSpace([string]$Rust['lib'])) { throw 'Missing MSVC/Windows SDK INCLUDE or LIB' }
  $hashes = [ordered]@{}; $versions = [ordered]@{}
  $specs = @(
    @{ name = 'rustc'; exe = 'rustc.exe'; pattern = '^rustc 1\.100\.0\b' },
    @{ name = 'cargo'; exe = 'cargo.exe'; pattern = '^cargo 1\.100\.0\b' },
    @{ name = 'rustfmt'; exe = 'rustfmt.exe'; pattern = '^rustfmt ' },
    @{ name = 'cargoFmt'; exe = 'cargo-fmt.exe'; pattern = '^rustfmt ' },
    @{ name = 'clippyDriver'; exe = 'clippy-driver.exe'; pattern = '^clippy ' },
    @{ name = 'cargoClippy'; exe = 'cargo-clippy.exe'; pattern = '^clippy ' }
  )
  foreach ($s in $specs) {
    $binPath = Assert-SpikeRegularPath (Join-Path $tcBin $s.exe) 'File' "Pinned Rust component $($s.exe)"
    Assert-SpikeSealed $binPath
    $ver = (& $binPath --version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $ver -cnotmatch $s.pattern) { throw "Unexpected $($s.exe) version: $ver" }
    $hashes[$s.name] = (Get-FileHash -LiteralPath $binPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $versions[$s.name] = $ver
  }
  @{ bin = $tcBin; hashes = $hashes; versions = $versions }
}

function Copy-T00LockedNodeModules([string]$Root, [string]$SourceRoot, [string]$NodeModulesSource, [string]$Sid) {
  $lockPath = Assert-SpikeRegularPath (Join-Path $SourceRoot 'package-lock.json') 'File' 'package-lock.json'
  $nmSrc = Assert-SpikeRegularPath $NodeModulesSource 'Directory' 'Source node_modules'
  $lock = Read-SpikeJson $lockPath
  $pwEntry = $lock.packages['node_modules/playwright']; $pwCoreEntry = $lock.packages['node_modules/playwright-core']
  if (!$pwEntry -or !$pwCoreEntry -or $pwEntry.integrity -cnotmatch '^sha512-[A-Za-z0-9+/]+={0,2}$') { throw 'Invalid playwright entry in package-lock.json' }
  $dest = Join-Path $Root 'locked-node-modules'
  if (Test-Path -LiteralPath $dest) { throw "locked-node-modules already exists at $dest" }
  Copy-Item -LiteralPath $nmSrc -Destination $dest -Recurse
  foreach ($pkgName in @('playwright','playwright-core')) {
    $pkgJson = Assert-SpikeRegularPath (Join-Path $dest "$pkgName\package.json") 'File' "Locked $pkgName package.json"
    if ((Read-SpikeJson $pkgJson).version -cne $lock.packages["node_modules/$pkgName"].version) { throw "Locked $pkgName version mismatch" }
  }
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $dest $Sid 'ReadAndExecute' }
  $pwSeal = Get-SpikeTreeSeal (Join-Path $dest 'playwright'); $pwCoreSeal = Get-SpikeTreeSeal (Join-Path $dest 'playwright-core')
  @{ path = $dest; packageLockSha256 = (Get-FileHash -LiteralPath $lockPath -Algorithm SHA256).Hash.ToLowerInvariant()
     playwrightVersion = $pwEntry.version; playwrightSha256 = $pwSeal.sha256; playwrightCoreSha256 = $pwCoreSeal.sha256 }
}

function Copy-T00PlaywrightCache([string]$Root, [string]$LockedNodeModules, [string]$CacheSource, [string]$Sid) {
  $browsers = @( (Read-SpikeJson (Join-Path $LockedNodeModules 'playwright-core\browsers.json')).browsers | Where-Object name -ceq 'chromium-headless-shell' )
  if ($browsers.Count -ne 1 -or $browsers[0].revision -cnotmatch '^\d{4,6}$') { throw 'Invalid chromium-headless-shell entry in browsers.json' }
  $rev = $browsers[0].revision
  $srcShell = Assert-SpikeRegularPath (Join-Path $CacheSource "chromium_headless_shell-$rev") 'Directory' "Playwright cache chromium_headless_shell-$rev"
  $cacheDest = Join-Path $Root 'playwright-cache'
  if (!(Test-Path -LiteralPath $cacheDest)) { $null = New-Item -ItemType Directory -Path $cacheDest }
  Copy-Item -LiteralPath $srcShell -Destination $cacheDest -Recurse
  $exeRel = "chromium_headless_shell-$rev\chrome-headless-shell-win64\chrome-headless-shell.exe"
  $null = Assert-SpikeRegularPath (Join-Path $cacheDest "chromium_headless_shell-$rev\INSTALLATION_COMPLETE") 'File' 'Playwright INSTALLATION_COMPLETE'
  $exeFull = Assert-SpikeRegularPath (Join-Path $cacheDest $exeRel) 'File' 'chrome-headless-shell.exe'
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $cacheDest $Sid 'ReadAndExecute' }
  $seal = Get-SpikeTreeSeal $cacheDest -SkipRegistryLinks
  @{ cache = $cacheDest; revision = $rev; version = $browsers[0].browserVersion; executable = $exeRel
     sha256 = (Get-FileHash -LiteralPath $exeFull -Algorithm SHA256).Hash.ToLowerInvariant(); cacheFiles = $seal.files; cacheSha256 = $seal.sha256 }
}

function New-T00FullSuiteStaging {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$ChildRoot,
    [Parameter(Mandatory)][string]$SourceRoot,
    [Parameter(Mandatory)][string]$Commit,
    [string]$Sid = '',
    [Collections.IDictionary]$Tools,
    [Collections.IDictionary]$Browser,
    [Collections.IDictionary]$Rust,
    [string]$PwshPath = $(if ($Tools -and $Tools['pwsh']) { [string]$Tools['pwsh'] } else { (Get-Command pwsh.exe -ErrorAction Stop).Source }),
    [string]$NodePath = $(Get-Command node.exe -ErrorAction Stop).Source,
    [string]$GitPath = $(Get-Command git.exe -ErrorAction Stop).Source,
    [string]$NodeModulesSource = $(Join-Path $SourceRoot 'node_modules'),
    [string]$PlaywrightCacheSource = ''
  )
  if ($Commit -cnotmatch '^[0-9a-f]{40}$') { throw "Invalid 40-hex commit: $Commit" }
  $rRoot = Assert-SpikeRegularPath $Root 'Directory' 'Controller root'
  $rChild = Assert-SpikeRegularPath $ChildRoot 'Directory' 'Child root'
  $rSource = Assert-SpikeRegularPath $SourceRoot 'Directory' 'Source checkout'
  Assert-SpikeSealed $rRoot
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $rChild $Sid 'Modify' }

  $gitInfo = Copy-T00MinimalGit $rRoot $GitPath $Sid
  $head = Invoke-SpikeWithoutGitSelectors { $h = (& $gitInfo.exe -C $rSource rev-parse HEAD | Out-String).Trim(); if ($LASTEXITCODE -ne 0) { throw 'git rev-parse HEAD failed' }; $h }
  if ($head -cne $Commit) { throw "Source HEAD ($head) does not match expected commit ($Commit)" }

  $bundlePath = Join-Path $rRoot 'repo.bundle'
  Invoke-SpikeWithoutGitSelectors { & $gitInfo.exe -C $rSource bundle create $bundlePath HEAD 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw "git bundle create failed ($LASTEXITCODE)" } }
  $null = Assert-SpikeRegularPath $bundlePath 'File' 'Controller repo.bundle'
  $sourceRef = Join-Path $rRoot 'source'
  if (Test-Path -LiteralPath $sourceRef) { throw "Reference source already exists at $sourceRef" }
  $null = New-Item -ItemType Directory -Path $sourceRef
  $tarFile = Join-Path $rRoot 'full-source.tar'
  try {
    Invoke-SpikeWithoutGitSelectors { & $gitInfo.exe -C $rSource archive --format=tar -o $tarFile $Commit 1>$null; if ($LASTEXITCODE -ne 0) { throw "git archive failed ($LASTEXITCODE)" } }
    & "$env:SystemRoot\System32\tar.exe" -xf $tarFile -C $sourceRef 1>$null
    if ($LASTEXITCODE -ne 0) { throw 'Failed to extract sealed reference source' }
  } finally { if (Test-Path -LiteralPath $tarFile) { Remove-Item -LiteralPath $tarFile -Force } }
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $sourceRef $Sid 'ReadAndExecute'; Set-SpikeAcl $bundlePath $Sid 'ReadAndExecute' }
  $sourceSeal = Get-SpikeTreeSeal $sourceRef

  $pwshExe = if ($Tools -and $Tools['pwsh']) { Assert-SpikeRegularPath ([string]$Tools['pwsh']) 'File' 'Staged pwsh.exe' } else {
    $pwshSrcDir = Split-Path -Parent (Assert-SpikeRegularPath $PwshPath 'File' 'Source pwsh.exe')
    $pwshDestDir = Join-Path $rRoot 'powershell'
    if (!(Test-Path -LiteralPath $pwshDestDir)) { $null = New-Item -ItemType Directory -Path $pwshDestDir; Get-ChildItem -LiteralPath $pwshSrcDir -Force | Copy-Item -Destination $pwshDestDir -Recurse }
    if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $pwshDestDir $Sid 'ReadAndExecute' }
    Assert-SpikeRegularPath (Join-Path $pwshDestDir 'pwsh.exe') 'File' 'Staged pwsh.exe'
  }
  Assert-SpikeSealed $pwshExe
  $nodeInfo = Copy-T00NodeAndNpm $rRoot $NodePath $Sid
  $lockedNm = Copy-T00LockedNodeModules $rRoot $rSource $NodeModulesSource $Sid

  $browserInfo = if ($Browser) {
    $null = Assert-SpikeRegularPath ([string]$Browser['cache']) 'Directory' 'Staged playwright-cache'
    if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl ([string]$Browser['cache']) $Sid 'ReadAndExecute' }
    Assert-SpikeSealed ([string]$Browser['cache']); $Browser
  } elseif (![string]::IsNullOrWhiteSpace($PlaywrightCacheSource)) { Copy-T00PlaywrightCache $rRoot $lockedNm.path $PlaywrightCacheSource $Sid }
  elseif (Get-Command Install-SpikeBrowser -ErrorAction SilentlyContinue) {
    $b = Install-SpikeBrowser $rRoot $nodeInfo.node $rSource; if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl $b.cache $Sid 'ReadAndExecute' }; $b
  } else { throw 'Browser staging requires -Browser, -PlaywrightCacheSource, or Install-SpikeBrowser' }

  $rustInfo = if ($Rust) { $Rust } elseif (Get-Command Install-SpikeRust -ErrorAction SilentlyContinue) {
    Install-SpikeRust @{ root = $rRoot; childRoot = $rChild; sid = $Sid } $rSource $Commit
  } else { throw 'Rust staging requires -Rust or Install-SpikeRust' }
  if (![string]::IsNullOrWhiteSpace($Sid)) { Set-SpikeAcl (Split-Path -Parent ([string]$rustInfo['toolchain'])) $Sid 'ReadAndExecute'; Set-SpikeAcl ([string]$rustInfo['target']) $Sid 'Modify' }
  $rustComp = Assert-T00RustComponents $rustInfo

  [ordered]@{
    schema = 1; root = $rRoot; childRoot = $rChild; sourceRoot = $rSource; commit = $Commit; sid = $Sid
    bundlePath = $bundlePath; bundleSha256 = (Get-FileHash -LiteralPath $bundlePath -Algorithm SHA256).Hash.ToLowerInvariant()
    sourceRef = $sourceRef; sourceFiles = $sourceSeal.files; sourceSha256 = $sourceSeal.sha256
    pwsh = $pwshExe; pwshDir = (Split-Path -Parent $pwshExe)
    node = $nodeInfo.node; nodeDir = $nodeInfo.dir; npm = $nodeInfo.npm; nodeVersion = $nodeInfo.nodeVersion; npmVersion = $nodeInfo.npmVersion
    git = $gitInfo.exe; gitDir = $gitInfo.dir; gitVersion = $gitInfo.version
    rust = $rustInfo + @{ bin = $rustComp.bin; componentHashes = $rustComp.hashes; componentVersions = $rustComp.versions }
    browser = $browserInfo; lockedNodeModules = $lockedNm.path; packageLockSha256 = $lockedNm.packageLockSha256
    playwrightVersion = $lockedNm.playwrightVersion; playwrightPackageSha256 = $lockedNm.playwrightSha256; playwrightCorePackageSha256 = $lockedNm.playwrightCoreSha256
  }
}

function Assert-T00CheckoutMatchesSource {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$CheckoutPath, [Parameter(Mandatory)][string]$SourceRefPath, [Parameter(Mandatory)][string]$GitExe)
  $rCheckout = Assert-SpikeRegularPath $CheckoutPath 'Directory' 'Child checkout'
  $rSource = Assert-SpikeRegularPath $SourceRefPath 'Directory' 'Sealed reference source'
  $rGit = Assert-SpikeRegularPath $GitExe 'File' 'Staged git.exe'
  $prevEnc = [Console]::OutputEncoding
  try {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $rawTracked = Invoke-SpikeWithoutGitSelectors { & $rGit -C $rCheckout ls-files -z }
    if ($LASTEXITCODE -ne 0) { throw 'git ls-files -z failed in child checkout' }
    $rawAll = Invoke-SpikeWithoutGitSelectors { & $rGit -C $rCheckout ls-files -z -c --others --exclude-standard }
    if ($LASTEXITCODE -ne 0) { throw 'git ls-files -z --others failed in child checkout' }
  } finally { [Console]::OutputEncoding = $prevEnc }
  if ($rawTracked -isnot [string] -or $rawTracked.Length -lt 2 -or $rawTracked[-1] -ne [char]0 -or $rawTracked -cne $rawAll) { throw 'Unexpected untracked files or invalid git ls-files output' }
  $paths = [Collections.Generic.SortedSet[string]]::new($rawTracked.Substring(0, $rawTracked.Length - 1).Split([char]0), [StringComparer]::Ordinal)
  $refFiles = @(Get-ChildItem -LiteralPath $rSource -Recurse -File -Force)
  if ($paths.Count -ne $refFiles.Count) { throw "Child checkout file count ($($paths.Count)) differs from sealed source ($($refFiles.Count))" }
  foreach ($rel in $paths) {
    $norm = Test-SpikeRelativeSubpath $rel 'checkout source'
    $dst = Assert-SpikeRegularPath (Join-Path $rCheckout $norm) 'File' "Checkout file $norm"
    $src = Assert-SpikeRegularPath (Join-Path $rSource $norm) 'File' "Sealed source file $norm"
    if ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -cne (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash) { throw "SHA-256 mismatch: $norm" }
  }
  [ordered]@{ verifiedFiles = $paths.Count; verified = $true }
}

function Initialize-T00ChildCheckout {
  [CmdletBinding()]
  param([Parameter(Mandatory)][Collections.IDictionary]$Staging)
  $rChild = Assert-SpikeRegularPath ([string]$Staging['childRoot']) 'Directory' 'Child root'
  $rBundle = Assert-SpikeRegularPath ([string]$Staging['bundlePath']) 'File' 'Controller repo.bundle'
  $rSource = Assert-SpikeRegularPath ([string]$Staging['sourceRef']) 'Directory' 'Sealed source'
  $rNodeMods = Assert-SpikeRegularPath ([string]$Staging['lockedNodeModules']) 'Directory' 'Locked node_modules'
  $rGit = Assert-SpikeRegularPath ([string]$Staging['git']) 'File' 'Staged git.exe'
  $checkout = Join-Path $rChild 'checkout'
  if (Test-Path -LiteralPath $checkout) { throw "Child checkout already exists: $checkout" }
  Invoke-SpikeWithoutGitSelectors {
    & $rGit clone --quiet --no-hardlinks $rBundle $checkout 1>$null
    if ($LASTEXITCODE -ne 0) { throw "git clone from bundle failed ($LASTEXITCODE)" }
    $clonedHead = (& $rGit -C $checkout rev-parse HEAD | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $clonedHead -cne [string]$Staging['commit']) { throw "Cloned HEAD ($clonedHead) mismatch" }
  }
  Copy-Item -LiteralPath $rNodeMods -Destination (Join-Path $checkout 'node_modules') -Recurse
  $null = Assert-SpikeRegularPath (Join-Path $checkout 'node_modules\playwright\package.json') 'File' 'Copied playwright package.json'
  $verified = Assert-T00CheckoutMatchesSource -CheckoutPath $checkout -SourceRefPath $rSource -GitExe $rGit
  [ordered]@{ checkout = $checkout; commit = [string]$Staging['commit']; verifiedFiles = $verified.verifiedFiles; nodeModulesCopied = $true; verified = $true }
}

function New-T00ChildEnvironment {
  [CmdletBinding()]
  param([Parameter(Mandatory)][Collections.IDictionary]$Staging, [string]$ChildRoot = $([string]$Staging['childRoot']), [switch]$Apply)
  $rChild = Assert-SpikeRegularPath $ChildRoot 'Directory' 'Child root'
  $nodeDir = Assert-SpikeRegularPath ([string]$Staging['nodeDir']) 'Directory' 'Staged nodeDir'
  $null = Assert-SpikeRegularPath (Join-Path $nodeDir 'node.exe') 'File' 'Staged node.exe'
  $null = Assert-SpikeRegularPath (Join-Path $nodeDir 'npm.cmd') 'File' 'Staged npm.cmd'
  $gitDir = Assert-SpikeRegularPath ([string]$Staging['gitDir']) 'Directory' 'Staged gitDir'
  $null = Assert-SpikeRegularPath (Join-Path $gitDir 'git.exe') 'File' 'Staged git.exe'
  $pwshDir = Assert-SpikeRegularPath ([string]$Staging['pwshDir']) 'Directory' 'Staged pwshDir'
  $null = Assert-SpikeRegularPath (Join-Path $pwshDir 'pwsh.exe') 'File' 'Staged pwsh.exe'
  $rust = $Staging['rust']
  $tcBin = Assert-SpikeRegularPath (Split-Path -Parent ([string]$rust['rustc'])) 'Directory' 'Staged Rust bin'
  foreach ($reqBin in @('rustc.exe','cargo.exe','rustfmt.exe','cargo-fmt.exe','clippy-driver.exe','cargo-clippy.exe')) {
    $null = Assert-SpikeRegularPath (Join-Path $tcBin $reqBin) 'File' "Staged $reqBin"
  }
  $vcBin = Assert-SpikeRegularPath ([string]$rust['vcBin']) 'Directory' 'MSVC vcBin'
  $null = Assert-SpikeRegularPath (Join-Path $vcBin 'link.exe') 'File' 'MSVC link.exe'
  $cargoHome = Assert-SpikeRegularPath ([string]$rust['cargoHome']) 'Directory' 'Vendored CARGO_HOME'
  $pwCache = Assert-SpikeRegularPath ([string]$Staging['browser']['cache']) 'Directory' 'Playwright cache'
  $targetDir = Join-Path $rChild 'target'; $profileDir = Join-Path $rChild 'profile'; $tempDir = Join-Path $rChild 'temp'
  $appDataDir = Join-Path $rChild 'app-data'; $localAppDataDir = Join-Path $rChild 'local-app-data'
  foreach ($d in @($targetDir,$profileDir,$tempDir,$appDataDir,$localAppDataDir)) { if (!(Test-Path -LiteralPath $d)) { $null = New-Item -ItemType Directory -Path $d } }
  $envMap = [ordered]@{}
  foreach ($k in @('SystemRoot','WINDIR','ComSpec','SystemDrive','PATHEXT','PROCESSOR_ARCHITECTURE','NUMBER_OF_PROCESSORS','OS')) {
    $v = [Environment]::GetEnvironmentVariable($k)
    if (![string]::IsNullOrWhiteSpace($v)) { $envMap[$k] = $v }
  }
  if (!$envMap.Contains('PATHEXT')) { $envMap['PATHEXT'] = '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC' }
  $envMap['PATH'] = "$nodeDir;$gitDir;$pwshDir;$tcBin;$vcBin;$env:SystemRoot\System32"
  $envMap['CARGO_HOME'] = $cargoHome; $envMap['CARGO_TARGET_DIR'] = $targetDir; $envMap['RUSTC'] = [string]$rust['rustc']
  $envMap['INCLUDE'] = [string]$rust['include']; $envMap['LIB'] = [string]$rust['lib']
  $envMap['PLAYWRIGHT_BROWSERS_PATH'] = $pwCache; $envMap['WRANGLER_SEND_METRICS'] = 'false'; $envMap['CI'] = 'true'
  $envMap['USERPROFILE'] = $profileDir; $envMap['HOME'] = $profileDir; $envMap['TEMP'] = $tempDir; $envMap['TMP'] = $tempDir
  $envMap['APPDATA'] = $appDataDir; $envMap['LOCALAPPDATA'] = $localAppDataDir
  if ($Apply) {
    foreach ($item in Get-ChildItem Env:) { [Environment]::SetEnvironmentVariable($item.Name, $null) }
    foreach ($k in $envMap.Keys) { [Environment]::SetEnvironmentVariable($k, [string]$envMap[$k]) }
  }
  $envMap
}

function Invoke-T00FullSuite {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$CheckoutPath,
    [Parameter(Mandatory)][string]$OutputRoot,
    [string]$PwshExe = 'pwsh',
    [ValidateSet('Cold','Warm')][string]$TargetMode = 'Cold',
    [string]$TargetDir = $env:CARGO_TARGET_DIR,
    [double]$BudgetSeconds = 70.0
  )
  $rCheckout = Assert-SpikeRegularPath $CheckoutPath 'Directory' 'Suite checkout'
  $ciScript = Assert-SpikeRegularPath (Join-Path $rCheckout 'scripts\ci.ps1') 'File' 'scripts/ci.ps1'
  if (![string]::IsNullOrWhiteSpace($TargetDir)) {
    $hasFiles = (Test-Path -LiteralPath $TargetDir) -and @(Get-ChildItem -LiteralPath $TargetDir -Recurse -File -Force -ErrorAction SilentlyContinue).Count -gt 0
    if ($TargetMode -eq 'Cold' -and $hasFiles) { throw "CARGO_TARGET_DIR must be empty before Cold run: $TargetDir" }
    if ($TargetMode -eq 'Warm' -and !$hasFiles) { throw "CARGO_TARGET_DIR must be populated before Warm run: $TargetDir" }
  }
  $resolvedOut = [IO.Path]::GetFullPath($OutputRoot)
  if (!(Test-Path -LiteralPath $resolvedOut)) { $null = New-Item -ItemType Directory -Path $resolvedOut -Force }
  $suiteTotals = [ordered]@{}; $receiptPaths = [ordered]@{}; $allPhases = [Collections.Generic.List[object]]::new()
  $grandSw = [Diagnostics.Stopwatch]::StartNew(); $phaseIndex = 0
  Push-Location -LiteralPath $rCheckout
  try {
    foreach ($suite in @('core','browser','hardware')) {
      $suiteOut = Join-Path $resolvedOut "ci-$suite"
      $runnerLog = Join-Path $resolvedOut "ci-$suite-runner.log"
      $sw = [Diagnostics.Stopwatch]::StartNew()
      & $PwshExe -NoProfile -File $ciScript -Suite $suite -Output $suiteOut 1> $runnerLog 2> "$runnerLog.stderr"
      $exitCode = $LASTEXITCODE; $sw.Stop()
      if ($exitCode -ne 0) { throw "scripts/ci.ps1 -Suite $suite failed with exit code $exitCode" }
      $receiptPath = Assert-SpikeRegularPath (Join-Path $suiteOut 'receipt.json') 'File' "$suite receipt.json"
      $receipt = Read-SpikeJson $receiptPath
      if ($receipt['suite'] -cne $suite -or $receipt['sourceStable'] -isnot [bool] -or !$receipt['sourceStable']) { throw "Invalid or unstable receipt for $suite" }
      $suiteTotals[$suite] = [math]::Round($sw.Elapsed.TotalSeconds, 3); $receiptPaths[$suite] = $receiptPath
      foreach ($p in @($receipt['phases'])) {
        if ($p['exitCode'] -ne 0) { throw "Phase $($p['phase']) failed with exitCode $($p['exitCode'])" }
        $phaseIndex++
        $allPhases.Add([ordered]@{ index = $phaseIndex; suite = $suite; phase = [string]$p['phase']
          seconds = [math]::Round([double]$p['seconds'], 3); exitCode = [int]$p['exitCode']; log = [string]$p['log']; sha256 = [string]$p['sha256'] })
      }
    }
  } finally { $grandSw.Stop(); Pop-Location }
  if ($allPhases.Count -ne 14) { throw "Expected 14 phases across core/browser/hardware, observed $($allPhases.Count)" }
  $grandTotal = [math]::Round($grandSw.Elapsed.TotalSeconds, 3); $phaseSum = [math]::Round((($allPhases | Measure-Object -Property seconds -Sum).Sum), 3)
  [ordered]@{
    schema = 1; targetMode = $TargetMode; outputRoot = $resolvedOut; budgetSeconds = $BudgetSeconds
    grandTotalSeconds = $grandTotal; phaseSumSeconds = $phaseSum; deltaVsBudgetSeconds = [math]::Round(($grandTotal - $BudgetSeconds), 3)
    withinBudget = ($grandTotal -le $BudgetSeconds); allSourceStable = $true; phaseCount = $allPhases.Count
    suiteTotals = $suiteTotals; phases = $allPhases.ToArray(); receipts = $receiptPaths
  }
}

function Test-T00FullSuitePrep {
  [CmdletBinding()]
  param()
  $scratch = [IO.Directory]::CreateTempSubdirectory('t00-prep-selftest-')
  $savedGit = @{}; foreach ($k in @('GIT_DIR','GIT_WORK_TREE')) { if (Test-Path "Env:$k") { $savedGit[$k] = (Get-Item "Env:$k").Value } }
  try {
    function Set-SpikeAcl { param($Path,$Sid,$Rights) }
    function Assert-SpikeSealed { param($Path,$ControllerSid) }
    $repo = Join-Path $scratch.FullName 'repo'; $root = Join-Path $scratch.FullName 'ctrl'; $child = Join-Path $root 'child'
    $fakeNodeDir = Join-Path $scratch.FullName 'fake-node'; $fakeVc = Join-Path $scratch.FullName 'fake-vc'
    $fakeCargo = Join-Path $scratch.FullName 'fake-cargo'; $fakePwCache = Join-Path $scratch.FullName 'fake-pw'; $nmSrc = Join-Path $repo 'node_modules'
    $realTcBin = Split-Path -Parent (& rustup which rustc); $realTcRoot = Split-Path -Parent $realTcBin; $missingRustRoot = Join-Path $scratch.FullName 'missing-rust'
    $null = New-Item -ItemType Directory -Path "$repo\scripts","$fakeNodeDir\node_modules\npm\bin","$fakeVc","$fakeCargo\vendor\x","$fakePwCache\chromium_headless_shell-1248\chrome-headless-shell-win64","$nmSrc\playwright","$nmSrc\playwright-core","$missingRustRoot\bin",$root,$child -Force
    Copy-Item (Get-Command node.exe).Source "$fakeNodeDir\node.exe"
    'echo npm' | Set-Content "$fakeNodeDir\npm.cmd"; 'console.log("11.0.0")' | Set-Content "$fakeNodeDir\node_modules\npm\bin\npm-cli.js"
    Copy-Item "$realTcBin\rustc.exe","$realTcBin\cargo.exe" "$missingRustRoot\bin"; 'link' | Set-Content "$fakeVc\link.exe"
    "[source.crates-io]`nreplace-with = `"vendored-sources`"`n[net]`noffline = true" | Set-Content "$fakeCargo\config.toml"
    '{"name":"playwright","version":"1.64.1"}' | Set-Content "$nmSrc\playwright\package.json"
    '{"name":"playwright-core","version":"1.64.1"}' | Set-Content "$nmSrc\playwright-core\package.json"
    '{"browsers":[{"name":"chromium-headless-shell","revision":"1248","browserVersion":"156.0.8078.4"}]}' | Set-Content "$nmSrc\playwright-core\browsers.json"
    'ok' | Set-Content "$fakePwCache\chromium_headless_shell-1248\INSTALLATION_COMPLETE"
    'mz' | Set-Content "$fakePwCache\chromium_headless_shell-1248\chrome-headless-shell-win64\chrome-headless-shell.exe"
    '{"packages":{"node_modules/playwright":{"version":"1.64.1","integrity":"sha512-AAAA"},"node_modules/playwright-core":{"version":"1.64.1"}}}' | Set-Content "$repo\package-lock.json"
    @'
param($Suite,$Output)
Write-Output "phase-stdout-$Suite"
New-Item -ItemType Directory -Path $Output -Force | Out-Null
$n = switch ($Suite) { 'core' { 10 } 'browser' { 3 } 'hardware' { 1 } }
$p = 1..$n | ForEach-Object { @{ phase = "$Suite-$_"; seconds = 1.5; exitCode = 0; log = "$Suite-$_.log"; sha256 = ('a'*64) } }
@{ suite = $Suite; sourceStable = $true; phases = @($p) } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $Output 'receipt.json')
'@ | Set-Content "$repo\scripts\ci.ps1"
    'node_modules/' | Set-Content "$repo\.gitignore"
    $null = & git -C $repo init --quiet; $null = & git -C $repo config user.email 't@e.local'; $null = & git -C $repo config user.name 'T'
    $null = & git -C $repo add .gitignore package-lock.json scripts/ci.ps1; $null = & git -C $repo commit --quiet -m 'init'
    $commit = (& git -C $repo rev-parse HEAD).Trim(); 'dirty-untracked' | Set-Content "$repo\untracked.txt"
    function Assert-T00Red([scriptblock]$Act, [string]$Name) { $t = $false; try { & $Act } catch { $t = $true }; if (!$t) { throw "Expected RED: $Name" } }
    Assert-T00Red { Assert-T00RustComponents @{ toolchain = $missingRustRoot; cargoHome = $fakeCargo; vcBin = $fakeVc; include = 'I'; lib = 'L' } } 'missing rustfmt/clippy'
    $rustArg = @{ toolchain = $realTcRoot; rustc = "$realTcBin\rustc.exe"; cargo = "$realTcBin\cargo.exe"; cargoHome = $fakeCargo; target = "$child\target"; vcBin = $fakeVc; include = 'C:\inc'; lib = 'C:\lib' }
    $env:GIT_DIR = "$repo\bad.git"; $env:GIT_WORK_TREE = $repo
    Assert-T00Red { New-T00FullSuiteStaging -Root $root -ChildRoot $child -SourceRoot $repo -Commit ('0'*40) -NodePath "$fakeNodeDir\node.exe" -Rust $rustArg -PlaywrightCacheSource $fakePwCache } 'commit mismatch'
    $staging = New-T00FullSuiteStaging -Root $root -ChildRoot $child -SourceRoot $repo -Commit $commit -Tools @{ pwsh = (Get-Command pwsh.exe).Source } -NodePath "$fakeNodeDir\node.exe" -Rust $rustArg -PlaywrightCacheSource $fakePwCache
    if ($env:GIT_DIR -cne "$repo\bad.git") { throw 'GIT_DIR not restored' }
    Remove-Item Env:GIT_DIR,Env:GIT_WORK_TREE -ErrorAction SilentlyContinue
    $co = Initialize-T00ChildCheckout -Staging $staging
    if ((Test-Path "$($co.checkout)\untracked.txt") -or $co.verifiedFiles -ne 3) { throw 'Untracked leak or file count mismatch' }
    'tamper' | Set-Content "$($co.checkout)\package-lock.json"
    Assert-T00Red { Assert-T00CheckoutMatchesSource -CheckoutPath $co.checkout -SourceRefPath $staging.sourceRef -GitExe $staging.git } 'tampered checkout detected'
    Remove-Item "$($co.checkout)\package-lock.json" -Force; Copy-Item "$($staging.sourceRef)\package-lock.json" "$($co.checkout)\package-lock.json"
    $cEnv = New-T00ChildEnvironment -Staging $staging
    if ($cEnv.CI -cne 'true' -or $cEnv.WRANGLER_SEND_METRICS -cne 'false' -or $cEnv.CARGO_TARGET_DIR -cne "$child\target" -or !$cEnv.PATHEXT) { throw 'Clean env mismatch' }
    $badStaging = @{} + $staging; $badStaging['gitDir'] = Join-Path $scratch.FullName 'no-such-git'
    Assert-T00Red { New-T00ChildEnvironment -Staging $badStaging } 'missing tool dir fails clean env'
    $cold = Invoke-T00FullSuite -CheckoutPath $co.checkout -OutputRoot "$child\cold" -PwshExe $staging.pwsh -TargetMode Cold -TargetDir $cEnv.CARGO_TARGET_DIR
    if ($cold -isnot [Collections.IDictionary] -or $cold.phaseCount -ne 14 -or !$cold.allSourceStable) { throw 'Cold full-suite parse failed' }
    Assert-T00Red { Invoke-T00FullSuite -CheckoutPath $co.checkout -OutputRoot "$child\warm-bad" -PwshExe $staging.pwsh -TargetMode Warm -TargetDir $cEnv.CARGO_TARGET_DIR } 'warm with empty target'
    'warm' | Set-Content "$($cEnv.CARGO_TARGET_DIR)\warm.bin"
    $warm = Invoke-T00FullSuite -CheckoutPath $co.checkout -OutputRoot "$child\warm" -PwshExe $staging.pwsh -TargetMode Warm -TargetDir $cEnv.CARGO_TARGET_DIR
    if ($warm -isnot [Collections.IDictionary] -or $warm.phaseCount -ne 14 -or $warm.deltaVsBudgetSeconds -ge 0) { throw 'Warm full-suite parse failed' }
    @{ pass = $true; verifiedFiles = $co.verifiedFiles; coldPhases = $cold.phaseCount; warmPhases = $warm.phaseCount }
  } finally {
    foreach ($k in @('GIT_DIR','GIT_WORK_TREE')) { if ($savedGit.ContainsKey($k)) { Set-Item "Env:$k" $savedGit[$k] } else { Remove-Item "Env:$k" -EA SilentlyContinue } }
    Remove-Item $scratch.FullName -Recurse -Force -ErrorAction SilentlyContinue
  }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if ($SelfTest) { Test-T00FullSuitePrep | ConvertTo-Json -Depth 5 }
