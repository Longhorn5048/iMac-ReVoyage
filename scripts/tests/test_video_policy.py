#!/usr/bin/env python3
"""Run video policy XCTest cases without launching the Sender or hardware codecs.

Extract the production value types that otherwise live alongside app code.
The full application is compiled separately; this harness exercises its pure
policies and memory-only pixel metadata, not capture or virtual displays.
"""
from pathlib import Path
import os
import subprocess
import tempfile


def declaration(source, marker):
    start = source.index(marker)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def main():
    root = Path(__file__).resolve().parents[2]
    developer = Path(os.environ.get('DEVELOPER_DIR') or
                     subprocess.check_output(['xcode-select', '-p'], text=True).strip()).resolve()
    platform = developer / 'Platforms/MacOSX.platform/Developer'
    frameworks, support = platform / 'Library/Frameworks', platform / 'usr/lib'
    private_frameworks = platform / 'Library/PrivateFrameworks'
    if not (support / 'XCTest.swiftmodule').is_dir():
        raise RuntimeError('Full Xcode is required; set DEVELOPER_DIR to its Developer directory')
    service = (root / 'TargetBridge-Sender/TBDisplaySender/TBDisplaySenderService.swift').read_text()
    virtual = (root / 'TargetBridge-Sender/TBDisplaySender/ReceiverBackedVirtualDisplaySession.swift').read_text()
    protocol = (root / 'TargetBridge-Sender/TBDisplayShared/TBMonitorProtocol.swift').read_text()
    # Only the capture-source cases/id are used by the profile. Omit its UI
    # localization and virtual-display identity methods from this small module.
    capture = declaration(service, 'enum TBDisplayCaptureSource:')
    capture = capture[:capture.index('    func title(')] + '}\n'
    classes = ['TBDisplayProfileTests', 'TBVideoQualityPolicyTests', 'TBVideoBandwidthBudgetTests',
               'TBCaptureContinuityTests']
    with tempfile.TemporaryDirectory(prefix='revoyage-video-policy-') as folder:
        work = Path(folder)
        types = work / 'ProductionTypes.swift'
        types.write_text('import Foundation\nimport ScreenCaptureKit\nimport VideoToolbox\nimport CoreGraphics\n' +
                         declaration(service, 'final class TBBoundedAudioSendGate:') + '\n' +
                         declaration(service, 'enum TBDisplayCapturePreset:') + '\n' + capture + '\n' +
                         declaration(virtual, 'struct TBVirtualDisplayModeSize:') + '\n' +
                         declaration(protocol, 'struct TBMonitorReceiverMetrics:'))
        sources = [types, root / 'TargetBridge-Sender/TBDisplaySender/TBDisplayProfile.swift']
        sources += [root / 'TargetBridge-Sender/TBDisplayShared' / (name + '.swift') for name in
                    ['TBVideoQualityPolicy', 'TBVideoBandwidthBudget', 'TBBandwidthAllocation',
                     'TBAudioOutputRoute', 'TBIdleFrameRefresh', 'TBScreenCaptureAccess', 'TBSenderSleepState']]
        subprocess.run(['xcrun', 'swiftc', '-emit-library', '-emit-module', '-enable-testing',
                        '-module-name', 'TargetBridge', '-target', 'arm64-apple-macos14.0', *map(str, sources),
                        '-o', str(work / 'libTargetBridge.dylib'), '-emit-module-path',
                        str(work / 'TargetBridge.swiftmodule')], check=True)
        runner = 'import XCTest\nimport Foundation\nlet suite = XCTestSuite(name: "Video policy")\n'
        for name in classes:
            runner += ('for test in ' + name + '.defaultTestSuite.tests where '
                       '!test.name.contains("test1080pDesktopEncodingPreservesThinLinesWithinTheExistingBudget") '
                       '{ suite.addTest(test) }\n')
        runner += ('suite.run()\nguard let run = suite.testRun, run.executionCount > 0 else '
                   '{ fatalError("No tests ran") }\nexit(run.totalFailureCount == 0 ? 0 : 1)\n')
        entry = work / 'main.swift'
        entry.write_text(runner)
        tests = [root / 'TargetBridge-Sender/TBDisplaySenderTests' / (name + '.swift') for name in classes]
        command = ['xcrun', 'swiftc', '-target', 'arm64-apple-macos14.0', '-F', str(frameworks),
                   '-I', str(support), '-L', str(support), '-I', str(work), '-L', str(work), '-lTargetBridge',
                   *map(str, tests), str(entry)]
        for path in [work, frameworks, private_frameworks, support]:
            command += ['-Xlinker', '-rpath', '-Xlinker', str(path)]
        subprocess.run(command + ['-o', str(work / 'policy-tests')], check=True)
        subprocess.run([str(work / 'policy-tests')], check=True)


if __name__ == '__main__':
    main()
