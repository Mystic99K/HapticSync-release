import os
import subprocess
import multiprocessing
from concurrent.futures import ProcessPoolExecutor
import sys
import generate_ahap  # Ensure generate_ahap.py is in the same folder
import re
import argparse
from pathlib import Path


def regenerate_haptics(filepath):
    """Analyze the exact bundled audio; keep music files untouched."""
    audio = Path(filepath)
    output = audio.with_name(audio.stem + '_haptic.ahap')
    # Some original resources use basename.ahap instead.
    if not output.exists() and audio.with_suffix('.ahap').exists():
        output = audio.with_suffix('.ahap')
    try:
        generate_ahap.generate_ahap(str(audio), str(output))
        return f'Regenerated {output.name}'
    except Exception as error:
        raise RuntimeError(f'Failed regenerating {audio.name}: {error}') from error

def process_song(filepath):
    try:
        basename = os.path.basename(filepath)
        name_without_ext = os.path.splitext(basename)[0]
        
        # Clean up filename for Xcode (avoiding crazy characters for resources)
        # Keep alphanumeric, spaces, and standard safe symbols. Replace others with underscore.
        clean_name = re.sub(r'[^a-zA-Z0-9_\- ]', '_', name_without_ext)
        # Reduce multiple underscores
        clean_name = re.sub(r'_+', '_', clean_name).strip('_')
        
        out_audio = os.path.join("HapticApp", "Resources", f"{clean_name}.mp3")
        out_ahap = os.path.join("HapticApp", "Resources", f"{clean_name}_haptic.ahap")
        
        if os.path.exists(out_audio) and os.path.exists(out_ahap):
            return f"Skipped {basename} (already exists)"
            
        import imageio_ffmpeg
        ffmpeg_exe = imageio_ffmpeg.get_ffmpeg_exe()
        
        # Convert to MP3 for the app
        subprocess.run([
            ffmpeg_exe, '-i', filepath, '-q:a', '2', '-y', out_audio
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        
        # Convert to WAV temporarily for librosa
        temp_wav = os.path.join("/tmp", f"{clean_name}_temp.wav")
        subprocess.run([
            ffmpeg_exe, '-i', filepath, '-ar', '48000', '-ac', '1', '-y', temp_wav
        ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        
        # Generate AHAP
        generate_ahap.generate_ahap(temp_wav, out_ahap)
        
        # Clean up temp WAV
        if os.path.exists(temp_wav):
            os.remove(temp_wav)
            
        return f"Successfully processed {basename} -> {clean_name}"
    except Exception as e:
        return f"Failed processing {basename}: {str(e)}"

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description='Prepare songs or refresh bundled haptics')
    parser.add_argument('--regenerate-haptics', action='store_true',
                        help='Regenerate AHAPs from bundled music without re-encoding music')
    parser.add_argument('--workers', type=int, default=min(4, multiprocessing.cpu_count()))
    args = parser.parse_args()
    if args.workers < 1:
        parser.error('--workers must be positive')
    if args.regenerate_haptics:
        # WAV/MP3 versions can share one AHAP: process each output only once.
        files_by_stem = {}
        for audio in sorted(Path('HapticApp/Resources').iterdir()):
            if audio.suffix.lower() in {'.mp3', '.wav', '.m4a'}:
                files_by_stem.setdefault(audio.stem, audio)
        with ProcessPoolExecutor(max_workers=args.workers) as executor:
            for result in executor.map(regenerate_haptics, files_by_stem.values()):
                print(result)
        sys.exit(0)
    songs_dir = "Songs"
    files = []
    for f in os.listdir(songs_dir):
        if f == ".DS_Store": continue
        filepath = os.path.join(songs_dir, f)
        if os.path.isfile(filepath):
            files.append(filepath)
            
    print(f"Starting batch process for {len(files)} files. This may take a few minutes...")
    
    # Process files
    with ProcessPoolExecutor(max_workers=args.workers) as executor:
        results = executor.map(process_song, files)
        for r in results:
            print(r)
    print("Done!")
