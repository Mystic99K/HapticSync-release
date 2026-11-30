#!/usr/bin/env python3
"""Optional desktop source separation. Requires separately installed Demucs.
Produces a matching AHAP using bass for the bed and drums only for kick detection.
No model weights or Python runtime are embedded in the iOS app.
"""
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import librosa
from generate_ahap import analyze_bass_details, build_pattern, detect_kicks, ANALYSIS_SR


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('audio', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--stems', type=Path, help='Existing folder containing bass.wav and drums.wav; skips Demucs')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    began = time.perf_counter()
    stems = args.stems
    if stems is None:
        subprocess.run([sys.executable, '-m', 'demucs', '-n', 'htdemucs', '-o', str(args.output/'separated'), str(args.audio)], check=True)
        stems = args.output/'separated'/'htdemucs'/args.audio.stem
    bass, sr = librosa.load(stems/'bass.wav', sr=ANALYSIS_SR, mono=True)
    drums, _ = librosa.load(stems/'drums.wav', sr=ANALYSIS_SR, mono=True)
    if abs(len(bass)-len(drums)) > ANALYSIS_SR/10:
        raise ValueError('Bass and drums must have matching, untrimmed timelines')
    analysis = analyze_bass_details(bass, sr)
    analysis.kick_times, analysis.kick_strengths = detect_kicks(drums)
    duration = len(bass)/sr
    pattern = build_pattern(analysis, duration)
    indices = [i for i,e in enumerate(pattern) if e['Event']['EventType']=='HapticTransient' and e['Event']['EventParameters'][1]['ParameterValue']==0.1]
    ahap = {'Version':1.0,'Metadata':{'Generator':'lab-demucs-stems-v1','KickEventIndices':indices,'KickEventTimes':[pattern[i]['Event']['Time'] for i in indices]},'Pattern':pattern}
    target=args.output/(args.audio.stem+'_haptic.ahap')
    target.write_text(json.dumps(ahap,separators=(',',':')))
    (args.output/'stem-benchmark.json').write_text(json.dumps({'wallSeconds':time.perf_counter()-began,'audioSeconds':duration,'events':len(pattern),'kicks':len(indices)},indent=2))
    print(f'Import {args.audio.name} with {target.name}, then select A · Original to play the supplied stem-based pattern.')

if __name__=='__main__':
    main()
