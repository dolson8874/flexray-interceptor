param([string]$VivadoBin = 'C:\Xilinx\Vivado\2024.2\bin')
$ErrorActionPreference = 'Stop'
$repoPath = Split-Path -Parent $PSScriptRoot
$sourcePath = Join-Path $repoPath 'flexray-interceptor-vivado.srcs/sources_1/imports/flexray-interceptor-dolson8874'
$newPath = Join-Path $repoPath 'flexray-interceptor-vivado.srcs/sources_1/new'
$buildPath = Join-Path $PSScriptRoot 'root_cause.sim'
New-Item -ItemType Directory -Force -Path $buildPath | Out-Null
$baseline = & git -C $repoPath show 'fe75f17b64454be4520f1a53e6db355ab73a267a:flexray-interceptor-vivado.srcs/sources_1/imports/flexray-interceptor-dolson8874/flexray_torque_intercept.vhd'
if ($LASTEXITCODE) { throw 'Cannot read original build6 baseline' }
[IO.File]::WriteAllText((Join-Path $buildPath 'baseline.vhd'), (($baseline -join [Environment]::NewLine).Replace('flexray_torque_intercept','root_baseline_intercept')), [Text.UTF8Encoding]::new($false))
Push-Location $buildPath
try {
    & (Join-Path $VivadoBin 'xvlog.bat') (Join-Path $VivadoBin '../data/verilog/src/glbl.v')
    if ($LASTEXITCODE) { throw 'Global model compile failed' }
    $files = @('flexray_pkg.vhd','flexray_torque_intercept.vhd') | ForEach-Object { Join-Path $sourcePath $_ }
    $files += @('flexray_can_queue.vhd','flexray_log_can_diagnostics.vhd') | ForEach-Object { Join-Path $newPath $_ }
    $files += 'baseline.vhd', (Join-Path $PSScriptRoot 'flexray_reference_pkg.vhd'), (Join-Path $PSScriptRoot 'root_cause_tb.vhd')
    & (Join-Path $VivadoBin 'xvhdl.bat') --2008 @files
    if ($LASTEXITCODE) { throw 'Root-cause compile failed' }
    & (Join-Path $VivadoBin 'xelab.bat') --rangecheck work.root_cause_tb work.glbl -L xpm -s root_cause
    if ($LASTEXITCODE) { throw 'Root-cause elaboration failed' }
    & (Join-Path $VivadoBin 'xsim.bat') root_cause -runall -log root_cause.log
    if ($LASTEXITCODE) { throw 'Root-cause simulation failed' }
    $log = Get-Content -LiteralPath root_cause.log -Raw
    if ($log -notmatch 'TEST_SUMMARY root_cause failures=0 cases=10' -or $log -match '(?m)^(Error|Failure|Fatal):') { throw 'Root-cause assertions failed' }
    Copy-Item -LiteralPath root_diagnostics.csv -Destination diagnostics.csv
    & (Join-Path $repoPath 'scripts/decode_route_diagnostics.ps1') -Results $buildPath
    if (@(Import-Csv root_captures.csv | Where-Object { $_.crc_valid -eq 'True' }).Count -lt 10) { throw 'Offline decoder did not verify ten captures' }
    & (Join-Path $PSScriptRoot 'test_root_decoder.ps1') -Results $buildPath
} finally { Pop-Location }
