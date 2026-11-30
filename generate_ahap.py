"""Offline bass-to-AHAP analysis. No whole-song peak normalization.

Dominant 1–80 Hz content becomes cycle-timed thuds; 80–230 Hz becomes
continuous vibration. Higher harmonics may still identify a lower bass note.
Abrupt low-band attacks also produce separate, metadata-tagged kick accents.
Harmonic inference is deliberately conservative: both the second and third
harmonics must be spectral peaks. It is not instrument/source separation.
"""
import argparse
import json
import os
import tempfile
import math
from dataclasses import dataclass, field

import librosa
import numpy as np
from scipy.ndimage import maximum_filter1d, median_filter, rank_filter
from scipy.signal import butter, sosfilt, sosfilt_zi, sosfiltfilt, find_peaks

ANALYSIS_SR = 8000
FFT_SIZE = 2048
HOP_SIZE = 160
FRAME_SECONDS = HOP_SIZE / ANALYSIS_SR
DIRECT_MIN_HZ = 1.0
DIRECT_MAX_HZ = 230.0
PULSE_MAX_HZ = 80.0


@dataclass
class BassAnalysis:
    times: np.ndarray
    intensity: np.ndarray
    sharpness: np.ndarray
    pulse_mode: np.ndarray
    pulse_times: np.ndarray
    upper_intensity: np.ndarray = field(default_factory=lambda: np.array([]))
    kick_times: np.ndarray = field(default_factory=lambda: np.array([]))
    kick_strengths: np.ndarray = field(default_factory=lambda: np.array([]))


def detect_kicks(y):
    """Find abrupt low-band attacks independently of sustained bass loudness.

    Positive spectral flux measures newly arriving energy, so a held bass note
    does not hide a kick. A frequency-neighborhood reference tolerates gradual
    pitch movement. This is a percussive-bass heuristic, not source separation.
    """
    if len(y) < 512:
        return np.array([]), np.array([])
    hop, size = 40, 512  # 5 ms updates, 64 ms windows for attack timing.
    spectrum = np.abs(librosa.stft(y, n_fft=size, hop_length=hop)) * (4 / size)
    frequencies = librosa.fft_frequencies(sr=ANALYSIS_SR, n_fft=size)
    low = spectrum[(frequencies >= 30) & (frequencies <= 180)]
    neighborhood = maximum_filter1d(low, size=3, axis=0)
    # Compare with recent peaks, not just one frame: interference between
    # two held bass notes must not masquerade as a repeated drum attack.
    recent = maximum_filter1d(neighborhood, size=25, origin=12, axis=1, mode='nearest')
    previous = np.pad(recent[:, :-4], ((0, 0), (4, 0)), mode='edge')
    new_energy = np.sqrt(np.sum(np.maximum(low - previous, 0) ** 2, axis=0) / 2)
    prior_energy = np.sqrt(np.sum(previous ** 2, axis=0) / 2)
    score = new_energy / np.maximum(prior_energy, 0.015)
    score[new_energy < 0.008] = 0
    candidates, _ = find_peaks(score, height=0.25, prominence=0.18)
    # Keep the first attack in a 120 ms cluster, rather than a later, stronger
    # interference peak in the drum's decay tail.
    accepted = []
    for peak in candidates:
        if not accepted or peak - accepted[-1] >= round(0.12 * ANALYSIS_SR / hop):
            accepted.append(peak)
    peaks = np.array(accepted, dtype=int)
    times = peaks * hop / ANALYSIS_SR
    strengths = 0.45 + 0.5 * (1 - np.exp(-score[peaks] / 1.5))
    return times, strengths


def low_frequency_cycles(y, times):
    """Locate full cycles, not half cycles, for one thud per oscillation.

    Offline zero-phase filtering avoids adding a low-pass timing delay. A short
    STFT cannot resolve 1 Hz pitch; actual cycle periods supply the pulse rate.
    """
    lowpass = butter(6, 80, btype='lowpass', fs=ANALYSIS_SR, output='sos')
    low = sosfiltfilt(lowpass, y) if len(y) > 40 else sosfilt(lowpass, y)
    indices = np.flatnonzero((low[:-1] <= 0) & (low[1:] > 0))
    crossings = (indices - low[indices] / (low[indices + 1] - low[indices])) / ANALYSIS_SR
    if len(crossings) < 2:
        return np.full(len(times), np.inf), np.array([])
    periods = np.diff(crossings)
    centers = (crossings[1:] + crossings[:-1]) / 2
    rates = np.interp(times, centers, 1 / periods)
    return rates, crossings


def adaptive_intensity(energy, frequencies, gate_threshold=0.02):
    """Causal four-second loudness reference with a bounded gain and noise floor.

    A percentile rejects short loud outliers. Smooth gain changes and soft
    compression retain accents without letting a single peak set the whole song.
    Called independently for each band; the output leaves headroom for kicks.
    """
    window = round(4.0 / FRAME_SECONDS)
    if not len(energy):
        return np.zeros(0)
    # Exact rolling 60th percentile with C-level rank filters, rather than
    # sorting a Python deque for every frame in both frequency bands.
    rank = (window - 1) * 0.6
    lo = rank_filter(energy, rank=int(rank), size=window, origin=(window - 1)//2, mode='nearest')
    hi = rank_filter(energy, rank=int(rank)+1, size=window, origin=(window - 1)//2, mode='nearest')
    targets = lo + (hi - lo) * (rank - int(rank))
    for i in range(min(window - 1, len(energy))):
        targets[i] = np.percentile(energy[:i+1], 60)
    targets = np.maximum(0.025, targets)
    reference = targets[0]
    result = np.zeros(len(energy))
    rise = 1 - math.exp(-FRAME_SECONDS / 0.5)
    fall = 1 - math.exp(-FRAME_SECONDS / 1.0)
    for i, level in enumerate(energy):
        target = targets[i]
        reference += (rise if target > reference else fall) * (target - reference)
        # Absolute floor prevents near-silence being amplified into vibration.
        floor = max(0.0015, gate_threshold * reference)
        gate = min(1.0, max(0.0, (level - floor) / floor))
        # Retain local musical contrast and reserve room for independent kicks.
        # Each frequency band has its own reference; a loud upper bass cannot
        # turn down a quieter low note. No fixed frequency boost or hard clip.
        ratio = max(0, level) / reference
        strength = 0.72 * (1 - math.exp(-0.8 * ratio ** 0.9))
        result[i] = strength * gate
    return result


def analyze_bass(y, sr, gate_threshold=0.02):
    """Return frame times, intensity and sharpness for mono audio."""
    analysis = analyze_bass_details(y, sr, gate_threshold)
    return analysis.times, analysis.intensity, analysis.sharpness


def analyze_bass_details(y, sr, gate_threshold=0.02):
    """Analyze continuous bass and cycle-timed low-frequency pulse regions."""
    y = np.asarray(y, dtype=float)
    if y.ndim != 1 or not np.all(np.isfinite(y)):
        raise ValueError('Expected finite mono audio samples')
    if sr <= 0 or not 0 <= gate_threshold < 1:
        raise ValueError('Invalid sample rate or gate threshold')
    if not len(y):
        return BassAnalysis(np.array([]), np.array([]), np.array([]),
                            np.array([], dtype=bool), np.array([]))
    y = librosa.resample(y, orig_sr=sr, target_sr=ANALYSIS_SR)
    # Remove DC with a gradual 1 Hz high-pass. Keep the STFT's zero bin:
    # genuine slow oscillations look almost constant within a 256 ms frame,
    # so discarding that bin would discard much of the very-low-frequency energy.
    highpass = butter(2, DIRECT_MIN_HZ, btype='highpass', fs=ANALYSIS_SR, output='sos')
    y, _ = sosfilt(highpass, y, zi=sosfilt_zi(highpass) * y[0])
    spectrum = np.abs(librosa.stft(y, n_fft=FFT_SIZE, hop_length=HOP_SIZE))
    # Hann-window calibrated spectral power (approximately signal mean square).
    power = spectrum ** 2 * (2.0 / (FFT_SIZE * np.sum(np.hanning(FFT_SIZE + 1)[:-1] ** 2)))
    power[0] *= 0.5  # DC has no negative-frequency counterpart.
    power[-1] *= 0.5
    frequencies = librosa.fft_frequencies(sr=ANALYSIS_SR, n_fft=FFT_SIZE)
    # Only harmonics through 600 Hz are queried; retain a margin for the
    # spectral neighborhood filters instead of processing unused treble bins.
    analysis_bins = frequencies <= 650
    power = power[analysis_bins]
    frequencies = frequencies[analysis_bins]
    bass_bins = frequencies <= DIRECT_MAX_HZ
    direct_power = np.sum(power[bass_bins], axis=0)
    direct_frequency = np.sum(power[bass_bins] * frequencies[bass_bins, None], axis=0) / np.maximum(direct_power, 1e-12)

    # Remove broad spectral floors, then tolerate small detuning around each
    # harmonic. Two distinct harmonic peaks prevent a lone midrange tone from
    # being mistaken for a lower missing fundamental.
    peaks = np.maximum(power - 2 * median_filter(power, size=(9, 1)), 0)
    peaks = maximum_filter1d(peaks, size=3, axis=0)
    candidates = np.arange(30.0, 151.0, 2.0)
    harmonic_bins = np.rint(candidates[:, None] * np.array([2, 3, 4])[None, :] / (ANALYSIS_SR / FFT_SIZE)).astype(int)
    harmonic_power = peaks[harmonic_bins]
    evidence = 2 * np.sqrt(harmonic_power[:, 0] * harmonic_power[:, 1])
    evidence += np.minimum(evidence * 0.25, harmonic_power[:, 2])
    best = np.argmax(evidence, axis=0)
    inferred_power = evidence[best, np.arange(evidence.shape[1])]
    inferred_frequency = candidates[best]
    # Use the stronger estimate instead of adding the same bass twice.
    inferred = inferred_power > direct_power
    energy = np.sqrt(np.maximum(direct_power, inferred_power))
    bass_frequency = np.where(inferred, inferred_frequency, direct_frequency)
    low_power = np.sum(power[frequencies < PULSE_MAX_HZ], axis=0)
    upper_power = np.sum(power[(frequencies >= PULSE_MAX_HZ) & bass_bins], axis=0)
    low_power = np.maximum(low_power, np.where(inferred_frequency < PULSE_MAX_HZ, inferred_power, 0))
    upper_power = np.maximum(upper_power, np.where(inferred_frequency >= PULSE_MAX_HZ, inferred_power, 0))
    low_strength = adaptive_intensity(np.sqrt(low_power), np.full(len(energy), 40), gate_threshold)
    upper_strength = adaptive_intensity(np.sqrt(upper_power), np.full(len(energy), 140), gate_threshold)
    sharpness = np.clip((bass_frequency - 80) / 150, 0, 1)
    times = np.arange(len(energy)) * FRAME_SECONDS
    pulse_rates, crossings = low_frequency_cycles(y, times)
    pulse_mode = ((low_strength > 0.005) & (pulse_rates >= 0.8) &
                  (pulse_rates <= PULSE_MAX_HZ + 0.5))
    # Missing low fundamentals need an inferred cycle clock, not crossings of
    # their upper harmonics. Keep phase continuous across analysis frames.
    inferred_low = inferred & (inferred_frequency < PULSE_MAX_HZ)
    if np.any(inferred_low):
        phase = np.cumsum(inferred_frequency * FRAME_SECONDS)
        synthetic = []
        for i in np.flatnonzero(inferred_low):
            start_phase = phase[i] - inferred_frequency[i] * FRAME_SECONDS
            for cycle in range(int(np.floor(start_phase)) + 1, int(np.floor(phase[i])) + 1):
                synthetic.append(times[i] + (cycle - start_phase) / inferred_frequency[i])
        frames = np.clip((crossings / FRAME_SECONDS).astype(int), 0, len(times) - 1)
        crossings = np.sort(np.concatenate([crossings[~inferred_low[frames]], synthetic]))
        pulse_mode |= inferred_low & (low_strength > 0.005)
    # Share the actuator's limited headroom. Reduce upper-band density smoothly
    # when a real low-band layer is present; never mute it around individual hits.
    upper_strength *= 1 - 0.4 * np.where(pulse_mode, low_strength / 0.72, 0)
    intensity = np.where(pulse_mode, low_strength, upper_strength)
    kick_times, kick_strengths = detect_kicks(y)
    return BassAnalysis(times, intensity, sharpness, pulse_mode, crossings,
                        upper_intensity=upper_strength, kick_times=kick_times, kick_strengths=kick_strengths)


def build_pattern(analysis, duration):
    """Emit discrete low-sharpness thuds below 80 Hz, continuous bass above."""
    times, intensity, sharpness = analysis.times, analysis.intensity, analysis.sharpness
    pattern = []
    # Upper-band texture and low-band thuds are independent layers.
    continuous = analysis.upper_intensity if len(analysis.upper_intensity) else np.where(analysis.pulse_mode, 0, intensity)
    first = 0
    while first < len(times):
        if continuous[first] < 0.005:
            first += 1
            continue
        end = first + 1
        while (end < min(first + 4, len(times)) and
               continuous[end] >= 0.005):
            end += 1
        start = times[first]
        length = min((end - first) * FRAME_SECONDS, duration - start)
        if length < 0.01:
            break
        values = continuous[first:end]
        texture = float(np.average(sharpness[first:end], weights=values + 1e-12))
        pattern.append({'Event': {
            'Time': round(float(start), 3), 'EventType': 'HapticContinuous',
            'EventDuration': round(float(length), 3),
            'EventParameters': [
                {'ParameterID': 'HapticIntensity', 'ParameterValue': round(float(np.mean(values)), 3)},
                {'ParameterID': 'HapticSharpness', 'ParameterValue': round(texture, 3)},
            ],
        }})
        first = end

    last_pulse = -np.inf
    for time in analysis.pulse_times:
        # Classify using the timestamp that AHAP will actually store. Rounding
        # can otherwise move a thud across a 20 ms mode boundary into a buzz.
        time = round(float(time), 3)
        if time >= duration:
            continue
        frame = min(int((time + 1e-9) / FRAME_SECONDS), len(times) - 1)
        if not analysis.pulse_mode[frame] or time - last_pulse < 1 / (PULSE_MAX_HZ + 4):
            continue
        # A short local average follows dynamics without sampling a zero crossing.
        strength = float(np.mean(intensity[max(0, frame - 1):frame + 2]))
        if strength < 0.005:
            continue
        pattern.append({'Event': {
            'Time': round(float(time), 3), 'EventType': 'HapticTransient',
            'EventParameters': [
                {'ParameterID': 'HapticIntensity', 'ParameterValue': round(strength, 3)},
                {'ParameterID': 'HapticSharpness', 'ParameterValue': 0.0},
            ],
        }})
        last_pulse = time
    for time, strength in zip(analysis.kick_times, analysis.kick_strengths):
        if not 0 <= time < duration:
            continue
        pattern.append({'Event': {
            'Time': round(float(time), 3), 'EventType': 'HapticTransient',
            'EventParameters': [
                {'ParameterID': 'HapticIntensity', 'ParameterValue': round(float(strength), 3)},
                {'ParameterID': 'HapticSharpness', 'ParameterValue': 0.1},
            ],
        }})
    pattern.sort(key=lambda entry: entry['Event']['Time'])
    return pattern


def generate_ahap(input_path, output_path, gate_threshold=0.02):
    print(f'Loading audio: {input_path}...')
    y, sr = librosa.load(input_path, sr=None, mono=True)
    analysis = analyze_bass_details(y, sr, gate_threshold)
    duration = len(y) / sr
    pattern = build_pattern(analysis, duration)
    ahap = {'Version': 1.0, 'Metadata': {
        'Project': 'Haptic Generator', 'Generator': 'adaptive-multiband-v6',
        # Standard AHAP events remain playable by other tools; this metadata
        # tells our app which transients are drum accents rather than cycles.
        'KickEventIndices': [i for i, entry in enumerate(pattern)
                             if entry['Event']['EventType'] == 'HapticTransient'
                             and entry['Event']['EventParameters'][1]['ParameterValue'] == 0.1],
        'PulseMaxHz': PULSE_MAX_HZ, 'DirectMaxHz': DIRECT_MAX_HZ,
        'KickEventTimes': [round(float(t), 3) for t in analysis.kick_times if 0 <= t < duration],
    }, 'Pattern': pattern}
    # Silence still produces a valid empty pattern, replacing stale output.
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', dir=os.path.dirname(os.path.abspath(output_path)), delete=False) as f:
            temporary = f.name
            json.dump(ahap, f, separators=(',', ':'))
        os.replace(temporary, output_path)
    finally:
        if temporary and os.path.exists(temporary):
            os.unlink(temporary)
    print(f'Generated {len(pattern)} AHAP events: {output_path}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input_audio')
    parser.add_argument('output_ahap')
    parser.add_argument('--gate-threshold', type=float, default=0.02)
    args = parser.parse_args()
    generate_ahap(args.input_audio, args.output_ahap, args.gate_threshold)
