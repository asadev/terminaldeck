<#
  Focused Windows UI release gate. The source-owned scope names only touched test classes. Windows only; no app launch,
  installation, RealPc/Unix groups, global vectors or unfiltered test run.
  Builds only the selected test projects; -BuildApp also builds the shipped app. Each test project is invoked exactly once. Does not retry failures.
  -ScratchRoot defaults to RUNNER_TEMP\TD-test or TEMP\TD-test. A private PC can
  explicitly use -ScratchRoot C:\TD-test; never uses the working install/data.
  -LinkNative is optional here; the release workflow supplies the packaged DLLs.
#>
[CmdletBinding()]
param(
  [ValidateSet('Debug', 'Release')] [string] $Configuration = 'Release',
  [ValidateSet('x64', 'ARM64')] [string] $Platform = 'x64',
  [string] $ScratchRoot = '',
  [string] $LinkNative = '',
  [switch] $BuildApp
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'The UI release check must run on Windows.' }
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $ScratchRoot) {
  $base = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
  $ScratchRoot = Join-Path $base 'TD-test'
}
if (-not [IO.Path]::IsPathFullyQualified($ScratchRoot)) { throw 'ScratchRoot must be an absolute scratch path.' }
$run = (Get-Date -Format 'yyyyMMdd-HHmmss-fff') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$scratch = Join-Path $ScratchRoot $run
$out = Join-Path $root ".artifacts\windows-check\ui\$run"
New-Item -ItemType Directory -Force -Path $scratch, $out | Out-Null
$summary = Join-Path $out 'summary.txt'
$receipt = [ordered]@{ mode = 'ui'; startedAt = (Get-Date -Format o); configuration = $Configuration; platform = $Platform; scratch = $scratch; sourceCommit = ''; part = ''; builds = @(); tests = @(); outcome = 'running' }
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
$env:DOTNET_NOLOGO = '1'
$PSNativeCommandUseErrorActionPreference = $false
function Note([string] $line) { Write-Host $line; Add-Content -LiteralPath $summary -Value $line }
function Invoke-Dotnet([string[]] $Arguments, [string] $Log, [switch] $AllowFailure) {
  & dotnet @Arguments 2>&1 | Tee-Object -FilePath (Join-Path $out $Log) | Out-Host
  if ($AllowFailure) { return $LASTEXITCODE }
  if ($LASTEXITCODE -ne 0) { throw "dotnet failed ($LASTEXITCODE): $($Arguments -join ' ')" }
}
function Selection([string[]] $Names) {
  '(' + (($Names | ForEach-Object { "FullyQualifiedName~$_" }) -join '|') + ')&Group!=RealPc&Group!=Unix&Group!=InstalledPackage'
}
function Built([string] $Folder, [string] $File) {
  $found = @(Get-ChildItem -LiteralPath (Join-Path $root $Folder) -Recurse -File -Filter $File |
    Where-Object { $_.FullName -match "\\bin\\($Platform\\)?$Configuration\\" -and $_.FullName -notmatch '\\(ref|obj)\\' } |
    Sort-Object @{ Expression = { $_.FullName -match "\\bin\\$Platform\\" }; Descending = $true }, @{ Expression = { $_.LastWriteTimeUtc }; Descending = $true })
  if (-not $found.Count) { throw "$File was not built under $Folder." }
  $found[0].FullName
}
# The reviewed release scope is committed with each part, so CI and receipts name the same classes.
$scope = Get-Content (Join-Path $PSScriptRoot 'ui-check-scope.json') -Raw | ConvertFrom-Json
if ($scope.part -notin @('A', 'B', 'C') -or @($scope.checks).Count -eq 0) { throw 'The UI part and focused test selection are missing.' }
$checks = @($scope.checks | ForEach-Object {
  if ($_.project -notmatch '^(tests|src)\\[A-Za-z0-9._\\-]+\.csproj$' -or @($_.names).Count -eq 0 -or @($_.names | Where-Object { $_ -notmatch '^[A-Za-z0-9_.]+$' }).Count) {
    throw 'Each focused UI check needs a project and explicit class names.'
  }
  @{ Project = $_.project; Names = @($_.names) }
})
$priorTemp = $env:TEMP; $priorTmp = $env:TMP
$priorHoot = $env:TD_HOOT_TEST_ROOT; $priorChat = $env:TD_CHAT_PROOF_ROOT
$priorDependencies = @{}
foreach ($name in 'TD_KEEPER_EXE', 'TD_CHAT_WORKER_HOST', 'TD_SERVERS_ASKPASS', 'TD_SERVERS_PROOF_ROOT') {
  $priorDependencies[$name] = [Environment]::GetEnvironmentVariable($name)
}
Push-Location $root
try {
  $receipt.sourceCommit = (& git rev-parse HEAD).Trim(); $receipt.part = $scope.part
  Note "UI check $($receipt.startedAt); commit=$($receipt.sourceCommit); configuration=$Configuration; platform=$Platform"
  Note "Scratch $scratch; receipts $out"
  $env:TEMP = $scratch; $env:TMP = $scratch
  $env:TD_HOOT_TEST_ROOT = Join-Path $scratch 'hoot'; $env:TD_CHAT_PROOF_ROOT = Join-Path $scratch 'chat'
  New-Item -ItemType Directory -Force -Path $env:TD_HOOT_TEST_ROOT, $env:TD_CHAT_PROOF_ROOT | Out-Null
  # The focused scope includes native worker, chat and SSH helper cases. Supply
  # their real scratch-built dependencies just as the full release gate does.
  foreach ($dependency in @('src\TerminalDeck.Keeper\TerminalDeck.Keeper.csproj', 'tests\TerminalDeck.Chat.WorkerHost\TerminalDeck.Chat.WorkerHost.csproj', 'tests\TerminalDeck.Servers.Askpass\TerminalDeck.Servers.Askpass.csproj')) {
    $name = [IO.Path]::GetFileNameWithoutExtension($dependency)
    Invoke-Dotnet @('build', $dependency, '-c', $Configuration, "-p:Platform=$Platform", '-nologo', '-v', 'minimal') "$name.dependency.log"
  }
  $env:TD_KEEPER_EXE = Built 'src\TerminalDeck.Keeper' 'TerminalDeck.Keeper.exe'
  $env:TD_CHAT_WORKER_HOST = Built 'tests\TerminalDeck.Chat.WorkerHost' 'TerminalDeck.Chat.WorkerHost.exe'
  $env:TD_SERVERS_ASKPASS = Built 'tests\TerminalDeck.Servers.Askpass' 'TerminalDeck.Servers.Askpass.exe'
  # The SSH fixture deliberately refuses every root outside this test-only tree.
  $env:TD_SERVERS_PROOF_ROOT = if ($scratch.StartsWith('C:\TD-test\', [StringComparison]::OrdinalIgnoreCase)) { Join-Path $scratch 'servers' } else { Join-Path 'C:\TD-test' $run }
  New-Item -ItemType Directory -Force -Path $env:TD_SERVERS_PROOF_ROOT | Out-Null
  if (@($checks.Names | Where-Object { $_ -like 'TerminalDeck.Windows.Tests.Link.*' }).Count -and -not $LinkNative) {
    $LinkNative = Join-Path $root '.artifacts\link-native'
    & (Join-Path $root 'src\TerminalDeck.Link.Native\build.ps1') -Out $LinkNative
    if ($LASTEXITCODE -ne 0) { throw 'The pinned direct-link test dependency did not build.' }
  }
  $projects = @($checks | ForEach-Object { $_.Project })
  if ($BuildApp) { $projects = @('src\TerminalDeck.App\TerminalDeck.App.csproj') + $projects }
  foreach ($project in $projects) {
    $name = [IO.Path]::GetFileNameWithoutExtension($project)
    $arguments = @('build', $project, '-c', $Configuration, "-p:Platform=$Platform", '-nologo', '-v', 'minimal')
    if ($LinkNative) { $arguments += "-p:TdLinkNative=$LinkNative" }
    Invoke-Dotnet $arguments "$name.build.log"
    $receipt.builds += [ordered]@{ project = $project; outcome = 'passed' }
    Note "BUILD OK $project"
  }
  foreach ($check in $checks) {
    $project = $check.Project; $name = [IO.Path]::GetFileNameWithoutExtension($project)
    $filter = Selection $check.Names
    Note "FILTER $project $filter"
    $arguments = @('test', $project, '-c', $Configuration, "-p:Platform=$Platform", '--no-build', '--no-restore', '-nologo', '--filter', $filter,
      '--logger', "trx;LogFileName=$name.trx", '--results-directory', $out, '--', 'xUnit.ParallelizeTestCollections=false')
    $testExit = Invoke-Dotnet $arguments "$name.test.log" -AllowFailure
    $trx = Join-Path $out "$name.trx"
    if (-not (Test-Path -LiteralPath $trx)) { throw "No result receipt for $project." }
    $xml = [xml](Get-Content -Raw -LiteralPath $trx)
    $results = @($xml.GetElementsByTagName('UnitTestResult'))
    if ($results.Count -eq 0) { throw "The focused filter selected zero tests in $project." }
    $passed = @($results | Where-Object { $_.outcome -eq 'Passed' }).Count
    $failed = @($results | Where-Object { $_.outcome -eq 'Failed' }).Count
    $other = $results.Count - $passed - $failed
    $receipt.tests += [ordered]@{ project = $project; filter = $filter; total = $results.Count; passed = $passed; failed = $failed; skippedOrOther = $other; trx = $trx }
    Note "TEST $project total=$($results.Count) passed=$passed failed=$failed skipped/other=$other"
    if ($testExit -ne 0 -or $failed -gt 0 -or $passed -eq 0) { throw "Focused tests did not pass in $project." }
  }
  if ($env:GITHUB_ACTIONS -eq 'true') {
    # Reuse the unchanged installed-caller trust gate on the disposable runner.
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build-and-test.ps1') -Configuration $Configuration -Platform $Platform -InstalledPackageOnly
    if ($LASTEXITCODE -ne 0) { throw 'The six installed-package integration tests did not pass.' }
    $installed = Join-Path $root '.artifacts\windows-check\InstalledPackage.trx'
    Copy-Item -LiteralPath $installed -Destination (Join-Path $out 'InstalledPackage.trx')
    $xml = [xml](Get-Content -Raw -LiteralPath $installed)
    $rows = @($xml.GetElementsByTagName('UnitTestResult'))
    if ($rows.Count -ne 6 -or @($rows | Where-Object outcome -ne 'Passed').Count) { throw 'Expected six Passed installed-package results.' }
    $receipt['installedPackage'] = @($rows | ForEach-Object { @{ name = $_.testName; outcome = $_.outcome } })
    foreach ($row in $rows) { Note ("InstalledPackage {0}: {1}" -f $row.testName, $row.outcome) }
  }
  $receipt.outcome = 'passed'
  Note "PASS: $($checks.Count) focused test-project invocations; no RealPc, Unix, global vectors or whole-suite invocation."
}
catch {
  $receipt.outcome = 'failed'
  Note "FAIL $($_.Exception.Message)"
  throw
}
finally {
  $receipt['finishedAt'] = Get-Date -Format o
  $receipt | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'receipt.json')
  $env:TEMP = $priorTemp; $env:TMP = $priorTmp
  $env:TD_HOOT_TEST_ROOT = $priorHoot; $env:TD_CHAT_PROOF_ROOT = $priorChat
  foreach ($name in $priorDependencies.Keys) { [Environment]::SetEnvironmentVariable($name, $priorDependencies[$name]) }
  Pop-Location
  Write-Host "Receipts: $out"
}
