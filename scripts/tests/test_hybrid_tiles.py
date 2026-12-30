#!/usr/bin/env python3
"""Production Swift -> Catalina C memory-only hybrid wire regression."""
from pathlib import Path
import shutil
import subprocess
import tempfile
root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix='revoyage-hybrid-test-') as directory:
    work = Path(directory)
    shutil.copyfile(root/'scripts/tests/fixtures/hybrid_sender.swift', work/'main.swift')
    subprocess.run(['xcrun','swiftc','-O',str(root/'TargetBridge-Sender/TBDisplayShared/TBHybridTiles.swift'),
                    str(work/'main.swift'),'-o',str(work/'sender')],check=True)
    subprocess.run(['xcrun','clang','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',
                    str(root/'TargetBridge-Receiver/TBReceiverC/tests/test_hybrid_tiles.c'),'-lz','-o',str(work/'receiver')],check=True)
    subprocess.run([str(work/'sender'),str(work)],check=True)
    subprocess.run([str(work/'receiver'),str(work)],check=True)
