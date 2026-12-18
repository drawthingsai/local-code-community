#!/usr/bin/env python3
"""Check the production MP4 and PNG capture paths on a booted iOS simulator."""
import argparse
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('udid', help='Booted simulator UDID')
args = parser.parse_args()
repo = Path(__file__).resolve().parents[3]
sources = sorted((repo / 'Libraries/HTMLVideoExporter/Sources').glob('*.swift'))
simctl = ['xcrun', 'simctl']
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()


def check_capture(bundle, directory, extension, width, height, viewport):
    page = directory / 'index.html'
    output = directory / f'{width}x{height}.{extension}'
    # Read layout before even the composition element exists. A phone's default CSS
    # viewport can scale a centered marker to the right position despite the wrong size.
    page.write_text(f'''<!doctype html>
    {viewport}
    <script>const initial = [innerWidth, innerHeight];</script>
    <style>body {{margin: 0}}</style>
    <div data-composition-id="test" data-width="{width}" data-height="{height}" data-duration="0.2"></div>
    <script>
    window.html2video = {{seek(t) {{
      if (initial[0] !== {width} || initial[1] !== {height})
        throw Error("Unexpected viewport " + initial);
      if (document.querySelectorAll('meta[name="viewport"]').length > 1)
        throw Error("Duplicate viewport");
      document.body.style.background = Math.round(t * 30) % 2 ? "lime" : "red";
    }}}};
    </script>''')
    subprocess.run([*simctl, 'launch', '--console', '--terminate-running-process', args.udid, bundle, page, output],
                   check=True, timeout=60)
    pixels = subprocess.check_output(['ffmpeg', '-v', 'error', '-i', output, '-pix_fmt', 'rgb24',
                                      '-f', 'rawvideo', '-'])
    stride = width * height * 3
    expected = [(255, 0, 0), (0, 255, 0)] * 3 if extension == 'mp4' else [(255, 0, 0)]
    assert len(pixels) == len(expected) * stride, (output, len(pixels))
    for i, color in enumerate(expected):
        offset = i * stride + ((height // 2) * width + width // 2) * 3
        actual = tuple(pixels[offset:offset + 3])
        assert max(abs(a - b) for a, b in zip(actual, color)) < 20, (output, i, actual, color)


with tempfile.TemporaryDirectory(prefix='html2video-sim-') as temp:
    for extension, main in [('mp4', 'HTML2VideoCLI/Tests/CatalystMain.swift'),
                            ('png', 'HyperFramesCLI/Tests/UIKitCaptureMain.swift')]:
        app = Path(temp) / f'Capture-{extension}.app'
        app.mkdir()
        bundle = 'com.example.html2video.probe-' + uuid.uuid4().hex
        (app / 'Info.plist').write_bytes(plistlib.dumps(dict(
            CFBundleName='Capture', CFBundleIdentifier=bundle, CFBundleExecutable='Capture',
            CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0',
            CFBundleSupportedPlatforms=['iPhoneSimulator'], MinimumOSVersion='16.0',
            UIDeviceFamily=[1, 2], UILaunchScreen={},
            UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False})))
        subprocess.run([
            'xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-parse-as-library', '-swift-version', '5',
            '-target', f'{platform.machine()}-apple-ios16.0-simulator', '-sdk', sdk,
            '-module-cache-path', Path(temp) / 'modules', *sources, repo / 'Apps' / main,
            '-o', app / 'Capture',
        ], check=True)
        subprocess.run(['codesign', '--force', '--sign', '-', app], check=True)
        subprocess.run([*simctl, 'install', args.udid, app], check=True)
        try:
            container = subprocess.check_output(
                [*simctl, 'get_app_container', args.udid, bundle, 'data'], text=True).strip()
            directory = Path(container) / 'Documents'
            check_capture(bundle, directory, extension, 320, 180, '')
            check_capture(bundle, directory, extension, 180, 320,
                          '<meta name="viewport" content="width=device-width, initial-scale=1">')
        finally:
            subprocess.run([*simctl, 'uninstall', args.udid, bundle], check=True)
        print(f'PASS {extension} viewport and decoded pixels on {args.udid}')
