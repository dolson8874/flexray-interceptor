param([Parameter(Mandatory=$true)][string]$Results)
$ErrorActionPreference = 'Stop'
$repoPath = Split-Path -Parent $PSScriptRoot
$decodePath = Join-Path $repoPath 'scripts/decode_route_diagnostics.ps1'
$captures = @(Import-Csv (Join-Path $Results 'root_captures.csv') | Where-Object { $_.crc_valid -eq 'True' })
if ($captures.Count -lt 2) { throw 'Two real simulated captures required' }
function New-WordRows($capture) {
    $words = $capture.record_hex -split ' '
    for ($i=0;$i -lt 64;$i++) {
        $value=[Convert]::ToUInt32($words[$i],16)
        $bytes=[BitConverter]::GetBytes($value)
        $hex='32{0:X2}{1}{2:X2}A6' -f ($i%256),(-join ($bytes | ForEach-Object { '{0:X2}' -f $_ })),$i
        [pscustomobject]@{time_s=($i*0.1).ToString('F3',[Globalization.CultureInfo]::InvariantCulture);source=0;length=8;data_hex=$hex}
    }
}
function Check-Fixture($name,$rows,$expectedCount,$expectedValid) {
    $path=Join-Path $Results $name
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    $rows | Export-Csv (Join-Path $path 'diagnostics.csv') -NoTypeInformation
    & $decodePath -Results $path | Out-Null
    $decoded=@(Import-Csv (Join-Path $path 'root_captures.csv'))
    if ($decoded.Count -ne $expectedCount) { throw "$name assembly count mismatch" }
    if ($expectedCount -gt 0 -and $decoded[0].crc_valid -ne $expectedValid) { throw "$name CRC result mismatch" }
}
$first=@(New-WordRows $captures[0]);$second=@(New-WordRows $captures[1])
Check-Fixture 'decoder_complete' $first 1 'True'
Check-Fixture 'decoder_missing_word' @($first | Where-Object { $_.data_hex.Substring(12,2) -ne '11' }) 0 ''
$corrupt=@(New-WordRows $captures[0])
$oldByte=[Convert]::ToByte($corrupt[17].data_hex.Substring(4,2),16)
$corrupt[17].data_hex=$corrupt[17].data_hex.Substring(0,4)+('{0:X2}' -f ($oldByte -bxor 1))+$corrupt[17].data_hex.Substring(6)
Check-Fixture 'decoder_corrupt_word' $corrupt 1 'False'
$mixed=@($first[0..31]) + @($second[32..63])
Check-Fixture 'decoder_mixed_capture' $mixed 1 'False'
$duplicate=@($first[0..20]) + @($first[20]) + @($first[21..63])
Check-Fixture 'decoder_duplicate_word' $duplicate 1 'True'
Write-Output 'ROOT_DECODER_NEGATIVE_TESTS_PASS cases=5'
