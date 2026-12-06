# Downstream dependency patches

No upstream submission, review, or merge commit is recorded for any FFmpeg patch below. Keep media fixtures outside this repository. Remove a patch only when a newly locked FFmpeg release provides equivalent behavior and passes all of its invariants with the patch omitted; update the lock and any adapter together.

## FFmpeg MOV multi-stsd seek (`ffmpeg-mov-multistsd-seek.patch`)

MOV demuxer read-ahead can advance `MOVStreamContext::last_stsd_index` for discarded packets, causing a post-seek/flush return to the same sample description to suppress `AV_PKT_DATA_NEW_EXTRADATA`. The patch invalidates that cache on seek only for tracks with multiple sample descriptions.

When updating FFmpeg, verify with external MOV fixtures that multi-stsd tracks re-emit extradata after read-ahead and seek while single-stsd tracks do not gain redundant extradata side data.

## FFmpeg libspeex decoder state after flush (`ffmpeg-libspeex-flush-state.patch`)

Upstream flush clears the bit reader while retaining decoder and stereo history. The patch recreates the decoder and rebinds the stereo callback (preserving old state until a successful flush replaces it; failed allocation reports `ENOMEM` on subsequent decode).

Validate full integer PCM against independent Xiph packet references for mono and stereo at 8/16/32 kHz (1 and 3 frames/packet), including repeated flush/replays and misleading suffixes, alongside separate Ogg granule-trimming and speaker checks.

## FFmpeg raw AV1 Annex-B tail drain and seek state (`ffmpeg-annexb-tail-eof.patch`, `ffmpeg-annexb-seek-flush.patch`)

Applied in tail-drain then seek-reset order:

- `ffmpeg-annexb-tail-eof.patch` leaves default behavior unchanged and records a read-only reason only on a clean physical EOF short read of an OBU payload after earlier BSF output (without certifying partial headers/frames/temporal units). One-shot drain acknowledgement is permitted only after a fault-time same-fd identity check on an unchanged local static view; a failed check poisons the context until reopen (cancellation remains distinct).
- `ffmpeg-annexb-seek-flush.patch` flushes the filter and resets Annex-B unit counters only on a successful I/O reposition (clearing tail permission alone never flushes; adds no raw-file index or seek fallback).

Validate bounded EOF/error behavior, packet/PTS prefix identity, seek/replay, source changes during acknowledgement, cancellation, raw/container timing metadata, and independent decoded-pixel/player-ended checks.

## FFmpeg Dolby Vision transport and metadata (`ffmpeg-dovi-transport.patch`)

Preserves enhancement-layer configuration from `hvcE` records in dictionary side data, exposes MP4 `vdep` and MPEG-TS dependency associations, initializes omitted optional CM4 controls to neutral values, and rejects missing mapping or static metadata references for strict consumers without extending FFmpeg ABI structs.

`Scripts/lib/sp_dovi_rpu.{c,h}` compiles against this patched source and archives into `libavcodec.a`, exposing only an opaque parser handle and public metadata types. Validate container association, per-frame metadata, malformed input, and flush/replay against public-built archives, and validate decoder, rendering, thumbnails, and Motion+ independently.
