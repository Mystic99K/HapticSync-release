import numpy as np
import librosa
import soundfile as sf
from scipy.signal import butter, lfilter

def butter_lowpass(cutoff, fs, order=5):
    """Design a lowpass filter."""
    nyq = 0.5 * fs
    normal_cutoff = cutoff / nyq
    b, a = butter(order, normal_cutoff, btype='low', analog=False)
    return b, a

def butter_lowpass_filter(data, cutoff, fs, order=5):
    """Apply the lowpass filter."""
    b, a = butter_lowpass(cutoff, fs, order=order)
    y = lfilter(b, a, data)
    return y

def generate_haptic_track(input_path, output_path, taptic_freq=160.0, gate_threshold=0.15):
    """
    Processes an audio file to extract dominant bass rhythms and synthesizes
    a clean haptic track optimized for the iPhone Taptic Engine.
    """
    print(f"1. Loading audio: {input_path}...")
    # Load audio, mixdown to mono
    y, sr = librosa.load(input_path, sr=None, mono=True)

    print("2. Filtering low-mid frequencies (Isolating the rhythm/kick)...")
    # We filter around 250Hz. Even if the sub-bass (fundamental) is missing,
    # the 1st or 2nd harmonics (kick drum punch) usually sit in the 100-250Hz range.
    bass_signal = butter_lowpass_filter(y, cutoff=250.0, fs=sr)

    print("3. Envelope Following (Extracting amplitude dynamics)...")
    # Full-wave rectification (absolute value)
    rectified = np.abs(bass_signal)
    
    # Smooth the envelope (lowpass at ~15 Hz to capture rhythmic beats but remove audio frequencies)
    envelope = butter_lowpass_filter(rectified, cutoff=15.0, fs=sr)

    print(f"4. Applying noise gate (Threshold: {gate_threshold * 100}%)...")
    # This solves "Problem B" (Muddy Haptic Feedback). We silence anything below the threshold.
    max_env = np.max(envelope)
    if max_env > 0:
        threshold_val = max_env * gate_threshold
        envelope[envelope < threshold_val] = 0
        
        # Normalize the envelope so our max haptic vibration hits 1.0 (maximum intensity)
        envelope = envelope / max_env

    print(f"5. Subharmonic Synthesis (Generating pure {taptic_freq} Hz carrier)...")
    # This solves "Problem A" (Missing Fundamental).
    # Instead of relying on the original audio's physical waveforms, we synthesize
    # a pure sine wave directly in the Taptic Engine's resonant sweet spot (~160Hz).
    t = np.arange(len(y)) / sr
    carrier = np.sin(2 * np.pi * taptic_freq * t)

    # Modulate the generated sine wave with our clean, gated rhythm envelope
    haptic_signal = carrier * envelope

    print(f"6. Saving haptic track to {output_path}...")
    sf.write(output_path, haptic_signal, sr)
    print("Done! Ready for iOS transfer.")

if __name__ == "__main__":
    import argparse
    import os

    parser = argparse.ArgumentParser(description="Generate a haptic track from audio.")
    parser.add_argument("input_file", help="Path to the source audio file (.wav, .mp3, etc.)")
    parser.add_argument("output_file", nargs='?', help="Path to save the haptic .wav file")
    
    args = parser.parse_args()
    
    if not args.output_file:
        name, _ = os.path.splitext(args.input_file)
        args.output_file = f"{name}_haptic.wav"
        
    if os.path.exists(args.input_file):
        generate_haptic_track(args.input_file, args.output_file)
    else:
        print(f"Error: Could not find input file: {args.input_file}")
