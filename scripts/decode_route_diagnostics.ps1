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
$contextSchema = @{}
$bootEpoch = @{}
$lastReportPeriod = @{}
$seenRetained = @{}
$events = [System.Collections.Generic.List[object]]::new()
$healthMetrics = [System.Collections.Generic.List[object]]::new()
$rootPending = @{}
$rootWords = [System.Collections.Generic.List[object]]::new()
$rootCaptures = [System.Collections.Generic.List[object]]::new()
$rootHistory = [System.Collections.Generic.List[object]]::new()
function Get-RootCrc32([uint32[]]$Values) {
    $crc = [uint32]::MaxValue
    for ($word = 0; $word -lt 63; $word++) {
        for ($bit = 0; $bit -lt 32; $bit++) {
            $feedback = ($crc -bxor ($Values[$word] -shr $bit)) -band 1
            $crc = $crc -shr 1
            if ($feedback) { $crc = [uint32]($crc -bxor [uint32]3988292384) }
        }
    }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}
function Get-RootAgeUs([uint32]$NowTick, [uint32]$PriorTick) {
    return (([int64]$NowTick - [int64]$PriorTick + 4294967296L) % 4294967296L) / 80.0
}
$invalid = 0
foreach ($row in (Import-Csv (Join-Path $Results 'diagnostics.csv'))) {
    if ([int]$row.length -ne 8 -or $row.data_hex -notmatch '\A[0-9a-fA-F]{16}\z') { $invalid++; continue }
    $bytes = [byte[]]::new(8)
    for ($index = 0; $index -lt 8; $index++) { $bytes[$index] = [Convert]::ToByte($row.data_hex.Substring($index*2,2),16) }
    $time = [double]::Parse($row.time_s,[Globalization.CultureInfo]::InvariantCulture)
    if ($bytes[0] -eq 0x32) {
        $source = [int]$row.source
        $index = [int]$bytes[6]
        $value = [BitConverter]::ToUInt32($bytes,2)
        $rootRow = [pscustomobject]@{time_s=$time;source=$source;index=$index;value=$value;
            snapshot_seq=$bytes[1];format=$bytes[7];status='partial'}
        $rootWords.Add($rootRow)
        if ($bytes[7] -ne 0xA6 -or $index -gt 63) { $invalid++;$rootRow.status='invalid_format';continue }
        if ($index -eq 0) { $rootPending[$source]=@{next=0;time=$time;words=[uint32[]]::new(64)} }
        if (!$rootPending.ContainsKey($source)) { continue }
        $assembly = $rootPending[$source]
        if ($time - $assembly.time -gt 300 -or $time - $assembly.time -lt 0) {
            $rootPending.Remove($source);$rootRow.status='timeout';continue
        }
        if ($index -eq $assembly.next-1 -and $assembly.words[$index] -eq $value) { $rootRow.status='duplicate';continue }
        if ($index -ne $assembly.next) { $rootPending.Remove($source);$rootRow.status='gap';continue }
        $assembly.words[$index]=$value;$assembly.next++
        if ($index -eq 63) {
            $v=$assembly.words
            $crcOk=(Get-RootCrc32 $v) -eq $v[63]
            $schemaOk=$v[0] -eq 911360769 # 0x36524301
            $rootRow.status=if ($crcOk -and $schemaOk) { 'complete' } else { 'crc_or_schema_failure' }
            $capture = [pscustomobject]@{time_s=$assembly.time;received_s=$time;source=$source;
                observed_boot_epoch=[int]$bootEpoch[$source];crc_valid=$crcOk;schema_valid=$schemaOk;
                loss_tick_80mhz=$v[1];loss_tick_100us=$v[2];loss_flags=(($v[7] -shr 16) -band 31);
                last_reference_age_us=(Get-RootAgeUs $v[1] $v[3]);last_input_edge_age_us=(Get-RootAgeUs $v[1] $v[4]);
                last_frame_age_us=(Get-RootAgeUs $v[1] $v[5]);
                first_noneligible_kind=(($v[13] -shr 24) -band 15);last_noneligible_kind=(($v[15] -shr 24) -band 15);
                last_state=($v[8] -band 15);last_real_bit=(($v[8] -shr 4) -band 4095);
                last_data_bit=(($v[8] -shr 16) -band 2047);last_tick=(($v[8] -shr 27) -band 7);
                last_idle_bits=($v[9] -shr 27);expected_payload_bits=(($v[9] -shr 16) -band 2047);
                last_actual_bits=($v[9] -band 65535);frame_crc_xor=($v[10] -band 16777215);
                header_crc_xor=($v[11] -band 2047);header_crc_ok=[bool]($v[11] -band 2048);
                frame_valid=[bool]($v[11] -band 4096);incomplete=[bool]($v[11] -band 8192);
                noneligible_since_reference=($v[11] -shr 16);starts_since_reference=($v[23] -shr 16);
                tx_overlap_count=($v[21] -band 65535);guard_overlap_count=($v[21] -shr 16);
                sample_disagreements=($v[22] -band 65535);min_pulse_clocks=(($v[22] -shr 16) -band 255);
                short_pulses=($v[23] -band 65535);link_taps_valid=[bool]($v[62] -band 512);
                source5_seen=[bool]($v[62] -band 1024);opposite_tx_seen=[bool]($v[62] -band 2048);
                last_source5_age_clocks=($v[29] -band 65535);frame_min_tx_edge_delta_clocks=($v[29] -shr 16);
                raw_link=($v[28] -band 511);raw_marker=(($v[28] -shr 9) -band 255);
                window_flags=($v[62] -shr 24);history_entries=($v[62] -band 31);
                record_hex=($v | ForEach-Object { '{0:X8}' -f $_ }) -join ' '}
            $rootCaptures.Add($capture)
            if ($crcOk -and $schemaOk) {
                $count=[Math]::Min(16,($v[62] -band 31));$head=($v[7] -shr 24) -band 15
                for ($h=0;$h -lt $count;$h++) {
                    $slot=if ($count -eq 16) { ($head+$h)%16 } else { $h }
                    $tick=$v[30+2*$slot];$info=$v[31+2*$slot]
                    $rootHistory.Add([pscustomobject]@{capture_time_s=$assembly.time;source=$source;order=$h;
                        age_to_loss_us=(Get-RootAgeUs $v[1] $tick);tick_80mhz=$tick;kind=(($info -shr 24) -band 15);
                        header_trusted=[bool]($info -band 268435456);frame_valid=[bool]($info -band 536870912);
                        raw_id=($info -band 2047);raw_cycle=(($info -shr 11) -band 63);raw_words=(($info -shr 17) -band 127);
                        marker_60=[bool]($info -band 1073741824);phase_zero=[bool]($info -band 2147483648L)})
                }
            }
            $rootPending.Remove($source)
        }
        continue
    }
    if ($bytes[0] -eq 0x2F) {
        $eventPending.Remove([int]$row.source)
        $identities.Add([pscustomobject]@{time_s=$time;source=[int]$row.source;firmware=('{0}.{1}.{2}' -f $bytes[1],$bytes[2],$bytes[3]);build_id=[BitConverter]::ToUInt32($bytes,4)})
        continue
    }
    if (($bytes[0] -ge 0x28 -and $bytes[0] -le 0x2E) -or $bytes[0] -in @(0x30,0x31)) {
        # Retain each record even if its companion is missing from the capture.
        $entry = [ordered]@{time_s=$time;source=[int]$row.source;page=$bytes[0];
            snapshot_seq=$bytes[1];payload_hex=$row.data_hex.Substring(4);
            fpga_ticks=$null;fpga_ms=$null;event_seq=$null;event_flags=$null;report_period=$null;missed_events=$null}
        if ($bytes[0] -in @(0x28,0x30)) {
            $entry.fpga_ticks=[BitConverter]::ToUInt32($bytes,2)
            $entry.event_seq=$bytes[6]
            $entry.event_flags=$bytes[7]
            $event = [pscustomobject]@{time_s=$time;source=$entry.source;snapshot_seq=$bytes[1];
                fpga_ticks=$entry.fpga_ticks;fpga_ms=$null;event_seq=$bytes[6];event_flags=$bytes[7];
                context_hex=$null;pair_complete=$false;retained_first=($bytes[0] -eq 0x30);
                retained_repeat=$false;observed_boot_epoch=[int]$bootEpoch[$entry.source];
                diagnostic_causes=$null;flexray_cycle=$null;
                flexray_words=$null;expected_counter=$null;observed_counter=$null;reference_age_ms=$null;
                hud_ready=$null;hud_watchdog_expired=$null;hud_counter=$null;hud_age_ms=$null;steer_age_ms=$null}
            $events.Add($event)
            $eventPending[$entry.source] = $event
        } elseif ($bytes[0] -in @(0x29,0x31) -and $eventPending.ContainsKey($entry.source)) {
            $event = $eventPending[$entry.source]
            $elapsed = $time - $event.time_s
            if ($event.snapshot_seq -eq $bytes[1] -and $event.retained_first -eq ($bytes[0] -eq 0x31) -and
                $elapsed -ge 0 -and $elapsed -lt 1.5) {
                $event.context_hex = $entry.payload_hex
                $event.pair_complete = $true
                if ($event.retained_first) {
                    $key = @($event.source,$event.observed_boot_epoch,$event.fpga_ticks,$event.event_seq,
                        $event.event_flags,$event.context_hex) -join '/'
                    $event.retained_repeat = $seenRetained.ContainsKey($key)
                    $seenRetained[$key] = $true
                }
            }
            $eventPending.Remove($entry.source)
        } elseif ($bytes[0] -eq 0x2E -and (($bytes[7] -le 2 -and $bytes[6] -le 1) -or
                    ($bytes[7] -eq 2 -and $bytes[6] -le 11))) {
            $unit = if ($bytes[7] -eq 0) { 1000 } else { 100 }
            if (!$eventSchema.ContainsKey($entry.source)) { $eventSchema[$entry.source] = $unit }
            elseif ($eventSchema[$entry.source] -ne $unit) { $eventSchema[$entry.source] = 0 }
            if (!$contextSchema.ContainsKey($entry.source)) { $contextSchema[$entry.source] = $bytes[7] }
            elseif ($contextSchema[$entry.source] -ne $bytes[7]) { $contextSchema[$entry.source] = -1 }
            if ($bytes[6] -eq 0) {
                $entry.report_period=[BitConverter]::ToUInt32($bytes,2)
                if ($lastReportPeriod.ContainsKey($entry.source) -and $entry.report_period -lt $lastReportPeriod[$entry.source]) {
                    $bootEpoch[$entry.source] = [int]$bootEpoch[$entry.source] + 1
                    $rootPending.Remove($entry.source)
                }
                $lastReportPeriod[$entry.source] = $entry.report_period
            }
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
$causes = @('header_crc','frame_crc','short_frame','counter_mismatch','reference_timeout',
    'sync_acquired','hud_timeout','steering_timeout')
foreach ($event in $events) {
    if ($contextSchema[$event.source] -ne 2 -and !$event.retained_first) { continue }
    if ($event.retained_first -and $EventTickUs -eq 0) { $event.fpga_ms = $event.fpga_ticks / 10.0 }
    $labels = for ($bit=0; $bit -lt $causes.Length; $bit++) {
        if ($event.event_flags -band (1 -shl $bit)) { $causes[$bit] }
    }
    $event.diagnostic_causes = $labels -join ','
    if (!$event.pair_complete) { continue }
    $context = [byte[]]::new(6)
    for ($i=0; $i -lt 6; $i++) { $context[$i] = [Convert]::ToByte($event.context_hex.Substring($i*2,2),16) }
    if ($event.event_flags -band 0xC0) {
        $hudAge = [BitConverter]::ToUInt16($context,1)
        $steerAge = [BitConverter]::ToUInt16($context,3)
        $event.hud_watchdog_expired = [bool]($context[5] -band 4)
        if ($hudAge -ne 65535) { $event.hud_counter=$context[0]; $event.hud_age_ms=$hudAge*10 }
        if ($steerAge -ne 65535) { $event.steer_age_ms=$steerAge*10 }
    } else {
        if ($context[0] -band 64) {
            $event.flexray_cycle = $context[0] -band 63
            $event.flexray_words = $context[1] -band 127
        }
        if ($context[0] -band 128) {
            $event.expected_counter = $context[2] -shr 4
            $event.observed_counter = $context[2] -band 15
        }
        $event.hud_ready = [bool]($context[1] -band 128)
        $age = [int]$context[3] + ([int]$context[4] -shl 8) + ([int]$context[5] -shl 16)
        if ($age -ne 16777215 -and !($event.event_flags -band 32)) { $event.reference_age_ms = $age / 80000.0 }
    }
}
foreach ($row in $extensions) {
    if ($contextSchema[$row.source] -ne 2 -or $row.page -lt 0x2A -or $row.page -gt 0x2E) { continue }
    $context = [byte[]]::new(6)
    for ($i=0; $i -lt 6; $i++) { $context[$i] = [Convert]::ToByte($row.payload_hex.Substring($i*2,2),16) }
    $metrics = switch ($row.page) {
        0x2A { [ordered]@{source5_drops=[BitConverter]::ToUInt32($context,0);source5_peak=[BitConverter]::ToUInt16($context,4)} }
        0x2B { [ordered]@{can_event_cdc_drops=[BitConverter]::ToUInt16($context,0);
            tx_queue_full_drops=[BitConverter]::ToUInt16($context,2);tx_queue_stale_drops=[BitConverter]::ToUInt16($context,4)} }
        0x2C { [ordered]@{hud_crc_rejects=[BitConverter]::ToUInt16($context,0);
            hud_dlc_rejects=[BitConverter]::ToUInt16($context,2);hud_repeated_counter=[BitConverter]::ToUInt16($context,4)} }
        0x2D { [ordered]@{steering_crc_rejects=[BitConverter]::ToUInt16($context,0);steering_dlc_rejects=[BitConverter]::ToUInt16($context,2)} }
        0x2E {
            if ($context[5] -ne 2) { break }
            $low = [BitConverter]::ToUInt16($context,0)
            $high = [BitConverter]::ToUInt16($context,2)
            $whole = [BitConverter]::ToUInt32($context,0)
            switch ($context[4]) {
                2 { [ordered]@{sync_losses=$low;sync_acquisitions=$high} }
                3 { [ordered]@{sync_loss_header_crc=$low;sync_loss_frame_crc=$high} }
                4 { [ordered]@{sync_loss_short_frame=$low;sync_loss_counter_mismatch=$high} }
                5 { [ordered]@{sync_loss_reference_timeout=$low;first_loss_recovered=($high -band 1);
                        first_loss_recorded=(($high -shr 1) -band 1)} }
                6 { [ordered]@{first_recovery_tick=$whole} }
                7 { [ordered]@{receive_header_crc_failures=$whole} }
                8 { [ordered]@{receive_frame_crc_failures=$whole} }
                9 { [ordered]@{receive_aborted_frames=$whole} }
                10 { [ordered]@{receive_completed_reference_candidates=$whole} }
                11 { [ordered]@{receive_eligible_references=$whole} }
            }
        }
    }
    foreach ($name in $metrics.Keys) {
        $healthMetrics.Add([pscustomobject]@{time_s=$row.time_s;source=$row.source;
            snapshot_seq=$row.snapshot_seq;metric=$name;value=$metrics[$name]})
    }
}
$rootWords | Export-Csv (Join-Path $Results 'root_words.csv') -NoTypeInformation
$rootCaptures | Export-Csv (Join-Path $Results 'root_captures.csv') -NoTypeInformation
$rootHistory | Export-Csv (Join-Path $Results 'root_history.csv') -NoTypeInformation
$extensions | Export-Csv (Join-Path $Results 'extended_diagnostics.csv') -NoTypeInformation
$events | Export-Csv (Join-Path $Results 'diagnostic_events.csv') -NoTypeInformation
$healthMetrics | Export-Csv (Join-Path $Results 'diagnostic_health.csv') -NoTypeInformation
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
