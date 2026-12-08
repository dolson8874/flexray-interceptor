# Build 6 first-loss receive evidence

Firmware remains 1.1.0 build 6 at the user's request. This extension is identified
by CAN page 0x32, tag 0xA6 and record magic 0x36524301, not by the build number.
Use the distributed image SHA-256 to distinguish builds with the same identity.

The observation process reads the actual synchronization decoder state and
registered bridge taps. It does not feed any receive, synchronization or transmit
decision. Normal source 5 is a different decoder on echo-suppressed input; its
success cannot establish that the synchronization decoder accepted the frame.

The first real synchronization falling edge freezes 64 little-endian uint32
words until reset. A serial reflected CRC32 (polynomial EDB88320, initial/final
FFFFFFFF, LE words) seals words 0..62 into word 63. Only sealed records enter
the idle observation bus. Existing first-loss pages 0x30/31 and totals remain.
Later losses do not replace this detailed capture; existing event/totals reporting
continues. Power loss erases it. Pre-sync failures alone do not trigger a capture.

## Transport

CAN ID 0x1FA, DLC 8: byte 0 = 32 hex, byte 1 = ordinary report sequence,
bytes 2..5 = LE word, byte 6 = index 0..63, byte 7 = A6 hex.
Two words use the existing extra slots every fourth report period. Normal
health slots and base pages retain their allocation; retained first-loss repeats
avoid these detailed-record slots once the record is available. Maximum traffic
remains eleven frames per second at the default period. One uninterrupted full
record takes approximately 128 seconds after export starts and is repeated.
Leave recording powered for at least three minutes after a fault; missed words
may require another complete pass. A short route can still contain the existing
first-loss summary, totals and only a partial detailed record.

No 0x1FB change or general collector enable is required. Offline decoding writes
root_words.csv (including partial/gap records), root_captures.csv (full assemblies
with CRC/schema validity), and root_history.csv (CRC-verified histories only).
A new index 0 restarts assembly; gaps, backwards order, observed reboot and
300-second expiry discard partial assembly. A whole-record CRC guards against
mixing fragments, including an unobserved reset. Reboot detection itself remains
limited by reception of the existing uptime reports. Unverified data is not proof.

## Word map

| Word | Value |
| --- | --- |
| 0 | Magic/schema 36524301 hex |
| 1, 2 | Capture tick at 80 MHz (wrap about 53.7 s), tick at 100 us |
| 3, 4, 5 | Last accepted synchronization reference, last raw RX edge, last complete/aborted frame; 80 MHz ticks |
| 6 | Existing loss context low 32 bits |
| 7 | bits15:0 existing context high16, bits20:16 loss bitmap, bits27:24 next history write slot |
| 8 | Last frame position: previous FSM bits3:0, real-bit index15:4, data-bit index26:16, sample phase29:27 |
| 9 | Actual real-bit count15:0, expected payload bits26:16, idle count31:27 |
| 10 | Last completed frame CRC received XOR computed, low24; zero/invalid for abort |
| 11 | Header CRC XOR10:0, header-valid bit11, frame-valid bit12, incomplete bit13, noneligible/invalid count since accepted reference31:16 |
| 12, 13 | First noneligible/invalid candidate after accepted reference: tick and info; zero if none |
| 14, 15 | Latest noneligible/invalid candidate: tick and info |
| 16 | Low16 TSS entries, high16 header entries, boot totals |
| 17 | Low16 header completions, high16 frame completions |
| 18 | Low16 aborted frames, high16 completed frames with bad header/frame CRC |
| 19 | Low16 parsed ID 1F completions, high16 CRC/length/marker/phase eligible references (before counter acceptance) |
| 20 | Low16 valid 1F nonzero-phase observations, high16 valid phase-zero 1F marker rejection |
| 21 | Low16 anomalous/noneligible frames with an RX edge within 80 clocks after opposite TX edge, high16 with guard overlap |
| 22 | Last frame: sample disagreement count15:0, minimum pulse width23:16 (255 unknown/saturated), current 3-sample pattern26:24 |
| 23 | Low16 last-frame pulse widths below eight clocks; high16 TSS entries since accepted reference |
| 24, 25 | Rising-edge phase bins0..7: four saturating u8 bins per word |
| 26, 27 | Falling-edge phase bins0..7, same packing |
| 28 | Registered link taps8:0, raw marker16:9, raw application counter20:17 |
| 29 | Low16 last source5-ready rising-edge age in clocks, high16 minimum RX-edge distance after an opposite TX edge in last frame; FFFF unknown/saturated |
| 30..61 | Sixteen circular history entries, two words each: 80 MHz tick then info |
| 62 | History count4:0; sealed bit8, taps-connected bit9, source5-ready-ever-seen bit10, opposite-TX-edge-ever-seen bit11; format 1 in23:16; since-reference observation flags31:24 |
| 63 | CRC32 over LE bytes of words0..62 |

All u16/u8 event counters saturate. Edge histograms/sample metrics reset when
the decoder enters HEADER and freeze at the loss; they describe the last attempted
frame, not necessarily the original physical disturbance. At timeout they can be
old. Tick subtraction is modulo 2^32; use it for this bounded capture window,
not arbitrary intervals longer than one tick wrap. Missing reference/edge ticks
must be interpreted with the history and observation flags.

History info: raw ID10:0, cycle16:11, payload words23:17, kind27:24,
header-trusted28, frame-valid29, raw marker60 bit30, raw phase-zero31.
Kind: 1 header CRC, 2 frame CRC, 3 short 1F, 4 counter mismatch,
5 accepted reference, 6 other valid complete frame, 7 incomplete abort,
8 nonzero-phase valid 1F, 9 marker rejection. Phase 1/2/3 can be normal traffic;
noneligible means it does not refresh the phase-zero synchronization reference.
When both CRCs fail, kind 1 has precedence; word10 and the existing loss bitmap
retain the other condition. Untrusted headers/partial IDs must not be treated as
confirmed 1F failures. Header trust requires reaching PAYLOAD/CRC/DONE and valid
header CRC. Ring coverage is 16 attempted frames, not a guaranteed time interval.

Since-reference flags bits0..7: TSS observed, complete frame observed, header CRC
failure, frame CRC failure, incomplete abort, valid 1F nonzero phase, marker
rejection, counter mismatch. They reset only on an accepted reference. Boot totals
do not reset at reference acceptance. A complete CRC-good frame with another ID
can explain traffic activity without a reference; it is not inherently erroneous.

Link taps are registered at the bridge: RX0, RX1, prior TX0, prior TX1,
current echo-suppressed RX1, guard active, prior override, prior source5-ready,
connected. The prior TX/source5-ready taps have one extra bridge-clock offset
relative to the registered RX input. Correlation is not a physical delay
measurement. A guard-overlap count does not prove a frame was wrongly suppressed.
Sub-eight-clock pulses and disagreements are observations, not input rejection
conditions. Polarity/phase histograms do not prove noise, echo or metastability.

Bench tests compare the actual build6 decoder/transmitter with the pre-extension
build6 for identical stimuli, inject CRC/length/counter/abort/timeout/selection
failures and short pulses, check record retention, frame budget and offline CRC.
Implementation timing and board/I/O validation must be reported separately.
