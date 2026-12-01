# Underrun recovery latch correction

## Cause and scope

The production source at `24086fe` can recover one output underrun but suppress
the next if stock Playback sees healthy audio between Radio's one-second timer
polls. Radio's `audioUnderrunRecovered` remains true because its own timer never
sees both underrun indicators clear. Another stock auto-pause then has no local
resume, even after the existing compressed-data threshold is exceeded.

The latch was introduced in `1f62e1c` as a one-shot guard around local recovery.
It still prevents a resume request every second during one episode; removing it
would lose that protection. The correction rearms it at the actual auto-pause
boundary, rather than relying solely on the slower healthy-state observation.

Stock `jive/audio/Playback.lua` calls `pauseAudio(0)`, sends `STAT/STMo`, then
sets `sentOutputUnderrunEvent`. Its healthy poll clears that marker. Its
SlimProto `_reconnect` can resend STMo with the marker already set. The existing
Radio send hook therefore rearms only on an owned, active, non-paused STMo with
the marker clear. Resending an event cannot rearm it. Status forwarding is
unchanged. This ordering was reviewed and executed from the unchanged public
SqueezePlay checkout at `766b6a8b3c3c7722d586125b068b47facf9d4a77`.

Pause clears old recovery state immediately. Explicit podcast Play counts as
the resume for that episode, so a stale marker cannot cause another automatic
resume. Events from retired Playback instances cannot rearm current recovery.
Existing start, stop and disconnect resets are retained. The recovery
timer also clears state and waits during pending station resolution, reconnect
delay or loss of playback ownership.

The 1,000 ms recovery interval, strict `decodeFull > decodeThreshold` test
(default 2,048 bytes), watchdog and reconnect delays are unchanged. This is a
StandaloneRadio-only Lua correction for Baby and Fab4 using official native
firmware. It adds no diagnostics, native changes or LMS runtime dependency.
The independent ICY correction remains in Standalone Base production.

## Automated regression

Run the complete Radio suite with Python and Lupa installed:

```powershell
python test/run-tests.py
```

For a cross-check using stock Playback's actual timer, sendStatus and reconnect
functions, provide a clean SqueezePlay source checkout:

```powershell
python test/run-tests.py --stock-playback C:/Projects/squeezeos-squeezeplay/src/squeezeplay/share/jive/audio/Playback.lua
```

Use `--socket-url <path/to/luasocket-2.0.2/src/url.lua>` if the default local
LuaSocket source location is unavailable. Lua 5.4 runs the selected methods with
the bitwise syntax used by firmware Lua; the other fixtures retain Lua 5.1.
Native status and timers are controlled fixtures, not audio measurements.

The new suite covers normal playback; one recovery; repeated underruns between
timer polls; 20 consecutive cycles; insufficient data and the exact threshold;
duplicate STMo reconnect resends; station changes and old sessions; user pause,
explicit Play and Stop; stream reconnect; pending watchdog reconnect; lost
ownership; and the existing raw-underrun fallback. Repeated polls within one
episode must never add resume calls.

The suite fails against the original production function at the second episode:
`second auto-pause must recover without a healthy Radio tick` (one resume instead
of two). All 13 cases pass with the correction. This before/after result was
also reproduced using stock Playback's actual methods. All 30 Radio suites pass
in both modes.

The existing Base 0.7.7 host suite was also run unchanged: 168 of 169 passed on
the full run. `music_playback_http` reached its fixture's idle-acknowledgement
deadline during a simulated player reconnect. That test passed three consecutive
isolated reruns (1.76, 1.75 and 1.66 seconds). It does not load StreamPlayer.lua;
no unrelated Base source or test was modified to address this result. The initial
failure is retained in the local test log, rather than reported as a clean full
run. The Radio package build also passed locally; nothing was published.

To repeat the before check without changing the working source:

```powershell
git show 24086fe:applet/StandaloneRadio/StreamPlayer.lua | Set-Content -Encoding utf8 logs/underrun-original.lua
python -c "from lupa.lua54 import LuaRuntime; from pathlib import Path; lua=LuaRuntime(); lua.globals().underrun_source_path='logs/underrun-original.lua'; lua.execute(Path('test/underrun-recovery-test.lua').read_text())"
```

The assertion failure is expected for this command. The normal suite reads the
corrected source. Create the local `logs` directory first if it does not exist.

## Hardware validation after explicit deployment approval

No device was changed, service restarted or device rebooted for this PR. Run
the following acceptance checks on both Baby and Fab4 after a separately approved
installation. Retain official Jive/ALSA/Lua firmware and the production ICY fix.
Back up the installed Radio source and record firmware version and PR commit.

1. Play known-good local MP3/AAC, P3 MP3 and P3 AAC. Keep existing production
   logs from `/var/log/messages`, listening notes and station-change times.
   `scripts/logs.ps1 -HostName <ip>` reads the last 200 lines without deploying;
   retain continuous logs and rotated files for longer runs.
2. At the router or a local test-stream server, interrupt stream delivery long
   enough to exhaust the existing buffers, then restore it. Avoid interrupting
   device control or changing decoder/buffer settings. Correlate stock
   `OUTPUT UNDERRUN` (`audio.decode`, INFO) with
   `StandaloneRadio: resumed audio after output underrun` (WARN).
3. Repeat starvation/recovery cycles. Include bursts that cause a second
   auto-pause less than one second after recovery, if reproducible. Each fresh
   auto-pause with sufficient compressed data should receive a recovery attempt
   on the next timer poll; a continuously starved episode should wait, without
   repeated resume warnings. Confirm audible playback returns and does not stay
   silent until `watchdog found stalled stream` / reconnect. Log timing alone cannot
   prove FIFO consumption; listening and sustained playback remain necessary.
4. While waiting for recovery, select another station, Stop, pause live radio,
   and pause a podcast. Old audio must not resume. Leave the podcast paused
   through several timer periods; only explicit Play may resume it. Repeat
   while a stream reconnect is pending. Exercise standby and source handoff.
5. Run repeated cycles and extended ordinary playback. Check for Lua errors,
   duplicate resume warnings without a fresh stock auto-pause, unwanted station
   restarts or changes in user pause/stop behavior. Stock STMo resends alone are
   not evidence of a new auto-pause.

If the stock INFO logger is disabled, use the existing firmware logging settings
for `audio.decode`; record that setting in the test report. Do not enable native
instrumentation. Reproducing the sub-second race on hardware is not guaranteed
by ordinary starvation tests; the deterministic before/after fixture covers it.
Hardware acceptance of this correction remains outstanding.
