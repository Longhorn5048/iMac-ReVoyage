#!/usr/bin/env python3
"""Memory-only Swift encoder / Catalina C decoder wire tests. No app or screen."""
from pathlib import Path
import subprocess
import tempfile
import shutil
root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix='revoyage-rgb-test-') as directory:
    work = Path(directory)
    shutil.copyfile(root/'scripts/tests/fixtures/rgb444_sender.swift', work/'main.swift')
    subprocess.run(['xcrun','swiftc','-O',str(root/'TargetBridge-Sender/TBDisplayShared/TBRGBFrame.swift'),
                    str(work/'main.swift'),'-o',str(work/'sender')],check=True)
    subprocess.run(['xcrun','clang','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',
                    str(root/'TargetBridge-Receiver/TBReceiverC/tests/test_rgb_frame.c'),'-lz','-o',str(work/'receiver')],check=True)
    subprocess.run([str(work/'sender'),str(work/'rgb.packet'),str(work/'rgb.pixels')],check=True)
    subprocess.run([str(work/'receiver')],check=True)
    subprocess.run([str(work/'receiver'),str(work/'rgb.packet'),str(work/'rgb.pixels')],check=True)
