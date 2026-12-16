"""Check the active toolchain before building and the device app before packaging."""

import argparse
import plistlib
import re
import subprocess
from pathlib import Path

MIN_MAJOR = 27


def check_version(label, version):
    if not re.fullmatch(r'[0-9]+(?:\.[0-9]+)*', version) or int(version.split('.')[0]) < MIN_MAJOR:
        raise SystemExit(f'{label} must be {MIN_MAJOR} or newer, got {version!r}')


def check_toolchain():
    xcode = subprocess.check_output(['xcodebuild', '-version'], text=True)
    print(xcode.strip())
    check_version('Xcode', xcode.splitlines()[0].removeprefix('Xcode '))
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-version'], text=True).strip()
    print(f'iPhoneOS SDK {sdk}')
    check_version('iPhoneOS SDK', sdk)


def check_app(app):
    with (app / 'Info.plist').open('rb') as source:
        info = plistlib.load(source)
    sdk = info.get('DTSDKName', '')
    xcode = info.get('DTXcode', '')
    minimum = info.get('MinimumOSVersion', '')
    print(f'{app}: DTSDKName={sdk}, DTXcode={xcode}, MinimumOSVersion={minimum}')
    if info.get('DTPlatformName') != 'iphoneos' or not sdk.startswith('iphoneos'):
        raise SystemExit('Expected a device build with an iPhoneOS SDK')
    check_version('Packaged iPhoneOS SDK', sdk.removeprefix('iphoneos'))
    if not re.fullmatch(r'[0-9]{4}', xcode) or int(xcode) < MIN_MAJOR * 100:
        raise SystemExit(f'Expected Xcode {MIN_MAJOR}+ in the app, got DTXcode={xcode!r}')
    if minimum != '17.0':
        raise SystemExit(f'Expected an iOS 17.0 deployment target, got {minimum!r}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', nargs='?', type=Path)
    args = parser.parse_args()
    if args.app is None:
        check_toolchain()
    else:
        check_app(args.app)
