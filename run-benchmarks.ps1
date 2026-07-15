[CmdletBinding()]
param(
    [int]$BuildTrials = 5,
    [int]$IncrementalTrials = 10,
    [int]$RuntimeTrials = 7,
    [int]$StartupTrials = 50,
    [UInt64]$ComputeIterations = 1000000000,
    [UInt64]$MemoryElements = 16000000,
    [UInt64]$MemoryPasses = 100,
    [UInt64]$StabilityPasses = 2500,
    [int]$SampleIntervalMs = 10
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$RustRoot = Join-Path $Root 'rustt'
$ZigRoot = Join-Path $Root 'zigt'
$ResultRoot = Join-Path $Root 'results'
$ZigGlobalCache = Join-Path $Root '.bench-cache\zig-global'
$env:ZIG_GLOBAL_CACHE_DIR = $ZigGlobalCache

New-Item -ItemType Directory -Force $ResultRoot, $ZigGlobalCache | Out-Null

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
                    TimeMs = $watch.Elapsed.TotalMilliseconds
                    WorkingSetBytes = [Int64]$process.WorkingSet64
                    PrivateBytes = [Int64]$process.PrivateMemorySize64
                    CpuMs = $process.TotalProcessorTime.TotalMilliseconds
                })
            } catch {
                # The process can exit between HasExited and property access.
            }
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
        WallMs = $watch.Elapsed.TotalMilliseconds
        ExitCode = $process.ExitCode
        Stdout = $stdout
        Stderr = $stderr
        PeakWorkingSetBytes = $peakWorkingSet
        PeakPrivateBytes = $peakPrivate
        CpuMs = $cpuMs
        Samples = $samples
    }
}

function Remove-LocalGeneratedPath([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $resolvedRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    $resolvedPath = [IO.Path]::GetFullPath($Path)
    if (-not $resolvedPath.StartsWith($resolvedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to remove path outside benchmark root: $resolvedPath"
    }
    Remove-Item -LiteralPath $resolvedPath -Recurse -Force
}

function Assert-Success($Result, [string]$Description) {
    if ($Result.ExitCode -ne 0) {
        throw "$Description failed ($($Result.ExitCode))`n$($Result.Stdout)`n$($Result.Stderr)"
    }
}

function Build-Rust([switch]$Clean) {
    if ($Clean) { Remove-LocalGeneratedPath (Join-Path $RustRoot 'target') }
    $result = Invoke-MeasuredProcess -File 'cargo' -Arguments @('build','--release','--bin','baseline') -WorkingDirectory $RustRoot
    Assert-Success $result 'Rust build'
    return $result
}

function Build-Zig([switch]$Clean) {
    if ($Clean) {
        Remove-LocalGeneratedPath (Join-Path $ZigRoot '.zig-cache')
        Remove-LocalGeneratedPath (Join-Path $ZigRoot 'zig-out')
    }
    $result = Invoke-MeasuredProcess -File 'zig' -Arguments @('build','-Doptimize=ReleaseFast','baseline') -WorkingDirectory $ZigRoot
    Assert-Success $result 'Zig build'
    return $result
}

function Get-DirectoryBytes([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0L }
    return [Int64]((Get-ChildItem -LiteralPath $Path -Recurse -File | Measure-Object Length -Sum).Sum)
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
        Count = $values.Count
        MedianMs = Get-Percentile $values 0.50
        P95Ms = Get-Percentile $values 0.95
        P99Ms = Get-Percentile $values 0.99
        MinMs = [double](($values | Measure-Object -Minimum).Minimum)
        MaxMs = [double](($values | Measure-Object -Maximum).Maximum)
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

$rustBin = Join-Path $RustRoot 'target\release\baseline.exe'
$zigBin = Join-Path $ZigRoot 'zig-out\bin\zigt-baseline.exe'
$buildRows = [Collections.Generic.List[object]]::new()
$runRows = [Collections.Generic.List[object]]::new()

Write-Host 'Warming compiler and shared caches (not measured)...'
Build-Rust -Clean | Out-Null
Build-Zig -Clean | Out-Null

Write-Host "Measuring $BuildTrials project-clean release builds per language..."
for ($trial = 1; $trial -le $BuildTrials; $trial++) {
    $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
    foreach ($language in $order) {
        $result = if ($language -eq 'Rust') { Build-Rust -Clean } else { Build-Zig -Clean }
        $buildRows.Add([pscustomobject]@{ Language=$language; Kind='project-clean'; Trial=$trial; WallMs=$result.WallMs })
    }
}

Write-Host "Measuring $IncrementalTrials no-change release builds per language..."
for ($trial = 1; $trial -le $IncrementalTrials; $trial++) {
    $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
    foreach ($language in $order) {
        $result = if ($language -eq 'Rust') { Build-Rust } else { Build-Zig }
        $buildRows.Add([pscustomobject]@{ Language=$language; Kind='no-change'; Trial=$trial; WallMs=$result.WallMs })
    }
}

$binaries = @{
    Rust = $rustBin
    Zig = $zigBin
}

function Add-Run([string]$Language, [string]$Mode, [int]$Trial, [string[]]$Arguments, [switch]$SampleMemory) {
    $result = Invoke-MeasuredProcess -File $binaries[$Language] -Arguments $Arguments -WorkingDirectory $Root -SampleMemory:$SampleMemory
    Assert-Success $result "$Language $Mode"
    $text = ($result.Stdout + "`n" + $result.Stderr).Trim()
    $checksum = if ($text -match 'checksum=(\d+)') { $Matches[1] } else { '' }
    $runRows.Add([pscustomobject]@{
        Language = $Language
        Mode = $Mode
        Trial = $Trial
        WallMs = $result.WallMs
        CpuMs = $result.CpuMs
        PeakWorkingSetMiB = $result.PeakWorkingSetBytes / 1MB
        PeakPrivateMiB = $result.PeakPrivateBytes / 1MB
        ExitCode = $result.ExitCode
        Checksum = $checksum
        PrivateMiBPerSecond = if ($Mode -eq 'stability') { Get-MemorySlope @($result.Samples) } else { 0.0 }
        SampleCount = $result.Samples.Count
    })
}

Write-Host "Measuring compute and memory workloads ($RuntimeTrials trials each)..."
foreach ($mode in @('compute','memory')) {
    for ($trial = 1; $trial -le $RuntimeTrials; $trial++) {
        $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
        foreach ($language in $order) {
            $arguments = if ($mode -eq 'compute') {
                @('compute', [string]$ComputeIterations)
            } else {
                @('memory', [string]$MemoryElements, [string]$MemoryPasses)
            }
            Add-Run $language $mode $trial $arguments -SampleMemory
        }
    }
}

Write-Host "Measuring process startup latency ($StartupTrials trials each)..."
for ($trial = 1; $trial -le $StartupTrials; $trial++) {
    $order = if ($trial % 2) { @('Rust','Zig') } else { @('Zig','Rust') }
    foreach ($language in $order) { Add-Run $language 'startup' $trial @('noop') }
}

Write-Host "Running fixed-buffer stability workload ($StabilityPasses passes each)..."
foreach ($language in @('Rust','Zig')) {
    Add-Run $language 'stability' 1 @('memory', [string]$MemoryElements, [string]$StabilityPasses) -SampleMemory
}

$checksumIssues = @()
foreach ($mode in @('compute','memory')) {
    $checksums = @($runRows | Where-Object Mode -eq $mode | Select-Object -ExpandProperty Checksum -Unique)
    if ($checksums.Count -ne 1 -or [string]::IsNullOrEmpty($checksums[0])) {
        $checksumIssues += "$mode produced $($checksums.Count) distinct checksums"
    }
}

$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
$os = Get-CimInstance Win32_OperatingSystem
$environment = [pscustomobject]@{
    Timestamp = (Get-Date).ToString('o')
    OS = "$($os.Caption) $($os.Version) build $($os.BuildNumber)"
    CPU = $cpu.Name.Trim()
    PhysicalCores = $cpu.NumberOfCores
    LogicalProcessors = $cpu.NumberOfLogicalProcessors
    MemoryMiB = [Math]::Round($os.TotalVisibleMemorySize / 1024.0, 0)
    PowerShell = $PSVersionTable.PSVersion.ToString()
    Rustc = (& rustc -V)
    Cargo = (& cargo -V)
    Zig = (& zig version)
    ZigGlobalCachePolicy = 'workspace-local shared cache, warmed once and retained; excluded from project disk size'
}

$artifactRows = @(
    [pscustomobject]@{
        Language='Rust'
        BinaryBytes=(Get-Item -LiteralPath $rustBin).Length
        ProjectBuildBytes=(Get-DirectoryBytes (Join-Path $RustRoot 'target'))
    },
    [pscustomobject]@{
        Language='Zig'
        BinaryBytes=(Get-Item -LiteralPath $zigBin).Length
        ProjectBuildBytes=(Get-DirectoryBytes (Join-Path $ZigRoot '.zig-cache')) + (Get-DirectoryBytes (Join-Path $ZigRoot 'zig-out'))
    }
)

$summary = [pscustomobject]@{
    Build = @($buildRows | Group-Object Language,Kind | ForEach-Object {
        [pscustomobject]@{ Language=$_.Group[0].Language; Kind=$_.Group[0].Kind; Stats=(Get-Stats $_.Group) }
    })
    Runtime = @($runRows | Where-Object Mode -ne 'stability' | Group-Object Language,Mode | ForEach-Object {
        [pscustomobject]@{
            Language=$_.Group[0].Language
            Mode=$_.Group[0].Mode
            Stats=(Get-Stats $_.Group)
            MedianPeakWorkingSetMiB=(Get-Percentile ([double[]]@($_.Group | ForEach-Object PeakWorkingSetMiB)) 0.50)
            MedianPeakPrivateMiB=(Get-Percentile ([double[]]@($_.Group | ForEach-Object PeakPrivateMiB)) 0.50)
        }
    })
    Stability = @($runRows | Where-Object Mode -eq 'stability')
    Artifacts = $artifactRows
    ChecksumValidation = if ($checksumIssues.Count -eq 0) { 'passed' } else { $checksumIssues -join '; ' }
    Parameters = [pscustomobject]@{
        ComputeIterations=$ComputeIterations
        MemoryElements=$MemoryElements
        MemoryPasses=$MemoryPasses
        StabilityPasses=$StabilityPasses
        SampleIntervalMs=$SampleIntervalMs
    }
}

$environment | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $ResultRoot 'environment.json')
$buildRows | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $ResultRoot 'build-runs.csv')
$runRows | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $ResultRoot 'runtime-runs.csv')
$summary | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 (Join-Path $ResultRoot 'summary.json')

Write-Host "Results written to $ResultRoot"
$summary | ConvertTo-Json -Depth 8
