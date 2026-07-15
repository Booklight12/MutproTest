[CmdletBinding()]
param(
    [int]$RuntimeTrials = 7,
    [int]$GenericBuildTrials = 3,
    [int]$SampleIntervalMs = 10
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$RustRoot = Join-Path $Root 'rustt'
$ZigRoot = Join-Path $Root 'zigt'
$ResultRoot = Join-Path $Root 'results'
$RustTarget = Join-Path $RustRoot 'target-extended'
$ZigCache = Join-Path $ZigRoot '.zig-cache-extended'
$ZigPrefix = Join-Path $ZigRoot 'zig-out-extended'
$RustGenericTarget = Join-Path $RustRoot 'target-generic-pressure'
$ZigGenericCache = Join-Path $ZigRoot '.zig-cache-generic-pressure'
$ZigGenericPrefix = Join-Path $ZigRoot 'zig-out-generic-pressure'
$env:RUSTFLAGS = '-C target-cpu=native'
$env:ZIG_GLOBAL_CACHE_DIR = Join-Path $Root '.bench-cache\zig-global'
New-Item -ItemType Directory -Force $ResultRoot, $env:ZIG_GLOBAL_CACHE_DIR | Out-Null

function Quote-Argument([string]$Value) {
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-MeasuredProcess {
    param(
        [Parameter(Mandatory)][string]$File,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [switch]$SampleMemory
    )
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $File
    $psi.Arguments = (($Arguments | ForEach-Object { Quote-Argument $_ }) -join ' ')
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $samples = [Collections.Generic.List[object]]::new()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    if (-not $process.Start()) { throw "Failed to start $File" }
    if ($SampleMemory) {
        while (-not $process.HasExited) {
            try {
                $process.Refresh()
                $samples.Add([pscustomobject]@{
                    TimeMs=$watch.Elapsed.TotalMilliseconds
                    WorkingSetBytes=[Int64]$process.WorkingSet64
                    PrivateBytes=[Int64]$process.PrivateMemorySize64
                    CpuMs=$process.TotalProcessorTime.TotalMilliseconds
                })
            } catch {}
            Start-Sleep -Milliseconds $SampleIntervalMs
        }
    } else {
        $process.WaitForExit()
    }
    $watch.Stop()
    $stdout = $process.StandardOutput.ReadToEnd().Trim()
    $stderr = $process.StandardError.ReadToEnd().Trim()
    $process.WaitForExit()
    $peakWorkingSet = 0L
    $peakPrivate = 0L
    $cpuMs = 0.0
    if ($samples.Count -gt 0) {
        $peakWorkingSet = [Int64](($samples | Measure-Object WorkingSetBytes -Maximum).Maximum)
        $peakPrivate = [Int64](($samples | Measure-Object PrivateBytes -Maximum).Maximum)
        $cpuMs = [double](($samples | Measure-Object CpuMs -Maximum).Maximum)
    }
    [pscustomobject]@{
        WallMs=$watch.Elapsed.TotalMilliseconds
        ExitCode=$process.ExitCode
        Stdout=$stdout
        Stderr=$stderr
        PeakWorkingSetBytes=$peakWorkingSet
        PeakPrivateBytes=$peakPrivate
        CpuMs=$cpuMs
        Samples=$samples
    }
}

function Assert-Success($Result, [string]$Description) {
    if ($Result.ExitCode -ne 0) {
        throw "$Description failed ($($Result.ExitCode))`n$($Result.Stdout)`n$($Result.Stderr)"
    }
}

function Remove-GeneratedPath([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $resolvedRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    $resolvedPath = [IO.Path]::GetFullPath($Path)
    if (-not $resolvedPath.StartsWith($resolvedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove path outside benchmark root: $resolvedPath"
    }
    Remove-Item -LiteralPath $resolvedPath -Recurse -Force
}

function Get-Percentile([double[]]$Values, [double]$P) {
    $ordered = @($Values | Sort-Object)
    if ($ordered.Count -eq 0) { return 0.0 }
    $index = [Math]::Max(0, [Math]::Ceiling($P * $ordered.Count) - 1)
    return [double]$ordered[$index]
}

function Get-Stats([object[]]$Rows) {
    $values = [double[]]@($Rows | ForEach-Object WallMs)
    [pscustomobject]@{
        Count=$values.Count
        MedianMs=Get-Percentile $values 0.50
        P95Ms=Get-Percentile $values 0.95
        P99Ms=Get-Percentile $values 0.99
        MinMs=[double](($values | Measure-Object -Minimum).Minimum)
        MaxMs=[double](($values | Measure-Object -Maximum).Maximum)
    }
}

function Get-MemorySlope([object[]]$Samples) {
    if ($Samples.Count -lt 4) { return 0.0 }
    $tail = @($Samples | Select-Object -Skip ([Math]::Floor($Samples.Count / 2)))
    $meanX = ($tail | Measure-Object TimeMs -Average).Average / 1000.0
    $meanY = ($tail | Measure-Object PrivateBytes -Average).Average / 1MB
    $numerator = 0.0
    $denominator = 0.0
    foreach ($sample in $tail) {
        $x = $sample.TimeMs / 1000.0
        $y = $sample.PrivateBytes / 1MB
        $numerator += ($x - $meanX) * ($y - $meanY)
        $denominator += ($x - $meanX) * ($x - $meanX)
    }
    if ($denominator -eq 0) { return 0.0 }
    return $numerator / $denominator
}

Write-Host 'Building extended runtime binaries with fixed policy...'
$env:CARGO_TARGET_DIR = $RustTarget
$rustBuild = Invoke-MeasuredProcess -File 'cargo' -Arguments @('build','--profile','maxperf','--bin','bench') -WorkingDirectory $RustRoot
Assert-Success $rustBuild 'Rust extended build'
$zigBuild = Invoke-MeasuredProcess -File 'zig' -Arguments @(
    'build','-Doptimize=ReleaseFast','--cache-dir','.zig-cache-extended','--prefix','zig-out-extended','bench'
) -WorkingDirectory $ZigRoot
Assert-Success $zigBuild 'Zig extended build'

$binaries = @{
    Rust=(Join-Path $RustTarget 'maxperf\bench.exe')
    Zig=(Join-Path $ZigPrefix 'bin\zigt-bench.exe')
}
$scenarios = @(
    [pscustomobject]@{Name='parallel-compute'; Category='threading'; Args=@('parallel','16','400000000')},
    [pscustomobject]@{Name='thread-spawn-join'; Category='threading'; Args=@('spawn','1000','16')},
    [pscustomobject]@{Name='atomic-contention'; Category='synchronization'; Args=@('atomic','16','5000000')},
    [pscustomobject]@{Name='mutex-contention'; Category='synchronization'; Args=@('mutex','16','1000000')},
    [pscustomobject]@{Name='alloc-fixed-64'; Category='allocator'; Args=@('alloc-fixed','2000000','64')},
    [pscustomobject]@{Name='alloc-mixed'; Category='allocator'; Args=@('alloc-mixed','500000')},
    [pscustomobject]@{Name='alloc-churn-64'; Category='allocator'; Args=@('alloc-churn','50000000','64')},
    [pscustomobject]@{Name='small-linked-objects'; Category='small-objects'; Args=@('small-objects','5000000')},
    [pscustomobject]@{Name='contiguous-small-objects'; Category='small-objects'; Args=@('vec-objects','10000000','100')},
    [pscustomobject]@{Name='default-hashmap'; Category='collections'; Args=@('hashmap','3000000')}
)
$stabilityScenarios = @(
    [pscustomobject]@{Name='parallel-long'; Category='stability'; Args=@('parallel','16','5000000000')},
    [pscustomobject]@{Name='atomic-long'; Category='stability'; Args=@('atomic','16','50000000')},
    [pscustomobject]@{Name='allocator-churn-long'; Category='stability'; Args=@('alloc-churn','500000000','64')}
)
$runRows = [Collections.Generic.List[object]]::new()

function Add-Run($Scenario, [string]$Language, [int]$Trial) {
    $result = Invoke-MeasuredProcess -File $binaries[$Language] -Arguments $Scenario.Args -WorkingDirectory $Root -SampleMemory
    Assert-Success $result "$Language $($Scenario.Name)"
    $text = ($result.Stdout + "`n" + $result.Stderr).Trim()
    $checksum = if ($text -match 'checksum=(\d+)') { $Matches[1] } else { '' }
    $runRows.Add([pscustomobject]@{
        Language=$Language
        Category=$Scenario.Category
        Scenario=$Scenario.Name
        Trial=$Trial
        Arguments=($Scenario.Args -join ' ')
        WallMs=$result.WallMs
        CpuMs=$result.CpuMs
        PeakWorkingSetMiB=$result.PeakWorkingSetBytes / 1MB
        PeakPrivateMiB=$result.PeakPrivateBytes / 1MB
        ExitCode=$result.ExitCode
        Checksum=$checksum
        PrivateMiBPerSecond=if ($Scenario.Category -eq 'stability') { Get-MemorySlope @($result.Samples) } else { 0.0 }
        SampleCount=$result.Samples.Count
    })
}

Write-Host "Running $($scenarios.Count) extended scenarios, $RuntimeTrials trials per language..."
foreach ($scenario in $scenarios) {
    for ($trial = 1; $trial -le $RuntimeTrials; $trial++) {
        $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
        foreach ($language in $order) { Add-Run $scenario $language $trial }
    }
}

Write-Host 'Running long threading, synchronization, and allocator stability workloads...'
foreach ($scenario in $stabilityScenarios) {
    foreach ($language in @('Rust','Zig')) { Add-Run $scenario $language 1 }
}

Write-Host "Measuring 128-instantiation generic compile pressure ($GenericBuildTrials project-clean trials)..."
$genericBuildRows = [Collections.Generic.List[object]]::new()
for ($trial = 1; $trial -le $GenericBuildTrials; $trial++) {
    $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
    foreach ($language in $order) {
        if ($language -eq 'Rust') {
            Remove-GeneratedPath $RustGenericTarget
            $env:CARGO_TARGET_DIR = $RustGenericTarget
            $result = Invoke-MeasuredProcess -File 'cargo' -Arguments @('build','--profile','maxperf','--bin','generic_stress') -WorkingDirectory $RustRoot
            Assert-Success $result 'Rust generic pressure build'
        } else {
            Remove-GeneratedPath $ZigGenericCache
            Remove-GeneratedPath $ZigGenericPrefix
            $result = Invoke-MeasuredProcess -File 'zig' -Arguments @(
                'build','-Doptimize=ReleaseFast','--cache-dir','.zig-cache-generic-pressure',
                '--prefix','zig-out-generic-pressure','generic-stress'
            ) -WorkingDirectory $ZigRoot
            Assert-Success $result 'Zig generic pressure build'
        }
        $genericBuildRows.Add([pscustomobject]@{Language=$language;Trial=$trial;WallMs=$result.WallMs})
    }
}

$rustGenericBin = Join-Path $RustGenericTarget 'maxperf\generic_stress.exe'
$zigGenericBin = Join-Path $ZigGenericPrefix 'bin\zigt-generic-stress.exe'
$rustGenericRun = Invoke-MeasuredProcess -File $rustGenericBin -WorkingDirectory $Root
$zigGenericRun = Invoke-MeasuredProcess -File $zigGenericBin -WorkingDirectory $Root
Assert-Success $rustGenericRun 'Rust generic stress run'
Assert-Success $zigGenericRun 'Zig generic stress run'
$rustGenericText = ($rustGenericRun.Stdout + "`n" + $rustGenericRun.Stderr)
$zigGenericText = ($zigGenericRun.Stdout + "`n" + $zigGenericRun.Stderr)
$rustGenericChecksum = if ($rustGenericText -match 'checksum=(\d+)') { $Matches[1] } else { '' }
$zigGenericChecksum = if ($zigGenericText -match 'checksum=(\d+)') { $Matches[1] } else { '' }

$checksumIssues = @()
foreach ($group in ($runRows | Group-Object Scenario)) {
    $checksums = @($group.Group | Select-Object -ExpandProperty Checksum -Unique)
    if ($checksums.Count -ne 1 -or [string]::IsNullOrEmpty($checksums[0])) {
        $checksumIssues += "$($group.Name): $($checksums.Count) distinct checksums"
    }
}
if ($rustGenericChecksum -ne $zigGenericChecksum -or [string]::IsNullOrEmpty($rustGenericChecksum)) {
    $checksumIssues += 'generic stress checksum mismatch'
}

$summary = [pscustomobject]@{
    Policy=[pscustomobject]@{
        Rust='maxperf: opt-level=3, fat LTO, codegen-units=1, panic=abort, target-cpu=native'
        Zig='ReleaseFast only; standard native target; no LTO/single-thread/strip overrides'
        Allocators='Rust default global allocator versus Zig std.heap.smp_allocator'
    }
    Runtime=@($runRows | Where-Object Category -ne 'stability' | Group-Object Language,Scenario | ForEach-Object {
        [pscustomobject]@{
            Language=$_.Group[0].Language
            Category=$_.Group[0].Category
            Scenario=$_.Group[0].Scenario
            Arguments=$_.Group[0].Arguments
            Stats=(Get-Stats $_.Group)
            MedianPeakWorkingSetMiB=(Get-Percentile ([double[]]@($_.Group | ForEach-Object PeakWorkingSetMiB)) 0.50)
            MedianPeakPrivateMiB=(Get-Percentile ([double[]]@($_.Group | ForEach-Object PeakPrivateMiB)) 0.50)
        }
    })
    Stability=@($runRows | Where-Object Category -eq 'stability')
    GenericCompile=@($genericBuildRows | Group-Object Language | ForEach-Object {
        [pscustomobject]@{
            Language=$_.Name
            Stats=(Get-Stats $_.Group)
            BinaryBytes=if ($_.Name -eq 'Rust') { (Get-Item $rustGenericBin).Length } else { (Get-Item $zigGenericBin).Length }
        }
    })
    GenericChecksum=$rustGenericChecksum
    ChecksumValidation=if ($checksumIssues.Count -eq 0) { 'passed' } else { $checksumIssues -join '; ' }
    Parameters=[pscustomobject]@{
        RuntimeTrials=$RuntimeTrials
        GenericBuildTrials=$GenericBuildTrials
        SampleIntervalMs=$SampleIntervalMs
    }
    Boundaries=@(
        'Thread tests use OS threads; they do not compare async runtimes or persistent language-specific thread pools.',
        'Default HashMap algorithms differ and represent standard-library behavior, not an identical hash algorithm.',
        'Generic pressure uses 128 const/comptime kernel instantiations with equal source-level work and checksum.',
        'No PGO, nightly Rust build-std, custom allocator replacement, or hand-written assembly.'
    )
}

$runRows | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $ResultRoot 'extended-runtime-runs.csv')
$genericBuildRows | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $ResultRoot 'extended-generic-build-runs.csv')
$summary | ConvertTo-Json -Depth 9 | Set-Content -Encoding UTF8 (Join-Path $ResultRoot 'extended-summary.json')
Write-Host "Extended results written to $ResultRoot"
$summary | ConvertTo-Json -Depth 9
