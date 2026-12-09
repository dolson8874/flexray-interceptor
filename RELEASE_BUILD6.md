# Firmware 1.1.0 build6 archive

Tag: `bendbeam_fw_1.1.0_build6` (annotated local source tag).

This archive closes the source state used for the December 8, 2026 build6
programming images. Its parent is
`5be7647b0c51d71026e8da7793ae991d72b99348`; that build also used uncommitted
block-design/IP descriptors, which are included here. The 42 historical build
inputs were recovered from local backups or identical Git/working files and
matched against the recorded SHA-256 hashes. Git text files normalize line
endings; this is source-content provenance, not bit-for-bit rebuild proof.
The project descriptor is the saved pre-CAN-clock-change copy.

The selected implementation used the existing synthesized checkpoint, Explore
placement/routing and ExploreWithHoldFix, with temporary 0.350 ns setup and
0.100 ns hold uncertainty restored to the original values before reporting.
Historical results: WNS +0.540 ns, WHS +0.109 ns, 32 RAMB36, zero DRC errors.
These are previous results, not tests rerun while creating the archive. A normal
rebuild need not reproduce the same physical implementation or image hashes.
External I/O timing and hardware operation were not validated by this archive.

The existing files in `builds/` were hash-checked against the release record:

| File | SHA-256 |
| --- | --- |
| bendbeam_fw_1.1.0_build6.bit | 92291a713bc4bd06d0a6dde868abde60fcd8bbb45cdb9ad2bdf5b249641f5ced |
| bendbeam_fw_1.1.0_build6.bin | 880e9d0f4f875ad00b203d3aceb0a4ac180034b6b093723463d5512085bd2170 |
| bendbeam_fw_1.1.0_build6.mcs | 2b266de508500a3e47ca00abb91ac62ee39f6e6aa393f1b8aa8c01a45c54564e |

Images, checkpoints, generated reports, original logs and local AGENTS.md are
not part of the source commit. Local evidence remains under
`tests/build6_hold_margin.sim/` and `tests/version_split.sim/`.

Later CAN minimum-gap RX, nominal 6.4 MHz/reset-domain changes and the BRAM
logger candidate belong to build7 development. They are excluded from this tag.
