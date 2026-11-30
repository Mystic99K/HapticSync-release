# Haptic Lab test build

Open `HapticApp.xcodeproj`, select the **HapticApp** scheme and run on an iPhone. The display name is **Haptic Lab** and bundle ID is `com.example.HapticApp.Lab`, so it can coexist with the regular installed app. Use your existing signing team in Xcode. The lab has its own library and settings; import songs again. Only the one-minute exponential frequency sweep is bundled. Original music files remain in the project directory.

## First comparison

1. Play the sweep or import a song. Initial analysis buffers until enough haptic data is available; it continues while you listen. Seeking beyond the generated section buffers explicitly. Keep the app foregrounded during first analysis; uninterrupted background generation is not guaranteed by iOS.
2. Open **Experiment · A/B and diagnostics**. Loop a ten-second passage, then compare **A · Original** and **B · Experimental**. First use of each detector analyzes once. Subsequent switches within the song use prepared caches. A uses a supplied AHAP when present, otherwise the original native detector. B analyzes the audio.
3. Isolate thuds, vibration or kicks. Save a named preset or a song override. Advanced magnitudes remain in Settings: thuds 125%, vibration 200%, kicks 225%, dynamic range 1.75×; maxima 300% and 3×.
4. Adjust route-specific timing if headphones make sound and touch feel misaligned. Positive offsets delay haptics. Route latency cannot be reliably inferred from device type alone.
5. Export the diagnostic report and completed AHAP. Pair the exported `Song_haptic.ahap` with the corresponding original audio when importing elsewhere. Before completion, this export contains diagnostics only. Library export includes the audio and any originally supplied/generated companion; it does not silently replace that companion with an experimental pattern.

## What changes in B

- Causal harmonic/percussive spectral masks, interpolated spectral peaks, harmonic fundamental inference and periodicity verification. Slow sub-bass retains a filtered cycle estimate. This is heuristic analysis, not instrument separation.
- Kick candidates use adaptive novelty, low-frequency body, decay and high-frequency click evidence; confidence changes their strength. End padding cannot create a new kick.
- Soft limiting preserves distinctions above the former hard clip point. Background headroom is reserved continuously, without gaps around kicks. Independent players handle the bed, slow pulse envelope, native thuds, kick attack and rounded kick body.
- Optional rapid-pulse reduction maps fast bass cycles to a lower perceptual rate. Choose **One per cycle** for literal cadence. Neither mode commands the Taptic Engine's carrier frequency.
- Immutable binary event pages, a compact index and bounded page cache replace decoding a full AHAP on every playback. Cache identity includes file contents and detector version. Cancelled jobs discard partial output. **Clear generated cache** releases stored analysis; it stops playback.
- PCM ring buffers and maintained rolling percentiles reduce repeated copying/sorting. Short chunks retain lookahead and skip overdue attacks.

The 80/230 Hz boundaries describe analyzed music. They are not a verified hardware response curve. Acceleration capture records requested haptic times and actual samples; the displayed measured sample rate determines whether carrier analysis is possible. A phone accelerometer may be too slow for that measurement. Physical strength, comfort, Bluetooth alignment, thermal behavior and battery use still require an actual iPhone session. Simulator launch and signal tests cannot establish those results.

## Desktop experiments

`python3 scripts/benchmark_lab.py Song.wav /tmp/song-comparison` runs the Python, native original and experimental generators on the same audio. Optional `--kick-labels onsets.json` accepts a JSON list of hand-labeled seconds and reports one-to-one precision/recall within 50 ms. Without labels, event counts are descriptive, not accuracy scores. Native compilation time is excluded from the reported native analysis times. This tool requires macOS/Xcode and the project's Python dependencies.

`python3 scripts/lab_stems.py Song.wav /tmp/stem-output` invokes a separately installed Demucs model, then analyzes bass for the bed and drums for kicks. Alternatively supply `--stems /path/to/stems` containing time-aligned `bass.wav` and `drums.wav`. Import the resulting matching AHAP with the original song and use A to compare it. Demucs/model weights are not included in the app, and this optional model path has not been benchmarked on iPhone.

## Verification

- `python3 scripts/run_lab_tests.py`: native signal, rendering, indexing, file decoding and library tests. Optional positional test names run selected suites.
- `NUMBA_CACHE_DIR=/tmp/haptic-numba-cache python3 -m unittest discover -s tests -v`: Python generator regressions.
- Build with Xcode and test on an iPhone before judging tactile improvements. The lab deliberately retains A for comparisons when an experimental mapping feels worse.
