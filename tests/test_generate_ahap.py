import json
import tempfile
import unittest
from pathlib import Path

import numpy as np
import soundfile as sf

from generate_ahap import BassAnalysis, analyze_bass, analyze_bass_details, build_pattern, generate_ahap

SR = 8000


def tone(frequency, seconds=12, amplitude=0.03):
    return amplitude * np.sin(2 * np.pi * frequency * np.arange(int(SR * seconds)) / SR)


class BassAnalysisTests(unittest.TestCase):
    def test_kicks_over_sustained_bass(self):
        times = np.arange(SR * 8) / SR
        expected = np.arange(1.0, 7.0)
        for phase in [0, 1, 2, 3]:
            y = 0.1 * np.sin(2 * np.pi * 65 * times + phase)
            for onset in expected:
                mask = (times >= onset) & (times < onset + 0.4)
                t = times[mask] - onset
                kick_phase = 2 * np.pi * (48 * t + 85 * 0.025 * (1 - np.exp(-t / 0.025)))
                y[mask] += 0.22 * (1 - np.exp(-t / 0.002)) * np.exp(-t / 0.09) * np.sin(kick_phase)
            analysis = analyze_bass_details(y, SR)
            found = analysis.kick_times[analysis.kick_times > 0.5]
            self.assertEqual(len(found), len(expected))
            np.testing.assert_allclose(found, expected, atol=0.025)
            events = [e['Event'] for e in build_pattern(analysis, 8)]
            for onset in found:
                self.assertTrue(any(e['EventType'] == 'HapticTransient' and abs(e['Time'] - onset) < 0.001 for e in events))
                self.assertTrue(any(e['EventType'] == 'HapticContinuous' and e['Time'] <= onset < e['Time'] + e['EventDuration'] for e in events))

    def test_no_repeated_kicks_from_held_bass_or_slow_pitch_movement(self):
        times = np.arange(SR * 8) / SR
        signals = [
            0.08 * np.sin(2 * np.pi * 60 * times) + 0.08 * np.sin(2 * np.pi * 80 * times),
            0.1 * np.sin(2 * np.pi * (60 * times + 5 * np.sin(times))),
            np.zeros_like(times),
        ]
        for signal in signals:
            analysis = analyze_bass_details(signal, SR)
            self.assertFalse(np.any(analysis.kick_times > 0.2))

    def test_pulse_rounding_does_not_overlap_continuous_region(self):
        analysis = BassAnalysis(
            np.array([0.0, 0.02, 0.04]), np.ones(3) * 0.7, np.zeros(3),
            np.array([True, False, False]), np.array([0.0198]))
        events = [e['Event'] for e in build_pattern(analysis, 0.06)]
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]['EventType'], 'HapticContinuous')
        self.assertEqual(events[0]['Time'], 0.02)

    def test_missing_fundamental(self):
        # 100 Hz fundamental absent; only its 200/300/400 Hz harmonics exist.
        y = tone(200) + tone(300) * 0.8 + tone(400) * 0.5
        times, intensity, sharpness = analyze_bass(y, SR)
        middle = (times > 2) & (times < 10)
        self.assertGreater(np.median(intensity[middle]), 0.35)
        self.assertLess(np.median(sharpness[middle]), 0.45)
        _, lone, _ = analyze_bass(tone(300), SR)
        self.assertLess(np.median(lone[middle]), 0.02)

    def test_supported_frequency_range(self):
        for frequency in [1, 5, 15, 25, 60, 79, 100, 180, 225]:
            with self.subTest(frequency=frequency):
                times, intensity, _ = analyze_bass(tone(frequency), SR)
                middle = (times > 3) & (times < 10)
                self.assertGreater(np.median(intensity[middle]), 0.25)

    def test_outside_band_and_dc(self):
        for y in [tone(250), tone(400), tone(500), tone(800), np.full(SR * 4, 0.1)]:
            times, intensity, _ = analyze_bass(y, SR)
            self.assertLess(np.max(intensity[(times > 2) & (times < times[-1] - 0.5)]), 0.02)

    def test_low_frequency_thud_cadence(self):
        for frequency in [1, 2, 5, 10, 20, 25, 40, 60, 75]:
            with self.subTest(frequency=frequency):
                analysis = analyze_bass_details(tone(frequency), SR)
                events = [e['Event'] for e in build_pattern(analysis, 12)
                          if 3 < e['Event']['Time'] < 10]
                self.assertTrue(events)
                self.assertTrue(all(e['EventType'] == 'HapticTransient' for e in events))
                periods = np.diff([e['Time'] for e in events])
                np.testing.assert_allclose(periods, 1 / frequency, atol=0.002)
                self.assertTrue(all(e['EventParameters'][1]['ParameterValue'] == 0 for e in events))

    def test_mid_bass_stays_continuous(self):
        for frequency in [90, 140, 220]:
            analysis = analyze_bass_details(tone(frequency), SR)
            events = [e['Event'] for e in build_pattern(analysis, 12)
                      if 3 < e['Event']['Time'] < 10]
            self.assertTrue(events)
            self.assertTrue(all(e['EventType'] == 'HapticContinuous' for e in events))

    def test_exponential_sweep_transition(self):
        t = np.arange(SR * 60) / SR
        growth = np.log(500) / 60
        y = 0.2 * np.sin(2 * np.pi * np.expm1(growth * t) / growth)
        # Match the bundled sweep's fades: abrupt truncation introduces a
        # broadband click, which genuinely contains low-frequency energy.
        fade = np.sin(np.linspace(0, np.pi / 2, int(0.05 * SR))) ** 2
        y[:len(fade)] *= fade
        y[-len(fade):] *= fade[::-1]
        events = [e['Event'] for e in build_pattern(analyze_bass_details(y, SR), 60)]
        early = [e for e in events if 3 < e['Time'] < 30]
        self.assertTrue(early)
        self.assertTrue(all(e['EventType'] == 'HapticTransient' for e in early))
        pulse_times = np.array([e['Time'] for e in early])
        measured = 1 / np.diff(pulse_times)
        expected = 500 ** ((pulse_times[:-1] + pulse_times[1:]) / 120)
        np.testing.assert_allclose(measured, expected, rtol=0.03)
        middle = [e for e in events if 44 < e['Time'] < 51]
        self.assertTrue(middle)
        self.assertTrue(all(e['EventType'] == 'HapticContinuous' for e in middle))
        self.assertFalse(any(e['Time'] > 53.5 for e in events))

    def test_loud_second_does_not_suppress_rest(self):
        baseline = tone(60, seconds=16)
        changed = baseline.copy()
        changed[8 * SR:9 * SR] *= 20
        times, normal, _ = analyze_bass(baseline, SR)
        _, loud, _ = analyze_bass(changed, SR)
        before = (times > 2) & (times < 7)
        after = (times > 10) & (times < 15)
        np.testing.assert_allclose(loud[before], normal[before], atol=0.001)
        self.assertGreater(np.median(loud[after]) / np.median(normal[after]), 0.9)
        self.assertGreater(np.median(loud[(times > 8.2) & (times < 8.8)]), np.median(normal[before]))

    def test_multiband_keeps_low_thuds_under_loud_upper_bass(self):
        low = tone(40, amplitude=0.04)
        reference = analyze_bass_details(low, SR)
        mixed = analyze_bass_details(low + tone(160, amplitude=0.5), SR)
        mid = (mixed.times > 3) & (mixed.times < 10)
        self.assertGreater(np.mean(mixed.pulse_mode[mid]), 0.95)
        np.testing.assert_allclose(mixed.intensity[mid], reference.intensity[mid], atol=0.025)
        self.assertGreater(np.median(mixed.upper_intensity[mid]), 0.25)
        events = [e['Event'] for e in build_pattern(mixed, 12)]
        self.assertTrue(any(e['EventType'] == 'HapticTransient' and 3 < e['Time'] < 10 for e in events))
        self.assertTrue(any(e['EventType'] == 'HapticContinuous' and 3 < e['Time'] < 10 for e in events))

    def test_dynamics_preserve_accents_and_headroom(self):
        from generate_ahap import adaptive_intensity
        energy = np.full(1000, 0.05)
        energy[300:310] = 0.02
        energy[600:610] = 0.10
        result = adaptive_intensity(energy, np.full(1000, 60))
        self.assertLess(np.mean(result[300:310]), result[200] * 0.7)
        self.assertGreater(np.mean(result[600:610]), result[200] * 1.3)
        self.assertLess(np.max(result), 0.73)

    def test_fast_normalizer_matches_causal_reference(self):
        from generate_ahap import adaptive_intensity, FRAME_SECONDS
        energy = np.random.default_rng(19).uniform(0, 0.2, 700)
        actual = adaptive_intensity(energy, np.full(len(energy), 60))
        expected = []
        reference = None
        for i, level in enumerate(energy):
            target = max(0.025, np.percentile(energy[max(0, i-199):i+1], 60))
            if reference is None:
                reference = target
            tau = 0.5 if target > reference else 1.0
            reference += (1 - np.exp(-FRAME_SECONDS / tau)) * (target - reference)
            floor = max(0.0015, 0.02 * reference)
            gate = np.clip((level - floor) / floor, 0, 1)
            expected.append(0.72 * (1 - np.exp(-0.8 * (level / reference) ** 0.9)) * gate)
        np.testing.assert_allclose(actual, expected, atol=1e-12)

    def test_silence_and_noise(self):
        for y in [np.zeros(SR), np.random.default_rng(7).normal(0, 0.0001, SR * 3)]:
            _, intensity, _ = analyze_bass(y, SR)
            self.assertEqual(float(np.max(intensity)), 0)

    def test_local_gain_recovers_after_sustained_change(self):
        y = tone(70, seconds=24, amplitude=0.15)
        y[12 * SR:] *= 0.2
        times, intensity, _ = analyze_bass(y, SR)
        self.assertGreater(np.median(intensity[times > 20]), 0.3)
        self.assertLess(np.median(intensity[times > 20]), 0.6)

    def test_output_and_silent_overwrite(self):
        with tempfile.TemporaryDirectory() as folder:
            audio, output = Path(folder) / 'test.wav', Path(folder) / 'test.ahap'
            sf.write(audio, tone(60, seconds=1.037), SR)
            generate_ahap(audio, output)
            data = json.loads(output.read_text())
            self.assertTrue(data['Pattern'])
            for entry in data['Pattern']:
                event = entry['Event']
                self.assertLessEqual(event['Time'] + event.get('EventDuration', 0), 1.038)
                for parameter in event['EventParameters']:
                    self.assertTrue(0 <= parameter['ParameterValue'] <= 1)
            kick_times = data['Metadata']['KickEventTimes']
            self.assertTrue(all(any(e['Event']['EventType'] == 'HapticTransient' and e['Event']['Time'] == t
                                    for e in data['Pattern']) for t in kick_times))
            sf.write(audio, np.zeros(SR), SR)
            generate_ahap(audio, output)
            self.assertEqual(json.loads(output.read_text())['Pattern'], [])


if __name__ == '__main__':
    unittest.main()
