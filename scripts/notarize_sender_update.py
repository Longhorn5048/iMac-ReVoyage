"""Sign the speaker driver, camera extension and Sender and submit one Sender archive."""
import argparse, datetime, fcntl, hashlib, json, os, plistlib, shutil, subprocess, tempfile
from pathlib import Path

root = Path(__file__).resolve().parent
team = os.environ.get('REVOYAGE_TEAM_ID', '')
bundle = 'com.targetbridge.sender'
p = argparse.ArgumentParser()
p.add_argument('--check', action='store_true', help='offline verification only')
p.add_argument('--profile', help='notarytool keychain profile')
args = p.parse_args()
if len(team) != 10 or not team.isascii() or not team.isalnum() or team != team.upper():
    p.error('Set REVOYAGE_TEAM_ID to your 10-character Apple Developer Team ID')
if not args.check and not args.profile:
    p.error('请提供钥匙串中的公证配置名称')

def run(*cmd):
    subprocess.run(cmd, check=True)

def read(*cmd):
    return subprocess.check_output(cmd)

def plist(file):
    return plistlib.loads(file.read_bytes())

def sha(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()

def require(ok, message):
    if not ok:
        raise SystemExit(message)

def save(file, data):
    writing = file.with_suffix('.tmp')
    with writing.open('w') as f:
        json.dump(data, f)
        f.flush()
        os.fsync(f.fileno())
    writing.replace(file)

def archive(path, zipfile):
    run('ditto','-c','-k','--keepParent',path,zipfile)

def notary(action, *params):
    return json.loads(read('xcrun','notarytool',action,*params,'--keychain-profile',args.profile,
                           '--output-format','json','--no-progress'))

def sign(path, *extra):
    run('codesign','--force','--options','runtime','--sign',identity,
        *([] if args.check else ['--timestamp']),*extra,path)

def verify(path, identifier, official):
    options = ['codesign','--verify','--strict','--deep','--all-architectures']
    if official:
        options += ['-R', '=identifier "'+identifier+'" and anchor apple generic and '
                    'certificate leaf[subject.OU] = "'+team+'" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists']
    run(*options,path)
    binary = path
    if path.is_dir():
        info = plist(path/'Contents/Info.plist')
        require(info['CFBundleIdentifier']==identifier, '标识不匹配 '+str(path))
        binary = path/'Contents/MacOS'/info['CFBundleExecutable']
    require(set(read('lipo','-archs',binary).split())=={b'arm64',b'x86_64'},'架构缺失 '+str(path))
    if official:
        details = subprocess.check_output(['codesign','-dvvv',path],stderr=subprocess.STDOUT)
        require(b'Timestamp=' in details and b'(runtime)' in details, '缺少安全时间戳或强化运行时 '+str(path))
    return binary

def check_app(app, official):
    main = verify(app,bundle,official)
    c = app/'Contents'
    meta = plist(c/'Info.plist')
    require(meta['ReVoyageSigningTeam']==team and meta['CFBundleVersion']==build and
            main.read_bytes().count(build.encode())>=2, 'Sender 内部构建号或团队不匹配')
    require(plistlib.loads(read('codesign','-d','--entitlements','-','--xml',app))==plist(ent),'Sender 实际权限与交接权限不一致')
    camera = c/'Library/SystemExtensions/com.targetbridge.sender.camera.systemextension'
    cam_binary = verify(camera,bundle+'.camera',official)
    cm = plist(camera/'Contents/Info.plist')
    require(cm['CFBundleVersion']==build and cm['CFBundleShortVersionString']=='1.2' and
            cam_binary.read_bytes().count(b'4cc_rvdu_glob_0000')>=2, '相机扩展构建号或按需属性不正确')
    group = team+'.'+bundle
    ce = plistlib.loads(read('codesign','-d','--entitlements','-','--xml',camera))
    require(plist(camera/'Contents/Info.plist')['ReVoyageSigningTeam']==team and
            ce==plist(camera/'Contents/Resources/signing-entitlements.plist') and
            ce['com.apple.security.application-groups']==[group] and ce['com.apple.security.app-sandbox']
            and not ce.get('com.apple.security.get-task-allow'),'相机扩展权限不匹配')
    for name in ['ReVoyageSpeakerInstaller','ReVoyageUninstaller','ReVoyageDeviceInstaller']:
        verify(c/'MacOS'/name,name,True)
    for name, version in [('Microphone','3'), ('Speaker','4')]:
        driver = c/('Resources/ReVoyage'+name+'.driver')
        # Only the new speaker is locally signed before this submission.
        binary = verify(driver,bundle+'.'+name.lower(),official or name=='Microphone')
        require(plist(driver/'Contents/Info.plist')['CFBundleVersion']==version,'音频驱动版本错误')
        if name == 'Speaker':
            require(binary.read_bytes().count(team.encode()) >= 2, '扬声器驱动未配置签名团队')
        run(probe,name,binary)

def unpack(zipfile, folder, official):
    run('ditto','-x','-k',zipfile,folder)
    app = folder/host.name
    check_app(app,official)
    return app

inputs = root/'Inputs'
ent = root/'Sender.entitlements'
manifest = root/'manifest.json'
files = [*inputs.rglob('*'),ent,root/'check_hal_bundle.c']
require(not any(f.is_symlink() for f in files),'交接包内不应出现符号链接')
require({str(f.relative_to(root)):sha(f) for f in files if f.is_file() and f.name!='.DS_Store'} ==
        json.loads(manifest.read_text()),'文件与交接清单不一致，请核对原始包。')
build = plist(inputs/'iMac ReVoyage Sender.app/Contents/Info.plist')['CFBundleVersion']
require(build.isdigit() and len(build)==14,'构建号无效')
out = root/'Output'
signed = out/('ReVoyage-Sender-'+build+'-'+sha(manifest)[:12]+'.zip')
ticket = out/'submission.json'
result = out/'ReVoyage-Sender-Notarized.zip'
with tempfile.TemporaryDirectory(prefix='ReVoyage-Sender-') as t:
    tmp = Path(t)
    probe = tmp/'check-hal'
    run('xcrun','clang',root/'check_hal_bundle.c','-framework','CoreFoundation','-o',probe)
    host = tmp/'iMac ReVoyage Sender.app'
    run('ditto',inputs/host.name,host)
    check_app(host,False)
    contents = host/'Contents'
    group = team+'.'+bundle
    profile = plistlib.loads(read('security','cms','-D','-i',contents/'embedded.provisionprofile'))
    allowed = profile['Entitlements']
    rights = plist(ent)
    require(team in profile['TeamIdentifier'] and profile['ExpirationDate']>datetime.datetime.utcnow()
            and allowed['com.apple.application-identifier']==rights['com.apple.application-identifier']==group
            and allowed['com.apple.developer.team-identifier']==rights['com.apple.developer.team-identifier']==team
            and allowed['com.apple.developer.system-extension.install'] and rights['com.apple.developer.system-extension.install']
            and rights['com.apple.security.device.camera'] and not rights.get('com.apple.security.get-task-allow')
            and rights['com.apple.security.application-groups']==[group]
            and {team+'.*',group}.intersection(allowed['com.apple.security.application-groups']),
            'Sender 描述文件或权限无效、过期或不匹配')
    identity = '-'
    if not args.check:
        out.mkdir(exist_ok=True)
        lock = (out/'.lock').open('a')
        try:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit('本目录已有公证任务正在运行，未重复提交。')
        if not ticket.exists():
            valid = read('security','find-identity','-v','-p','codesigning').decode().splitlines()
            matches = {hashlib.sha1(c).hexdigest().upper() for c in profile['DeveloperCertificates']
                       if any(hashlib.sha1(c).hexdigest().upper() in line and 'Developer ID Application:' in line
                              and '('+team+')' in line for line in valid)}
            require(matches,'缺少原描述文件匹配的 Developer ID Application 证书或私钥，未提交。')
            # Prefer the certificate used for the retained microphone driver.
            run('codesign','-d','--extract-certificates='+str(tmp/'leaf'),
                contents/'Resources/ReVoyageMicrophone.driver')
            original = hashlib.sha1((tmp/'leaf0').read_bytes()).hexdigest().upper()
            require(len(matches)==1 or original in matches,'有多个签名身份但缺少原驱动签名身份，未提交。')
            identity = original if original in matches else matches.pop()
            for tool in ['stapler','notarytool']:
                read('xcrun','--find',tool)
    if args.check or not ticket.exists():
        camera = contents/'Library/SystemExtensions/com.targetbridge.sender.camera.systemextension'
        sign(contents/'Resources/ReVoyageSpeaker.driver')
        sign(camera,'--entitlements',camera/'Contents/Resources/signing-entitlements.plist')
        sign(host,'--entitlements',ent)
        archive(host,tmp/'Signed.zip')
        unpack(tmp/'Signed.zip',tmp/'recheck',not args.check)
        if args.check:
            print('离线检查通过。未使用正式私钥，未提交，未安装。')
            raise SystemExit(0)
        history = notary('history')['history']
        require(not any(item.get('name')==signed.name for item in history),
                'Apple 已有同名提交。请从原解压目录继续，未重复提交。')
        shutil.copyfile(tmp/'Signed.zip',signed)
        require(sha(tmp/'Signed.zip')==sha(signed),'签名归档复制异常，未提交。')
        receipt = {'name':signed.name,'sha256':sha(signed)}
        # Persist the attempt BEFORE upload. A lost response must never trigger a second submit.
        save(ticket,receipt)
        print('预检通过，正在向 Apple 提交这一个归档。请保留此目录。',flush=True)
        submission = notary('submit',signed,'--no-wait')
        receipt['id'] = submission['id']
        save(ticket,receipt)
    receipt = json.loads(ticket.read_text())
    require(signed.name==receipt['name'] and sha(signed)==receipt['sha256'],'原归档已改变，停止操作。')
    if not receipt.get('id'):
        matches = [row['id'] for row in notary('history')['history'] if row.get('name')==signed.name]
        require(len(matches)==1,'上次提交结果不确定，未再次提交。请保留 Output，稍后在原目录重试查询。')
        receipt['id'] = matches[0]
        save(ticket,receipt)
    print('正在查验 Apple 提交编号',receipt['id'],flush=True)
    status = notary('info',receipt['id'])
    require(status.get('name',signed.name)==signed.name,'Apple 记录与本包名称不符，停止操作。')
    if status['status']=='In Progress':
        status = notary('wait',receipt['id'])
    if status['status']!='Accepted':
        run('xcrun','notarytool','log',receipt['id'],out/'Apple-log.json','--keychain-profile',args.profile)
        raise SystemExit('Apple 未接受，请查看 Output/Apple-log.json。不会自动重新提交。')
    accepted = unpack(signed,tmp/'accepted',True)
    run('xcrun','stapler','staple',accepted)
    archive(accepted,tmp/'Notarized.zip')
    final = unpack(tmp/'Notarized.zip',tmp/'final',True)
    run('xcrun','stapler','validate',final)
    shutil.copyfile(tmp/'Notarized.zip',result)
    require(sha(tmp/'Notarized.zip')==sha(result),'成品复制异常，请在原目录重新运行。')
    print('已通过公证和装订验证。只需带回',result,flush=True)
    run('open','-R',result)
