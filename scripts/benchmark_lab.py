#!/usr/bin/env python3
"""Compare Python, native original and experimental generators on identical audio.
Requires macOS/Xcode and the project's Python dependencies. Optional labeled kick
onsets JSON (array of seconds) reports one-to-one precision/recall within 50 ms.
No unlabeled event count is presented as an accuracy score.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT))

def score(predicted, truth):
    remaining=list(truth); matched=0; errors=[]
    for t in sorted(predicted):
        if not remaining: break
        nearest=min(range(len(remaining)),key=lambda i:abs(remaining[i]-t))
        if abs(remaining[nearest]-t)<=.05:
            errors.append(abs(remaining.pop(nearest)-t)); matched+=1
    return {'precision':matched/max(1,len(predicted)),'recall':matched/max(1,len(truth)),
            'meanAbsoluteTimingErrorSeconds':sum(errors)/len(errors) if errors else None}

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('audio',type=Path); p.add_argument('output',type=Path); p.add_argument('--kick-labels',type=Path)
    args=p.parse_args(); args.output.mkdir(parents=True,exist_ok=True)
    from generate_ahap import generate_ahap
    began=time.perf_counter(); output=args.output/'python.ahap'
    generate_ahap(str(args.audio),str(output)); elapsed=time.perf_counter()-began
    report={'python':{'seconds':elapsed}}
    sources=['HapticEnvelope','LabModels','OnDeviceHapticGenerator','ExperimentalBassAnalyzer','HapticEventStore','LabGenerationService']
    program='\n'.join((ROOT/'HapticApp'/'Sources'/f'{name}.swift').read_text() for name in sources)
    program+='''
let audio=URL(fileURLWithPath:CommandLine.arguments[1])
let destination=URL(fileURLWithPath:CommandLine.arguments[2])
let duration=CMTimeGetSeconds(AVURLAsset(url:audio).duration)
var report:[String:Double]=[:]
for detector in LabDetector.allCases {
    let began=Date()
    let baseline=detector == .baseline ? try BassStreamAnalyzer() : nil
    let experiment=detector == .experimental ? try ExperimentalBassAnalyzer() : nil
    try LabGenerationService.decode(audio:audio,cancellation:GenerationCancellation()) { values in baseline?.append(values); experiment?.append(values) }
    let events=baseline?.finish(duration:duration) ?? experiment!.finish(duration:duration)
    try OnDeviceHapticGenerator.encode(events).write(to:destination.appendingPathComponent(detector.rawValue+".ahap"))
    report[detector.rawValue]=Date().timeIntervalSince(began)
}
try JSONEncoder().encode(report).write(to:destination.appendingPathComponent("native-times.json"))
'''
    env=os.environ.copy(); env.setdefault('DEVELOPER_DIR','/Applications/Xcode.app/Contents/Developer')
    with tempfile.TemporaryDirectory(prefix='haptic-benchmark-') as temporary:
        source=Path(temporary)/'benchmark.swift'; source.write_text(program)
        subprocess.run(['xcrun','swift','-module-cache-path',str(Path(temporary)/'modules'),str(source),str(args.audio.resolve()),str(args.output.resolve())],check=True,env=env)
    times=json.loads((args.output/'native-times.json').read_text())
    report.update({k:{'seconds':v} for k,v in times.items()})
    truth=json.loads(args.kick_labels.read_text()) if args.kick_labels else None
    for name,row in report.items():
        file=args.output/f'{name}.ahap'; pattern=json.loads(file.read_text()); kicks=pattern['Metadata']['KickEventTimes']
        row.update(events=len(pattern['Pattern']),kicks=len(kicks),bytes=file.stat().st_size)
        if truth is not None: row.update(score(kicks,truth))
    (args.output/'comparison.json').write_text(json.dumps(report,indent=2)); print(json.dumps(report,indent=2))
if __name__=='__main__': main()
