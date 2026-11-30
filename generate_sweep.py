"""Create a constant-level 60-second, exponential 1–500 Hz analysis test.

Frequency at playback time t is 500**(t/60) Hz. This tests the bass
extraction pipeline; it does not command the haptic motor's frequency.
Regenerate with: python3 generate_sweep.py
"""
from pathlib import Path

import numpy as np
import soundfile as sf

from generate_ahap import generate_ahap


def main():
    sample_rate = 48000
    duration = 60.0
    t = np.arange(int(sample_rate * duration)) / sample_rate
    # Integrating instantaneous frequency gives a phase-continuous chirp.
    growth_rate = np.log(500.0) / duration
    phase = 2 * np.pi * np.expm1(growth_rate * t) / growth_rate
    audio = 0.2 * np.sin(phase)
    fade_samples = int(0.05 * sample_rate)
    fade = np.sin(np.linspace(0, np.pi / 2, fade_samples)) ** 2
    audio[:fade_samples] *= fade
    audio[-fade_samples:] *= fade[::-1]

    resources = Path(__file__).resolve().parent / 'HapticApp' / 'Resources'
    resources.mkdir(parents=True, exist_ok=True)
    name = 'Test - Frequency Sweep 1 to 500 Hz'
    wav = resources / (name + '.wav')
    sf.write(wav, audio, sample_rate, subtype='PCM_16')
    generate_ahap(str(wav), str(resources / (name + '_haptic.ahap')))


if __name__ == '__main__':
    main()
