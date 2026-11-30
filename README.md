# Haptic Sync

Haptic Sync lets you feel the bass of a song while you listen on an iPhone. This repository contains the **Haptic Lab** source. The app analyzes music on the phone and uses Apple’s Core Haptics framework to play thuds, sustained vibrations, and kick accents in time with the audio.

## Run on an iPhone

1. Clone this repository and open `HapticApp.xcodeproj` in Xcode on a Mac.
2. Select the **HapticApp** scheme and a connected iPhone with Core Haptics support. The project targets iOS 14 or later.
3. Under **Signing & Capabilities**, select your development team. If Xcode requests a unique bundle identifier, enter one for your team.
4. Click **Run**. Open **Haptic Lab** and play the included one-minute exponential sweep from 1 to 500 Hz. Low frequencies produce individual thuds, the 80–230 Hz band produces sustained vibration, and direct vibration drops out above 230 Hz. These frequencies describe the audio being analyzed.

## Try it with music

Open **Your library**, tap **+**, and import an audio file. Playback can start once the first section has been analyzed. The app caches the result for subsequent plays. The main intensity slider controls overall strength. **Settings → Advanced** lets you adjust thuds, sustained vibration, kicks, and dynamic range independently.

To hear and feel what the detector changes, choose a passage with kicks over a sustained bass note. Open **Experiment · A/B and diagnostics**, loop the passage, and switch between **A · Original** and **B · Experimental**. You can also isolate the kicks or bass. The experimental detector uses harmonic and rhythmic cues to recover low notes and layers each kick over the continuing vibration.

## Generate a pattern on a computer

The optional Python generator writes an Apple Haptic and Audio Pattern (AHAP) file. From the repository root, run the following commands in a Python virtual environment.

```sh
python3 -m pip install -r requirements.txt
python3 generate_ahap.py Song.wav Song_haptic.ahap
```

Import the audio and its matching AHAP together in **Your library**. Select **A · Original** to play that pattern or **B · Experimental** to compare it with the phone’s analysis.

For presets, timing calibration, diagnostic exports, and test commands, see the [Haptic Lab guide](HAPTIC_LAB.md).
