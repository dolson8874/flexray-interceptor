param(
    [Parameter(Mandatory=$true)][string]$Results,
    [ValidateSet(0,100,1000)][int]$EventTickUs=0
)
$ErrorActionPreference = 'Stop'
$pending = @{}
$snapshots = [System.Collections.Generic.List[object]]::new()
$identities = [System.Collections.Generic.List[object]]::new()
$extensions = [System.Collections.Generic.List[object]]::new()
$eventPending = @{}
$eventSchema = @{}
$events = [System.Collections.Generic.List[object]]::new()
$invalid = 0
foreach ($row in (Import-Csv (Join-Path $Results 'diagnostics.csv'))) {
    if ([int]$row.length -ne 8) { $invalid++; continue }
    $bytes = [byte[]]::new(8)
    for ($index = 0; $index -lt 8; $index++) { $bytes[$index] = [Convert]::ToByte($row.data_hex.Substring($index*2,2),16) }
    $time = [double]::Parse($row.time_s,[Globalization.CultureInfo]::InvariantCulture)
    if ($bytes[0] -eq 0x2F) {
        $eventPending.Remove([int]$row.source)
        $identities.Add([pscustomobject]@{time_s=$time;source=[int]$row.source;firmware=('{0}.{1}.{2}' -f $bytes[1],$bytes[2],$bytes[3]);build_id=[BitConverter]::ToUInt32($bytes,4)})
        continue
    }
    if ($bytes[0] -ge 0x28 -and $bytes[0] -le 0x2E) {
        # Retain each record even if its companion is missing from the capture.
        $entry = [ordered]@{time_s=$time;source=[int]$row.source;page=$bytes[0];
            snapshot_seq=$bytes[1];payload_hex=$row.data_hex.Substring(4);
            fpga_ticks=$null;fpga_ms=$null;event_seq=$null;event_flags=$null;report_period=$null;missed_events=$null}
        if ($bytes[0] -eq 0x28) {
            $entry.fpga_ticks=[BitConverter]::ToUInt32($bytes,2)
            $entry.event_seq=$bytes[6]
            $entry.event_flags=$bytes[7]
            $event = [pscustomobject]@{time_s=$time;source=$entry.source;snapshot_seq=$bytes[1];
                fpga_ticks=$entry.fpga_ticks;fpga_ms=$null;event_seq=$bytes[6];event_flags=$bytes[7];
                context_hex=$null;pair_complete=$false}
            $events.Add($event)
            $eventPending[$entry.source] = $event
        } elseif ($bytes[0] -eq 0x29 -and $eventPending.ContainsKey($entry.source)) {
            $event = $eventPending[$entry.source]
            $elapsed = $time - $event.time_s
            if ($event.snapshot_seq -eq $bytes[1] -and $elapsed -ge 0 -and $elapsed -lt 1.5) {
                $event.context_hex = $entry.payload_hex
                $event.pair_complete = $true
            }
            $eventPending.Remove($entry.source)
        } elseif ($bytes[0] -eq 0x2E -and $bytes[7] -le 1 -and $bytes[6] -le 1) {
            $unit = if ($bytes[7] -eq 1) { 100 } else { 1000 }
            if (!$eventSchema.ContainsKey($entry.source)) { $eventSchema[$entry.source] = $unit }
            elseif ($eventSchema[$entry.source] -ne $unit) { $eventSchema[$entry.source] = 0 }
            if ($bytes[6] -eq 0) { $entry.report_period=[BitConverter]::ToUInt32($bytes,2) }
            if ($bytes[6] -eq 1) { $entry.missed_events=[BitConverter]::ToUInt32($bytes,2) }
        }
        $extensions.Add([pscustomobject]$entry)
        continue
    }
    if ($bytes[0] -lt 0x20 -or $bytes[0] -gt 0x27) { $invalid++; continue }
    $bus = $row.source
    $page = $bytes[0] - 0x20
    if (-not $pending.ContainsKey($bus) -or $pending[$bus].seq -ne $bytes[1] -or $time - $pending[$bus].time -gt 1.5) {
        $pending[$bus] = @{seq=$bytes[1];time=$time;mask=0;data=[byte[]]::new(48)}
    }
    $state = $pending[$bus]
    [Array]::Copy($bytes,2,$state.data,$page*6,6)
    $state.mask = $state.mask -bor (1 -shl $page)
    if ($state.mask -eq 255) {
        $values = [uint32[]]::new(12)
        for ($index = 0; $index -lt 12; $index++) { $values[$index] = [BitConverter]::ToUInt32($state.data,$index*4) }
        $snapshots.Add([pscustomobject]@{time_s=$state.time;source=[int]$bus;seq=$state.seq;dadc_frames=$values[0];bcm_frames=$values[1];dadc_drop=$values[2];bcm_drop=$values[3];dadc_peak=($values[4] -band 65535);bcm_peak=($values[4] -shr 16);fifo_level=$values[5];fifo_peak=$values[6];fifo_full_events=$values[7];dadc_bytes=$values[8];bcm_bytes=$values[9];spi_valid_bytes=$values[10];spi_clocked_bytes=$values[11]})
        $pending.Remove($bus)
    }
}
$snapshots | Export-Csv (Join-Path $Results 'snapshots.csv') -NoTypeInformation
$identities | Export-Csv (Join-Path $Results 'firmware.csv') -NoTypeInformation
foreach ($row in @($extensions.ToArray()) + @($events.ToArray())) {
    $unit = if ($EventTickUs -ne 0) { $EventTickUs } else { $eventSchema[$row.source] }
    if ($null -ne $row.fpga_ticks -and $unit) { $row.fpga_ms = $row.fpga_ticks * ($unit / 1000.0) }
}
$extensions | Export-Csv (Join-Path $Results 'extended_diagnostics.csv') -NoTypeInformation
$events | Export-Csv (Join-Path $Results 'diagnostic_events.csv') -NoTypeInformation
if ($snapshots.Count -lt 2 -or $snapshots[-1].time_s -le $snapshots[0].time_s) {
    $summary=[ordered]@{complete_snapshots=$snapshots.Count;identity_records=$identities.Count;
        extension_records=$extensions.Count;invalid_records=$invalid;interval_s=$null}
    $summary | ConvertTo-Json | Set-Content (Join-Path $Results 'diagnostic_summary.json') -Encoding UTF8
    $summary | ConvertTo-Json
    return
}
$first=$snapshots[0];$last=$snapshots[$snapshots.Count-1]
$dt=$last.time_s-$first.time_s
$summary=[ordered]@{complete_snapshots=$snapshots.Count;identity_records=$identities.Count;invalid_records=$invalid;first=$first;last=$last;interval_s=$dt;dadc_input_Bps=([double]($last.dadc_bytes-$first.dadc_bytes)/$dt);bcm_input_Bps=([double]($last.bcm_bytes-$first.bcm_bytes)/$dt);dadc_fps=([double]($last.dadc_frames-$first.dadc_frames)/$dt);bcm_fps=([double]($last.bcm_frames-$first.bcm_frames)/$dt);dadc_drop_delta=($last.dadc_drop-$first.dadc_drop);bcm_drop_delta=($last.bcm_drop-$first.bcm_drop);spi_valid_delta=($last.spi_valid_bytes-$first.spi_valid_bytes);spi_clocked_delta=($last.spi_clocked_bytes-$first.spi_clocked_bytes)}
$summary | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $Results 'diagnostic_summary.json') -Encoding UTF8
$summary | ConvertTo-Json -Depth 5
