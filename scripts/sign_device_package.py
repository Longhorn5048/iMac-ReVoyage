#!/usr/bin/env python3
"""Run inside the ReVoyage signing kit. No installation or key export."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parent
tools = root / 'Tools'
args = argparse.ArgumentParser()
args.add_argument('--check', action='store_true', help='temporary ad-hoc rebuild only')
args.add_argument('--identity', help='Developer ID Application: Name (TEAMID)')
args.add_argument('--notary-profile', help='optional notarytool keychain profile, submits to Apple')
options = args.parse_args()
if options.check:
    if options.identity or options.notary_profile:
        args.error('--check cannot sign for distribution or submit')
    team, identity = 'TEST000000', '-'
else:
    identity = options.identity or ''
    match = re.fullmatch(r'Developer ID Application: .+ \(([A-Z0-9]{10})\)', identity)
    if not match:
        args.error('请用 --identity 指定完整的 Developer ID Application 证书名称')
    team = match[1]

def run(*cmd, **kw):
    subprocess.run(cmd, check=True, **kw)

def output(*cmd):
    return subprocess.check_output(cmd)

def read(path):
    return plistlib.loads(path.read_bytes())

def write(path, data):
    path.write_bytes(plistlib.dumps(data))

def verify(path):
    run('codesign', '--verify', '--all-architectures', '--deep', '--strict', path)

def sign(path, ent=None):
    cmd = ['codesign', '--force', '--options', 'runtime', '--sign', identity]
    if not options.check:
        cmd.append('--timestamp')
    if ent:
        cmd.extend(['--entitlements', ent])
    run(*cmd, path)
    verify(path)

def profile(bundle, name, ent):
    if options.check:
        return
    src = root / 'Profiles' / (name + '.provisionprofile')
    # The camera's macOS Team-ID-prefixed group and sandbox do not require
    # provisioning. Keep the profile mandatory for any extra capability.
    if (name == 'Camera' and not src.exists() and ent == {
        'com.apple.security.app-sandbox': True,
        'com.apple.security.application-groups': [team + '.com.targetbridge.sender'],
    }):
        return
    if not src.is_file():
        raise SystemExit('缺少 ' + str(src))
    p = plistlib.loads(output('security', 'cms', '-D', '-i', src))
    permitted = p['Entitlements']
    identifier = read(bundle / 'Contents/Info.plist')['CFBundleIdentifier']
    appid = permitted.get('com.apple.application-identifier', '')
    if (team not in p.get('TeamIdentifier', []) or
        not appid.endswith('.' + identifier) or
        p['ExpirationDate'] <= datetime.datetime.utcnow() or
        permitted.get('com.apple.security.get-task-allow') or
        permitted.get('get-task-allow') or p.get('ProvisionedDevices') or
        (name == 'Sender' and not permitted.get('com.apple.developer.system-extension.install'))):
        raise SystemExit('请检查 Developer ID 描述文件的团队、App ID、有效期及权限 ' + str(src))
    if not any(hashlib.sha1(c).hexdigest().upper() == cert for c in p['DeveloperCertificates']):
        raise SystemExit('描述文件不含所选证书 ' + str(src))
    groups = permitted.get('com.apple.security.application-groups')
    if groups and not any(g in groups for g in (team + '.com.targetbridge.sender', team + '.*', '*')):
        raise SystemExit('描述文件缺少共用 App Group ' + str(src))
    ent['com.apple.application-identifier'] = appid
    ent['com.apple.developer.team-identifier'] = team
    shutil.copyfile(src, bundle / 'Contents/embedded.provisionprofile')

def archive(folder, dest):
    run('ditto', '-c', '-k', '--keepParent', folder, dest)

if not options.check:
    ids = output('security', 'find-identity', '-v', '-p', 'codesigning').decode()
    found = re.findall(r'([A-Fa-f0-9]{40}) "' + re.escape(identity) + '"', ids)
    if len(found) != 1:
        raise SystemExit('钥匙串中需要唯一匹配的有效证书及私钥')
    cert = found[0].upper()
    identity = cert

with tempfile.TemporaryDirectory(prefix='ReVoyage-') as work:
    tmp = Path(work)
    dist = tmp / 'ReVoyage'
    run('ditto', root / 'Payload', dist)
    run('xattr', '-cr', dist)
    host = dist / 'Sender/iMac ReVoyage Sender.app'
    camera = host / 'Contents/Library/SystemExtensions/com.targetbridge.sender.camera.systemextension'
    archs = output('lipo', '-archs', host / 'Contents/MacOS/TargetBridge').decode().strip()
    run('/bin/sh', tools / 'scripts/build_virtual_devices.sh', host, archs,
        env=dict(os.environ, DEVELOPMENT_TEAM=team, CODE_SIGNING_ALLOWED='NO'))
    for bundle, name, template in [(host,'Sender',tools / 'Sender.entitlements'),
                                    (camera,'Camera',tools / 'VirtualDevices/Camera/Extension.entitlements')]:
        file = bundle / 'Contents/Info.plist'
        info = read(file)
        info['ReVoyageSigningTeam'] = team
        info['CFBundleVersion'] = (root / 'Build.txt').read_text().strip()
        write(file, info)
        ent = read(template)
        ent['com.apple.security.application-groups'] = [team + '.com.targetbridge.sender']
        if name == 'Sender':
            ent['com.apple.security.device.camera'] = True
            ent['com.apple.security.automation.apple-events'] = True
        profile(bundle, name, ent)
        write(tmp / (name + '.plist'), ent)
    sign(camera, tmp / 'Camera.plist')
    for device in ['Microphone','Speaker']:
        plugin = host / ('Contents/Resources/ReVoyage' + device + '.driver')
        exe = plugin / ('Contents/MacOS/ReVoyage' + device)
        for arch in archs.split():
            if team.encode() not in output('strings', '-arch', arch, exe):
                raise SystemExit('未在驱动中找到预期 Team ID ' + arch)
        sign(plugin)
    apps = [host] + sorted((dist / 'Receiver').glob('*.app'))
    if len(apps) != 5:
        raise SystemExit('应用数量不正确')
    for app in apps:
        info = read(app / 'Contents/Info.plist')
        for lib in (app / 'Contents/Frameworks').glob('*.dylib'):
            sign(lib)
        for exe in (app / 'Contents/MacOS').iterdir():
            if exe.name != info['CFBundleExecutable']:
                sign(exe)
        ent = None
        if app == host:
            ent = tmp / 'Sender.plist'
        elif info['CFBundleIdentifier'] in ('re.voyage.media-bridge','re.voyage.rescue'):
            ent = tools / 'Rescue.entitlements'
        sign(app, ent)
    if options.check:
        archive(dist, tmp / 'check.zip')
        run('ditto','-x','-k',tmp / 'check.zip',tmp / 'check')
        for app in apps:
            verify(tmp / 'check' / app.relative_to(tmp))
        print('本地重建及封包校验通过。未安装、未公证。')
    else:
        dest = root / 'Output' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
        dest.mkdir(parents=True)
        archive(dist, dest / 'Signed.zip')
        print(dest / 'Signed.zip', flush=True)
        if options.notary_profile:
            response = output('xcrun','notarytool','submit',dest / 'Signed.zip',
                '--keychain-profile',options.notary_profile,'--wait','--output-format','json')
            (dest / 'notary.json').write_bytes(response)
            result = json.loads(response)
            print(result)
            if result.get('status') != 'Accepted':
                raise SystemExit('公证未通过，请查看 notary.json 中的提交编号')
            for app in apps:
                run('xcrun','stapler','staple',app)
                run('xcrun','stapler','validate',app)
                verify(app)
            archive(dist, dest / 'Notarized.zip')
            print(dest / 'Notarized.zip')
