<#
  Builds every project of the Windows app and runs every test project, on a Windows machine.
  Only on GitHub's disposable runner, an isolated test-only MSIX is signed, installed and removed.
  Nothing is published or pushed; the shipping app is not started.

  Run from any folder (PowerShell 7 or Windows PowerShell 5.1):
    pwsh -NoProfile -ExecutionPolicy Bypass -File windows\scripts\windows\build-and-test.ps1
  Options:
    -Configuration Release     (default Debug)
    -Platform ARM64            (default x64; used for the WinUI app and its proofs)
    -CloudOnly                 build Core + Core.Tests and run only the Cloud tests (fast check)
    -HelpersOnly               build the proof programs and run the server tests on Windows (the everyday checks do this, so a
                               fault there never shows first in a release)
    -RealPc                    run ONLY the tests that need a real PC (installed Claude Code, Codex and Gemini CLIs);
                               they fail the run here. One command for a developer PC:
                                 pwsh -File windows\scripts\windows\build-and-test.ps1 -RealPc
    -LinkNative <folder>       a folder holding tdlink.dll + libwebrtc.dll (the release workflow builds it first).
                               Without it the engine is built here by src\TerminalDeck.Link.Native\build.ps1
                               (downloads the pinned libwebrtc, needs the C++ build tools).

  Test groups (xUnit trait "Group"):
    (none)   the gate: every test must pass.
    RealPc   needs installed Claude Code, Codex and Gemini CLIs. Run, listed by name with its result, never hidden;
             it fails the run only with -RealPc.
    InstalledPackage  six keeper integration tests, run inside a signed test-only MSIX on GitHub's disposable runner.
                      Never run as the uninstalled test host; Release requires their results.
    Unix     checks the Linux server helper script with /bin/sh; runs on Mac and Linux. Listed by name here.

  Proof programs (tests\*Proof*, *.Proof.csproj) are hand-run screenshot programs, not tests and not shipped. They are
  built and each result is listed; one that does not build fails the run, as every other project does.

  Needs: the .NET SDK named in global.json (10.0.4xx); for the WinUI projects Visual Studio 2022+ or the Build Tools
  with the "Windows application development" workload; Python 3 on PATH (the chat tests' fake CLIs are Python).
  Test scratch data goes under C:\TD-test\windows-check\<time> (the server tests refuse a root anywhere else).
  Results land in windows\.artifacts\windows-check\ (one .trx per test project and summary.txt).
#>
[CmdletBinding()]
param(
  [ValidateSet('Debug', 'Release')] [string] $Configuration = 'Debug',
  [ValidateSet('x64', 'ARM64')] [string] $Platform = 'x64',
  [switch] $CloudOnly,
  [switch] $RealPc,
  [switch] $InstalledPackageOnly,
  [switch] $HelpersOnly,
  [string] $LinkNative = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$out = Join-Path $root '.artifacts\windows-check'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$summary = Join-Path $out 'summary.txt'
Set-Content -Path $summary -Value "Windows check $(Get-Date -Format o)  configuration=$Configuration platform=$Platform"
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'

function Note([string] $line) { Write-Host $line; Add-Content -Path $summary -Value $line }

# Every test in a .trx: name and outcome.
function Results([string] $trx) {
  if (-not (Test-Path $trx)) { return @() }
  $xml = [xml](Get-Content -Raw -LiteralPath $trx)
  @($xml.GetElementsByTagName('UnitTestResult') | ForEach-Object { [pscustomobject]@{ Name = $_.testName; Outcome = $_.outcome } })
}

# Pin SDK lookup to the Windows root even when a caller starts at the repository root.
Push-Location $root
try {
# 1. The SDK global.json asks for.
$wanted = (Get-Content (Join-Path $root 'global.json') -Raw | ConvertFrom-Json).sdk.version
$have = (& dotnet --version) 2>$null
if (-not $have) { throw "No .NET SDK found. Install the .NET SDK $wanted (https://dotnet.microsoft.com/download/dotnet/10.0)." }
$w = $wanted -split '\.'; $h = ($have -split '-')[0] -split '\.'
$sameBand = $w[0] -eq $h[0] -and $w[1] -eq $h[1] -and [math]::Floor([int]$w[2] / 100) -eq [math]::Floor([int]$h[2] / 100) -and [int]$h[2] -ge [int]$w[2]
if (-not $sameBand) { throw "global.json wants SDK $wanted (or a later patch of the same band); this machine has $have." }
Note "SDK $have (global.json $wanted)"

  # 2. Build. Plain .NET (net10.0) and Windows-only (net10.0-windows); WinUI ones need -p:Platform.
  $all = git ls-files '*.csproj' | ForEach-Object { $_ -replace '/', '\' }
  if ($CloudOnly) { $all = @('src\TerminalDeck.Core\TerminalDeck.Core.csproj', 'tests\TerminalDeck.Core.Tests\TerminalDeck.Core.Tests.csproj') }
  if ($InstalledPackageOnly) { $all = @() }
  if ($HelpersOnly) {
    $all = @('src\TerminalDeck.Keeper\TerminalDeck.Keeper.csproj', 'tests\TerminalDeck.Chat.WorkerHost\TerminalDeck.Chat.WorkerHost.csproj',
      'tests\TerminalDeck.Servers.Askpass\TerminalDeck.Servers.Askpass.csproj', 'tests\TerminalDeck.Servers.Windows.Tests\TerminalDeck.Servers.Windows.Tests.csproj') +
      @($all | Where-Object { $_ -match 'Proof\.csproj$' })
  }
  $failedBuilds = @(); $failedTests = @(); $proofs = @()

  foreach ($project in $all) {
    $text = Get-Content $project -Raw
    $cmd = @('build', $project, '-c', $Configuration, '-nologo', '-v', 'minimal')
    if ($text -match 'UseWinUI|WindowsAppSDK|<Platforms>') { $cmd += "-p:Platform=$Platform" }
    & dotnet @cmd
    $isProof = $project -match 'Proof\.csproj$'
    if ($LASTEXITCODE -ne 0) {
      if ($isProof) { $proofs += "BUILD FAIL  $project" }
      $failedBuilds += $project; Note "BUILD FAIL  $project"
    }
    else { if ($isProof) { $proofs += "BUILD OK    $project" }; Note "BUILD OK    $project" }
  }

  # 3. What the Windows tests need on this machine: the keeper and chat worker just built, scratch roots, the
  #    direct-link engine next to the tests.
  if (-not $CloudOnly) {
    $scratch = Join-Path 'C:\TD-test\windows-check' (Get-Date -Format 'yyyyMMdd-HHmmss')
    New-Item -ItemType Directory -Force -Path $scratch | Out-Null
    # The app's own build of a program (bin\<platform>\<configuration>) is preferred: only that keeper build carries the
    # tools-bridge and askpass helpers next to it, as the package does.
    function Built([string] $folder, [string] $file) {
      $found = @(Get-ChildItem -Path (Join-Path $root $folder) -Recurse -Filter $file -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match "\\bin\\($Platform\\)?$Configuration\\" -and $_.FullName -notmatch '\\(ref|obj)\\' } |
        Sort-Object @{ Expression = { $_.FullName -match "\\bin\\$Platform\\" }; Descending = $true }, @{ Expression = { $_.LastWriteTime }; Descending = $true })
      if ($found.Count -eq 0) { throw "$file was not built under $folder." }
      $found[0].FullName
    }
    $env:TD_KEEPER_EXE = Built 'src\TerminalDeck.Keeper' 'TerminalDeck.Keeper.exe'
    if (-not (Test-Path (Join-Path (Split-Path $env:TD_KEEPER_EXE) 'tools-bridge\TerminalDeck.ToolBridge.exe'))) {
      & dotnet build 'src\TerminalDeck.Keeper\TerminalDeck.Keeper.csproj' -c $Configuration "-p:Platform=$Platform" -nologo -v minimal
      $env:TD_KEEPER_EXE = Built 'src\TerminalDeck.Keeper' 'TerminalDeck.Keeper.exe'
    }
    if (-not $InstalledPackageOnly) {
    $env:TD_CHAT_WORKER_HOST = Built 'tests\TerminalDeck.Chat.WorkerHost' 'TerminalDeck.Chat.WorkerHost.exe'
    $env:TD_SERVERS_ASKPASS = Built 'tests\TerminalDeck.Servers.Askpass' 'TerminalDeck.Servers.Askpass.exe'
    # Windows PowerShell's first start on a fresh machine can take tens of seconds; several tests run small
    # PowerShell fake AIs under a deadline, so it is started once before them.
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path $windowsPowerShell) { & $windowsPowerShell -NoProfile -NonInteractive -Command 'ConvertTo-Json @{ ready = $true } | Out-Null' }
    foreach ($pair in @(@('TD_HOOT_TEST_ROOT', 'hoot'), @('TD_SERVERS_PROOF_ROOT', 'servers'), @('TD_CHAT_PROOF_ROOT', 'chat'))) {
      $folder = Join-Path $scratch $pair[1]; New-Item -ItemType Directory -Force -Path $folder | Out-Null
      Set-Item -Path "env:$($pair[0])" -Value $folder
    }
    Note "Scratch $scratch; keeper $env:TD_KEEPER_EXE; chat worker $env:TD_CHAT_WORKER_HOST"

    if (-not $HelpersOnly) {
    if (-not $LinkNative) {
      $LinkNative = Join-Path $root '.artifacts\link-native'
      if (-not ((Test-Path (Join-Path $LinkNative 'tdlink.dll')) -and (Test-Path (Join-Path $LinkNative 'libwebrtc.dll')))) {
        & (Join-Path $root 'src\TerminalDeck.Link.Native\build.ps1') -Out $LinkNative
      }
    }
    foreach ($dll in 'tdlink.dll', 'libwebrtc.dll') {
      if (-not (Test-Path (Join-Path $LinkNative $dll))) { throw "$dll is missing in $LinkNative." }
    }
    $linkTests = @(Get-ChildItem -Path (Join-Path $root 'src\TerminalDeck.Platform.Windows\Tests') -Recurse -Filter 'TerminalDeck.Windows.Tests.dll' |
      Where-Object { $_.FullName -match "\\bin\\($Platform\\)?$Configuration\\" })
    foreach ($dll in $linkTests) { Copy-Item (Join-Path $LinkNative 'tdlink.dll'), (Join-Path $LinkNative 'libwebrtc.dll') -Destination $dll.DirectoryName -Force }
    Note "Direct-link engine from $LinkNative copied next to $($linkTests.Count) test build(s)"
    }
    }
  }

  # 4. Tests: every project that references the test SDK. Proof projects are separate programs, not run here.
  $testProjects = $all | Where-Object { (Get-Content $_ -Raw) -match 'Microsoft\.NET\.Test\.Sdk' }
  $gate = if ($RealPc) { 'Group=RealPc' } else { 'Group!=RealPc&Group!=Unix&Group!=InstalledPackage' }
  if ($CloudOnly) { $gate = 'FullyQualifiedName~TerminalDeck.Core.Tests.Cloud' }
  $named = @{ RealPc = @(); Unix = @(); InstalledPackage = @() }
  foreach ($project in $testProjects) {
    if ($failedBuilds -contains $project) { Note "TEST SKIP   $project (did not build)"; continue }
    $name = [IO.Path]::GetFileNameWithoutExtension($project)
    $trx = Join-Path $out "$name.trx"; Remove-Item $trx -ErrorAction SilentlyContinue
    # The Windows platform tests start real keepers, ConPTY terminals and PowerShell fake AIs; they run one class at a
    # time so their deadlines measure the code, not a crowded machine.
    $serial = if ($name -eq 'TerminalDeck.Windows.Tests') { @('--', 'xUnit.ParallelizeTestCollections=false') } else { @() }
    & dotnet test $project -c $Configuration --no-build -nologo --filter $gate --logger "trx;LogFileName=$name.trx" --results-directory $out @serial
    $ran = Results $trx
    if ($LASTEXITCODE -ne 0) { $failedTests += $project; Note "TEST FAIL   $project" }
    elseif ($ran.Count -eq 0) { Note "TEST NONE   $project (no test in this group)" }
    else { Note "TEST OK     $project ($($ran.Count) tests)" }
    if ($CloudOnly -or $HelpersOnly) { continue }
    # The named groups are run too (never silently left out): their names and results are listed below.
    foreach ($group in @('RealPc', 'Unix')) {
      if ($RealPc -and $group -eq 'RealPc') { $named[$group] += $ran; continue }
      $groupTrx = Join-Path $out "$name.$group.trx"; Remove-Item $groupTrx -ErrorAction SilentlyContinue
      & dotnet test $project -c $Configuration --no-build -nologo --filter "Group=$group" --logger "trx;LogFileName=$name.$group.trx" --results-directory $out | Out-Null
      $named[$group] += Results $groupTrx
    }
  }

  # The caller check is unchanged. A second, test-only package gives the six integration tests a real
  # installed caller. Its ephemeral trust is permitted ONLY on GitHub's disposable Windows runner.
  # No certificate, package registration or test executable is left behind, including on failure.
  if (-not $CloudOnly -and -not $RealPc -and -not $HelpersOnly) {
    $installedTrx = Join-Path $out 'InstalledPackage.trx'
    Remove-Item -LiteralPath $installedTrx -ErrorAction SilentlyContinue
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_TEMP) {
      $testPackageRoot = Join-Path $env:RUNNER_TEMP ('keeper-package-test-' + [guid]::NewGuid().ToString('N'))
      $layout = Join-Path $testPackageRoot 'layout'
      $certificate = $null; $registered = $null; $runner = $null
      $packageName = 'TD.KeeperTests.' + [guid]::NewGuid().ToString('N')
      try {
        New-Item -ItemType Directory -Force -Path $layout | Out-Null
        $rid = if ($Platform -eq 'ARM64') { 'win-arm64' } else { 'win-x64' }
        & dotnet publish 'tests\TerminalDeck.Keeper.PackageTests\TerminalDeck.Keeper.PackageTests.csproj' -c $Configuration -r $rid --self-contained false -o $layout -nologo -v minimal
        if ($LASTEXITCODE -ne 0) { throw 'The installed keeper test caller did not build.' }
        $keeperFolder = Join-Path $layout 'keeper\20000101000000000'
        New-Item -ItemType Directory -Force -Path $keeperFolder | Out-Null
        Copy-Item -Path (Join-Path (Split-Path $env:TD_KEEPER_EXE) '*') -Destination $keeperFolder -Recurse -Force
        Add-Type -AssemblyName System.Drawing
        $image = [System.Drawing.Image]::FromFile((Join-Path $root 'src\TerminalDeck.App\Assets\icons\app.png'))
        try {
          foreach ($size in @(50, 150)) {
            $bitmap = [System.Drawing.Bitmap]::new($size, $size)
            $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
            try {
              $graphics.Clear([System.Drawing.Color]::Transparent)
              $graphics.DrawImage($image, 0, 0, $size, $size)
              $bitmap.Save((Join-Path $layout "logo$size.png"), [System.Drawing.Imaging.ImageFormat]::Png)
            } finally { $graphics.Dispose(); $bitmap.Dispose() }
          }
        } finally { $image.Dispose() }
        $manifest = @"
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10" xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities" IgnorableNamespaces="uap rescap">
 <Identity Name="$packageName" Publisher="CN=TerminalDeck Keeper Tests" Version="1.0.0.0" ProcessorArchitecture="$($Platform.ToLowerInvariant())" />
 <Properties><DisplayName>Terminal Deck keeper tests</DisplayName><PublisherDisplayName>Terminal Deck tests</PublisherDisplayName><Logo>logo50.png</Logo></Properties>
 <Resources><Resource Language="en-us" /></Resources>
 <Dependencies><TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.19041.0" MaxVersionTested="10.0.26100.0" /></Dependencies>
 <Applications><Application Id="Tests" Executable="TerminalDeck.App.exe" EntryPoint="Windows.FullTrustApplication"><uap:VisualElements DisplayName="Terminal Deck keeper tests" Description="Isolated keeper integration tests" BackgroundColor="transparent" Square150x150Logo="logo150.png" Square44x44Logo="logo50.png" /></Application></Applications>
 <Capabilities><rescap:Capability Name="runFullTrust" /></Capabilities>
</Package>
"@
        Set-Content -LiteralPath (Join-Path $layout 'AppxManifest.xml') -Value $manifest -Encoding utf8
        $sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
        $tools = Get-ChildItem -LiteralPath $sdkBin -Directory | Sort-Object Name -Descending | Where-Object { Test-Path (Join-Path $_.FullName 'x64\makeappx.exe') } | Select-Object -First 1
        if (-not $tools) { throw 'The Windows SDK packaging tools are missing.' }
        $packageFile = Join-Path $testPackageRoot 'tests.msix'
        & (Join-Path $tools.FullName 'x64\makeappx.exe') pack /d $layout /p $packageFile /o
        if ($LASTEXITCODE -ne 0) { throw 'The keeper test MSIX did not pack.' }
        $certificate = New-SelfSignedCertificate -Type Custom -Subject 'CN=TerminalDeck Keeper Tests' -KeyUsage DigitalSignature -CertStoreLocation 'Cert:\CurrentUser\My' -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
        $cer = Join-Path $testPackageRoot 'tests.cer'
        Export-Certificate -Cert $certificate -FilePath $cer | Out-Null
        Import-Certificate -FilePath $cer -CertStoreLocation 'Cert:\LocalMachine\TrustedPeople' | Out-Null
        & (Join-Path $tools.FullName 'x64\signtool.exe') sign /fd SHA256 /sha1 $certificate.Thumbprint /s My $packageFile
        if ($LASTEXITCODE -ne 0) { throw 'The keeper test MSIX did not sign.' }
        Add-AppxPackage -Path $packageFile -ErrorAction Stop
        $registered = Get-AppxPackage -Name $packageName
        if (-not $registered -or $registered.IsDevelopmentMode) { throw 'The keeper test MSIX is not installed as a signed package.' }
        $oldKeeper = $env:TD_KEEPER_EXE
        try {
          $env:TD_KEEPER_EXE = Join-Path $registered.InstallLocation 'keeper\20000101000000000\TerminalDeck.Keeper.exe'
          $runner = Start-Process -FilePath (Join-Path $registered.InstallLocation 'TerminalDeck.App.exe') -ArgumentList ('"' + $installedTrx + '"') -PassThru -NoNewWindow
          if (-not $runner.WaitForExit(600000)) { throw 'The installed keeper test caller timed out.' }
          $runner.Refresh()
          $named.InstalledPackage = @(Results $installedTrx)
          if ($runner.ExitCode -ne 0 -or $named.InstalledPackage.Count -ne 6 -or @($named.InstalledPackage | Where-Object Outcome -ne 'Passed').Count -gt 0) {
            throw 'The installed keeper tests did not all pass.'
          }
        } finally { $env:TD_KEEPER_EXE = $oldKeeper }
        Note 'TEST OK     InstalledPackage (6 integration tests, signed installed caller and keeper)'
      } catch {
        $failedTests += 'InstalledPackage'
        Note ('TEST FAIL   InstalledPackage: ' + $_.Exception.Message)
      } finally {
        # Query by our unique name even when Add-AppxPackage completed just before an error.
        $cleanupErrors = [System.Collections.Generic.List[string]]::new()
        $cleanupPackage = $registered
        try {
          $foundPackage = Get-AppxPackage -Name $packageName -ErrorAction Stop
          if ($foundPackage) { $cleanupPackage = $foundPackage }
        } catch { $cleanupErrors.Add('package lookup') }
        if ($cleanupPackage -and $cleanupPackage.InstallLocation) {
          $ownedPrefix = $cleanupPackage.InstallLocation.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
          # Detached keepers and workers deliberately survive their launcher. Only
          # this unique package's images are ours; pin each process before using
          # its numeric identity, then end its tree (including its test shell).
          try {
            foreach ($candidate in @(Get-Process -ErrorAction Stop)) {
              $packageImage = $false
              try {
                $image = $candidate.Path
                if (-not $image -or -not $image.StartsWith($ownedPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
                $packageImage = $true
                $null = $candidate.Handle
                $ownedPid = $candidate.Id
                $ownedStarted = $candidate.StartTime.ToUniversalTime().Ticks
                $candidate.Refresh()
                if ($candidate.HasExited) { continue }
                if ($candidate.Id -ne $ownedPid -or $candidate.StartTime.ToUniversalTime().Ticks -ne $ownedStarted) { throw 'The owned process identity changed.' }
                $taskKill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                $null = & $taskKill /PID $ownedPid /T /F 2>&1
                if (-not $candidate.WaitForExit(15000)) { throw 'An owned process did not stop.' }
              } catch {
                # A previous tree stop may already have ended this snapshot's
                # process. Anything still alive from our package is a failure.
                if ($packageImage) {
                  try { if (-not $candidate.HasExited) { $cleanupErrors.Add('process tree stop') } }
                  catch { $cleanupErrors.Add('process identity check') }
                }
              } finally { $candidate.Dispose() }
            }
            foreach ($candidate in @(Get-Process -ErrorAction Stop)) {
              try {
                $image = $candidate.Path
                if ($image -and $image.StartsWith($ownedPrefix, [StringComparison]::OrdinalIgnoreCase)) { $cleanupErrors.Add('package process remains') }
              } catch {
                # System processes and unrelated processes that exited during
                # inventory need not expose their executable to this test.
                Write-Verbose 'Cleanup inventory skipped an unavailable process image.'
              } finally { $candidate.Dispose() }
            }
          } catch { $cleanupErrors.Add('process inventory') }
        }
        if ($runner) { $runner.Dispose() }
        try {
          Get-AppxPackage -Name $packageName -ErrorAction Stop | Remove-AppxPackage -ErrorAction Stop
          if (@(Get-AppxPackage -Name $packageName -ErrorAction Stop).Count -gt 0) { throw 'The test package is still registered.' }
        } catch { $cleanupErrors.Add('package removal') }
        if ($certificate) {
          foreach ($store in @('Cert:\LocalMachine\TrustedPeople\', 'Cert:\CurrentUser\My\')) {
            $entry = $store + $certificate.Thumbprint
            try {
              if (Test-Path -LiteralPath $entry -ErrorAction Stop) {
                if ($store -eq 'Cert:\CurrentUser\My\') { Remove-Item -LiteralPath $entry -DeleteKey -Force -Confirm:$false -ErrorAction Stop }
                else { Remove-Item -LiteralPath $entry -Force -Confirm:$false -ErrorAction Stop }
              }
              if (Test-Path -LiteralPath $entry -ErrorAction Stop) { throw 'A test certificate entry remains.' }
            } catch { $cleanupErrors.Add('certificate removal: ' + $store) }
          }
        }
        try {
          if (Test-Path -LiteralPath $testPackageRoot -ErrorAction Stop) { Remove-Item -LiteralPath $testPackageRoot -Recurse -Force -ErrorAction Stop }
          if (Test-Path -LiteralPath $testPackageRoot -ErrorAction Stop) { throw 'The test package scratch folder remains.' }
        } catch { $cleanupErrors.Add('scratch removal') }
        if ($cleanupErrors.Count -gt 0) {
          $failedTests += 'InstalledPackage cleanup'
          Note ('CLEAN FAIL  InstalledPackage: ' + (($cleanupErrors | Sort-Object -Unique) -join ', '))
        } else {
          Note 'CLEAN OK    InstalledPackage (owned process trees, registration, certificates and scratch removed)'
        }
      }
    } else {
      # Discovery only outside the throwaway runner: never start the wrongly identified test host.
      $project = 'src\TerminalDeck.Platform.Windows\Tests\TerminalDeck.Windows.Tests.csproj'
      & dotnet test $project -c $Configuration --no-build -nologo --list-tests --filter 'Group=InstalledPackage'
      Note 'TEST NOT RUN InstalledPackage: requires the signed test package on a disposable GitHub Windows runner.'
      if ($Configuration -eq 'Release') { $failedTests += 'InstalledPackage (not run)' }
    }
  }

  # 5. The golden vectors on their own line: the Windows code must make the Mac's exact bytes.
  # (Only where the Cloud code is present: the golden-vector tests arrive with it.)
  $hasVectors = -not $InstalledPackageOnly -and -not $HelpersOnly -and @(Get-ChildItem 'tests\TerminalDeck.Core.Tests' -Recurse -Filter 'CloudGoldenVectorTests.cs' -ErrorAction SilentlyContinue).Count -gt 0
  if ($HelpersOnly) { }
  elseif (-not $hasVectors) { Note 'VECTORS SKIP (no Cloud golden-vector tests in this source)' }
  elseif ($failedBuilds -notcontains 'tests\TerminalDeck.Core.Tests\TerminalDeck.Core.Tests.csproj') {
    & dotnet test 'tests\TerminalDeck.Core.Tests\TerminalDeck.Core.Tests.csproj' -c $Configuration --no-build -nologo `
      --filter 'FullyQualifiedName~CloudGoldenVectorTests|FullyQualifiedName~CloudMemoryW3Tests' --logger 'trx;LogFileName=golden.trx' --results-directory $out
    if ($LASTEXITCODE -ne 0) { $failedTests += 'golden vectors'; Note 'VECTORS FAIL' } else { Note 'VECTORS OK (43 Mac golden vectors + Swift memory records)' }
  }

  # 6. The named groups and the proof programs, by name and count.
  if ($proofs.Count -gt 0) {
    Note ''
    Note ("{0} proof programs (hand-run screenshot programs, not shipped):" -f $proofs.Count)
    foreach ($row in $proofs) { Note "  $row" }
  }
  if (-not $CloudOnly -and -not $HelpersOnly) {
    $why = @{
      RealPc = 'need a real PC with Claude Code, Codex and Gemini installed (run them there: build-and-test.ps1 -RealPc)'
      InstalledPackage = 'need the signed installed test caller (Release requires all six on the disposable GitHub runner)'
      Unix   = 'check the Linux server helper script with /bin/sh and run on Mac and Linux'
    }
    foreach ($group in @('RealPc', 'Unix', 'InstalledPackage')) {
      $rows = @($named[$group])
      Note ''
      Note ("{0} tests {1}:" -f $rows.Count, $why[$group])
      foreach ($row in $rows | Sort-Object Name) { Note ("  {0,-8} {1}" -f $row.Outcome, $row.Name) }
    }
    if ($env:GITHUB_STEP_SUMMARY) {
      Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value "### Windows tests in named groups`n"
      foreach ($group in @('RealPc', 'Unix', 'InstalledPackage')) {
        $rows = @($named[$group])
        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value ("**{0} tests {1}** (result on this machine in brackets)`n" -f $rows.Count, $why[$group])
        foreach ($row in $rows | Sort-Object Name) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value ("- ``{0}`` ({1})" -f $row.Name, $row.Outcome) }
        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value ''
      }
    }
  }
}
finally { Pop-Location }

Note ''
Note ("Builds failed: {0}; test runs failed: {1}" -f $failedBuilds.Count, $failedTests.Count)
Note "Summary: $summary"
if ($failedBuilds.Count -gt 0 -or $failedTests.Count -gt 0) { exit 1 }
exit 0
