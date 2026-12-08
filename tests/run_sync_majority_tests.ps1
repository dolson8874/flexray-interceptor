param([string]$VivadoBin = 'C:\Xilinx\Vivado\2024.2\bin')
$ErrorActionPreference = 'Stop'
$repoPath = Split-Path -Parent $PSScriptRoot
$sourcePath = Join-Path $repoPath 'flexray-interceptor-vivado.srcs/sources_1/imports/flexray-interceptor-dolson8874'
$buildPath = Join-Path $PSScriptRoot 'sync_majority.sim'
$encoding = [Text.UTF8Encoding]::new($false)
New-Item -ItemType Directory -Force -Path $buildPath | Out-Null

$baseline = & git -C $repoPath show 'f98f5b52029019010f34d098be996c04073cf439:flexray-interceptor-vivado.srcs/sources_1/imports/flexray-interceptor-dolson8874/flexray_torque_intercept.vhd'
if ($LASTEXITCODE) { throw 'Cannot read the build 5 baseline' }
$baseline = ($baseline -join [Environment]::NewLine).Replace('flexray_torque_intercept', 'build5_torque_intercept')
[IO.File]::WriteAllText((Join-Path $buildPath 'build5_torque_intercept.vhd'), $baseline, $encoding)

# Negative control retains the original single-sample transmit CRC.
# This reproduces the corruption caused by changing only the receive decoder.
$split = [IO.File]::ReadAllText((Join-Path $sourcePath 'flexray_torque_intercept.vhd'))
foreach ($anchor in @('if tick_cnt = 4 and is_overriding', 'if (voted_rx xor v_computed_crc(23))')) {
    if (!$split.Contains($anchor)) { throw "CRC control requires updating for source change $anchor" }
}
$split = $split.Replace('flexray_torque_intercept', 'split_crc_intercept')
$split = $split.Replace('if tick_cnt = 4 and is_overriding', 'if tick_cnt = 3 and is_overriding')
$split = $split.Replace('if (voted_rx xor v_computed_crc(23))', 'if (rx xor v_computed_crc(23))')
[IO.File]::WriteAllText((Join-Path $buildPath 'split_crc_intercept.vhd'), $split, $encoding)

Push-Location $buildPath
try {
    $files = @('flexray_pkg.vhd','flexray_rx.vhd','flexray_torque_intercept.vhd') | ForEach-Object { Join-Path $sourcePath $_ }
    $files += (Join-Path $PSScriptRoot 'flexray_reference_pkg.vhd'), 'build5_torque_intercept.vhd',
        'split_crc_intercept.vhd', (Join-Path $PSScriptRoot 'sync_majority_tb.vhd')
    & (Join-Path $VivadoBin 'xvhdl.bat') --2008 @files
    if ($LASTEXITCODE) { throw 'Majority regression compile failed' }
    & (Join-Path $VivadoBin 'xelab.bat') --rangecheck work.sync_majority_tb -s sync_majority
    if ($LASTEXITCODE) { throw 'Majority regression elaboration failed' }
    & (Join-Path $VivadoBin 'xsim.bat') sync_majority -runall -log sync_majority.log
    if ($LASTEXITCODE) { throw 'Majority regression simulation failed' }
    $log = Get-Content -LiteralPath sync_majority.log -Raw
    if ($log -notmatch 'TEST_SUMMARY sync_majority failures=0' -or $log -match '(?m)^(Error|Failure|Fatal):') {
        throw 'Majority sampling or transmit CRC regression failed'
    }
} finally { Pop-Location }