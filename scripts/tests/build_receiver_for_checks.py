#!/usr/bin/env python3
"""Compile current Receiver to a fresh local build directory (no app launch).
Arguments: architecture, SDL headers, FFmpeg headers, library directory, output.
Used when the normal dependency prefix or Rosetta is unavailable.
"""
from pathlib import Path
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
root=Path(__file__).resolve().parents[2]
arch,sdl,ffmpeg,libs,output=sys.argv[1:]
sdl,ffmpeg,libs,output=(Path(p).resolve() for p in (sdl,ffmpeg,libs,output))
output.mkdir(parents=True,exist_ok=True)
cc='/Library/Developer/CommandLineTools/usr/bin/clang'
base=[cc,'-arch',arch,'-mmacosx-version-min='+('10.15' if arch=='x86_64' else '14.0'),
      '-isysroot','/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk','-O2','-g','-Wall','-Wextra',
      '-Wno-unused-parameter','-I'+str(sdl),'-I'+str(ffmpeg),'-DTB_RECEIVER_VERSION="0.6.4"',
      '-DTB_RECEIVER_BUILD="hybrid-static-rgb"', '-DTB_LANGUAGE_SOURCE_DIR="'+str(root/'TargetBridge-Shared/Languages')+'"']
receiver=root/'TargetBridge-Receiver/TBReceiverC'
sources=[receiver/'src'/name for name in ['main.c','net.c','decoder.c','display.c','tb_i18n.c','tb_gesture_bridge.m']]
sources += [root/'RescueReceiver/DisplaySignalState.c']
def compile_one(source):
    obj=output/(source.stem+'.o')
    flags=['-fobjc-arc'] if source.suffix=='.m' else ['-std=c11']
    subprocess.run(base+flags+['-c',str(source),'-o',str(obj)],check=True)
    return obj
with ThreadPoolExecutor(max_workers=4) as pool:
    objects=list(pool.map(compile_one,sources))
frameworks=['ApplicationServices','AppKit','Foundation','CoreFoundation','CoreGraphics','CoreText',
            'VideoToolbox','CoreMedia','CoreVideo','IOSurface','CoreServices','CoreAudio','IOKit']
link=['-L'+str(libs),'-lSDL2','-lavcodec','-lavutil','-lz','-Wl,-rpath,@executable_path/../Frameworks']
for framework in frameworks: link += ['-framework',framework]
subprocess.run(base+list(map(str,objects))+link+['-o',str(output/'TargetBridgeReceiver')],check=True)
if arch=='arm64':
    for name in ['decoder_failures','display_profile','session_gate','decoder_tags']:
        source=receiver/'tests'/('test_'+name+'.c')
        omit={'main','display'} if name=='display_profile' else {'main'}
        linked=[] if name in ['decoder_failures','decoder_tags'] else [p for p in objects if p.stem not in omit]
        binary=output/('test_'+name)
        subprocess.run(base+[str(source)]+list(map(str,linked))+link+
                       ['-Wl,-rpath,'+str(libs),'-o',str(binary)],check=True)
        subprocess.run([str(binary)],check=True)
print('Receiver',arch,'build/checks passed')
