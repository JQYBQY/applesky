"""Renew only an enrolled, verified private AppleSky stage. No checkout or network sync."""
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
STATE = ROOT / 'renew-target.json'
STATUS = ROOT / 'renew-status.json'
PRODUCT = Path('Derived/Build/Products/Release-iphoneos/AppleSky.app')
LEAD = 3 * 86400


def require(ok):
    if not ok:
        raise ValueError('target mismatch')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, record):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        stream.write(json.dumps(record, sort_keys=True).encode())
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(stream.name, path)


def inputs(folder):
    files = {}
    for name in ('AppleSky', 'AppleSky.xcodeproj'):
        base = folder / name
        require(base.is_dir() and not base.is_symlink())
        for path in sorted(base.rglob('*')):
            require(not path.is_symlink())
            if path.is_file():
                files[str(path.relative_to(folder))] = sha(path)
    require('AppleSky.xcodeproj/project.pbxproj' in files)
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def profile(app):
    return plistlib.loads(sp.check_output(
        ['security', 'cms', '-D', '-i', str(app / 'embedded.mobileprovision')], stderr=sp.DEVNULL))


def verify(app, target):
    sp.run(['codesign', '--verify', '--strict', '--deep', str(app)], capture_output=True, check=True)
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    require(info['CFBundleIdentifier'] == target['bundle'] and
            info['CFBundleVersion'] == target['build'] and
            info['CFBundleShortVersionString'] == target['version'])
    signed = plistlib.loads(sp.check_output(
        ['codesign', '-d', '--entitlements', '-', '--xml', str(app)], stderr=sp.DEVNULL))
    data = profile(app)
    require(signed['application-identifier'] == data['Entitlements']['application-identifier']
            == target['team'] + '.' + target['bundle'])
    require(target['team'] in data['TeamIdentifier'] and target['udid'] in data['ProvisionedDevices'])
    return int(data['ExpirationDate'].replace(tzinfo=datetime.timezone.utc).timestamp())


def device(target, args, timeout=40):
    cmd = ['xcrun', 'devicectl', 'device', *args, '--device', target['udid'],
           '--json-output', '-', '--timeout', str(timeout)]
    return json.loads(sp.check_output(cmd, stderr=sp.DEVNULL, timeout=timeout+15))['result']


def check_phone(target):
    apps = device(target, ['info', 'apps', '--include-all-apps', '--search', 'AppleSky'])['apps']
    matches = [a for a in apps if a.get('name', '').lower() == 'applesky'
               or a.get('bundleIdentifier') == target['bundle']]
    require(len(matches) == 1 and matches[0]['bundleIdentifier'] == target['bundle']
            and matches[0]['bundleVersion'] == target['build'] and matches[0]['version'] == target['version'])


def sign(work, original, team, bundle, udid):
    data = profile(original)
    uuid = data['UUID']
    require(re.fullmatch('[A-Fa-f0-9-]{36}', uuid))
    require(data['Entitlements']['application-identifier'] == team + '.' + bundle)
    require(udid in data['ProvisionedDevices'] and team in data['TeamIdentifier'])
    cached = Path.home()/'Library/Developer/Xcode/UserData/Provisioning Profiles'/(uuid + '.mobileprovision')
    backup = work/'previous.mobileprovision'
    parked = False
    args = ['/usr/bin/xcodebuild', '-project', 'AppleSky.xcodeproj', '-scheme', 'AppleSky',
            '-configuration', 'Release', '-destination', 'platform=iOS,id=' + udid,
            '-destination-timeout', '45', '-derivedDataPath', str(work/'Derived'), '-jobs', '3',
            '-allowProvisioningUpdates', 'CODE_SIGN_STYLE=Automatic', 'DEVELOPMENT_TEAM=' + team,
            'CODE_SIGN_IDENTITY=Apple Development', 'build']
    try:
        # Xcode can reuse the expiring profile even with -allowProvisioningUpdates.
        # Temporarily set aside only the byte-identical app-specific public profile.
        if cached.is_file() and not cached.is_symlink() and not backup.exists() and sha(cached) == sha(original/'embedded.mobileprovision'):
            cached.rename(backup)
            parked = True
        with (work/'build.log').open('wb') as log:
            sp.run(args, cwd=work, stdout=log, stderr=sp.STDOUT, timeout=900, check=True)
    finally:
        if parked and not cached.exists():
            backup.rename(cached)


def stage_path(name):
    require(re.fullmatch(r'AS[0-9]+-[0-9a-f]{12}', name))
    folder = ROOT / 'personal-builds' / name
    require(folder.resolve() == folder)
    return folder


def enroll(name, team, bundle, udid):
    """Called after a direct install, never from the timer."""
    stage = stage_path(name)
    record = json.loads((stage / 'build-record.json').read_bytes())
    require(bundle.startswith('art.purplesky.applesky.personal.'))
    require(record['localBuild'] == name == 'AS' + record['build'] + '-' + sha(stage/'source.patch')[:12])
    require(record['localPatchSHA256'] == sha(stage/'source.patch'))
    require(record['sourceHashes'] == {str(f.relative_to(stage)): sha(f)
                                      for f in (stage/'AppleSky').rglob('*.swift')})
    target = dict(stage=name, team=team, bundle=bundle, udid=udid, build=record['build'],
                  version=record['version'], inputs=inputs(stage), expiry=record['expiry'])
    if STATE.exists():
        last = json.loads(STATE.read_bytes())
        require(all(last[key] == target[key] for key in ('team', 'udid', 'bundle')))
        require(int(target['build']) > int(last['build']))
    require(verify(stage / PRODUCT, target) == target['expiry'] > time.time())
    check_phone(target)
    save(STATE, target)


def issue(target, stage, original):
    with tempfile.TemporaryDirectory(dir=ROOT, prefix='sign-') as tmp:
        work = Path(tmp)
        for folder in ('AppleSky', 'AppleSky.xcodeproj'):
            shutil.copytree(stage/folder, work/folder, symlinks=True)
        require(inputs(work) == target['inputs'])
        sign(work, original, target['team'], target['bundle'], target['udid'])
        expiry = verify(work / PRODUCT, target)
        if expiry <= max(target['expiry'], time.time() + 3600):
            return None
        pending = stage / ('renewal-' + str(expiry) + '.app')
        require(not pending.exists())
        (work / PRODUCT).rename(pending)
        target['pending'] = expiry
        save(STATE, target)
        return expiry


def renew(target, now):
    if now < target['expiry'] - LEAD:
        return 'ready', target['expiry'] - LEAD
    require(type(target['expiry']) is int and type(target.get('pending', 0)) is int)
    stage = stage_path(target['stage'])
    require(inputs(stage) == target['inputs'])
    original = stage / PRODUCT
    if target.get('renewed'):
        original = stage / ('renewal-' + str(target['expiry']) + '.app')
    require(verify(original, target) == target['expiry'])
    check_phone(target)
    if target.get('pending', 0) <= now + 3600:
        if not issue(target, stage, original):
            return 'awaiting-longer-profile', now + 3 * 3600
    expiry = target['pending']
    pending = stage / ('renewal-' + str(expiry) + '.app')
    require(verify(pending, target) == expiry > target['expiry'])
    require(json.loads(STATE.read_bytes()) == target)
    check_phone(target)
    device(target, ['install', 'app', str(pending)], timeout=120)
    check_phone(target)
    check_phone(target)
    previous = target.get('renewed')
    target.update(expiry=target.pop('pending'), renewed=True, verifiedAt=int(time.time()))
    save(STATE, target)
    if previous and original.is_dir() and not original.is_symlink() and original.parent == stage:
        shutil.rmtree(original)
    return 'renewed', max(now + 3600, expiry - LEAD)


def scheduled():
    now = int(time.time())
    target = json.loads(STATE.read_bytes())
    if STATUS.exists():
        last = json.loads(STATUS.read_bytes())
        if (last['stage'] == target['stage'] and last['expiry'] == target['expiry']
                and now < last['nextCheck']):
            return 0
    try:
        result, retry = renew(target, now)
    except ValueError:
        result, retry = 'check-enrollment', now + 1800
    except (OSError, sp.SubprocessError, KeyError, TypeError):
        result, retry = 'retry-device-or-signing', now + 900
    save(STATUS, dict(stage=target['stage'], expiry=target['expiry'], checked=now,
                      result=result, nextCheck=retry))
    return int(result not in ('ready', 'renewed', 'awaiting-longer-profile'))


if __name__ == '__main__':
    os.umask(0o077)
    if sys.argv[1:] != ['--scheduled']:
        sys.exit(2)
    with (ROOT / 'renew.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit(0)
        sys.exit(scheduled())
