#!/usr/bin/env python3
"""Run portable Swift signal/cache tests on macOS (Xcode required)."""
from pathlib import Path
import os, subprocess, tempfile, sys
root=Path(__file__).resolve().parents[1]
sources=['HapticEnvelope','LabModels','OnDeviceHapticGenerator','ExperimentalBassAnalyzer','HapticEventStore','LabGenerationService','HapticChunkScheduler']
tests=sys.argv[1:] or ['LabTests','HapticTuningTests','ChunkSchedulingTests','HapticEnvelopeTests','PhoneGenerationTests','TrackLibraryTests']
source='\n'.join((root/'HapticApp'/'Sources'/f'{name}.swift').read_text() for name in sources+['TrackLibrary'])
source+='\n'+'\n'.join((root/'tests'/f'{name}.swift').read_text().replace('@main struct','struct') for name in tests)
source+='\n'+'\n'.join(f'try {name}.main()' for name in tests)
env=os.environ.copy(); env.setdefault('DEVELOPER_DIR','/Applications/Xcode.app/Contents/Developer')
with tempfile.TemporaryDirectory(prefix='haptic-tests-') as folder:
    path=Path(folder)/'Tests.swift'; path.write_text(source)
    subprocess.run(['xcrun','swift','-module-cache-path','/tmp/haptic-swift-module-cache',str(path)],cwd=root,env=env,check=True)
