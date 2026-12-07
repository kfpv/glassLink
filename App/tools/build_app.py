#!/usr/bin/env python3
"""Incremental universal build. Publish only a complete, verified signed bundle."""
import ctypes
import fcntl
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
os.chdir(ROOT)
BUILD = ROOT / 'build'
BUILD.mkdir(exist_ok=True)
STATE = BUILD / 'incremental-build.json'
FRAMEWORKS = 'IOBluetooth CoreBluetooth AppKit ScreenCaptureKit Metal QuartzCore CoreVideo CoreMedia CoreGraphics ImageIO IOKit CoreImage Network AVFoundation AudioToolbox CoreAudio CoreMediaIO SystemExtensions ServiceManagement ApplicationServices VideoToolbox'.split()
GPU_DEPS = BUILD / 'prores-gpu-deps'
FF_SOURCE = GPU_DEPS / 'FFmpeg-master'
FF_BUILD = GPU_DEPS / 'ffmpeg-x86-build'
GPU_LIBRARIES = [FF_BUILD/'libavcodec/libavcodec.a', FF_BUILD/'libavutil/libavutil.a']
MOLTENVK = GPU_DEPS/'MoltenVK/MoltenVK/dylib/macOS/libMoltenVK.dylib'
GPU_HEADERS = [FF_SOURCE/'libavcodec/avcodec.h', FF_SOURCE/'libavutil/hwcontext_vulkan.h', FF_BUILD/'libavutil/avconfig.h']

PRORES_INPUTS = [*GPU_LIBRARIES, MOLTENVK, *GPU_HEADERS]
PRORES_BUILD = ROOT/'App/tools/build-prores-deps.sh'

def pin_toolchain():
    # Bare `xcrun --show-sdk-path` can resolve to the Command Line Tools SDK even when
    # xcode-select points at Xcode; an older Xcode linker then rejects that SDK's .tbd
    # files. Pin one developer dir and its own macOS SDK for every child build step.
    if not os.environ.get('DEVELOPER_DIR'):
        os.environ['DEVELOPER_DIR'] = subprocess.check_output(['xcode-select', '-p'], text=True).strip()
    if not os.environ.get('SDKROOT'):
        os.environ['SDKROOT'] = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()

def digest(files, config=''):
    result = hashlib.sha256(config.encode())
    for path in sorted(map(pathlib.Path, files)):
        result.update(str(path.relative_to(ROOT) if path.is_relative_to(ROOT) else path).encode())
        result.update(path.read_bytes())
    return result.hexdigest()

def inputs():
    paths = [ROOT/'App/build.sh', pathlib.Path(__file__).resolve()]
    for folder in ['Sources', 'Resources', 'Drivers', 'tools/bluetooth']:
        paths += [p for p in (ROOT/'App'/folder).rglob('*') if p.is_file()
                  and '__pycache__' not in p.parts and 'node_modules' not in p.parts and p.name != '.DS_Store']
    paths += [*PRORES_INPUTS, PRORES_BUILD, ROOT/'App/tools/tests/ffmpeg_prores_moltenvk.patch']
    return paths

def run(args, **kwargs):
    subprocess.run(list(map(str, args)), check=True, **kwargs)

def output(args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()

def publish(staged, destination):
    if not destination.exists():
        os.rename(staged, destination)
        return
    # Darwin's RENAME_SWAP exchanges directories atomically on the same volume.
    # The previous complete bundle stays at staged until the final cleanup.
    library = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    function = library.renameatx_np
    function.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    function.restype = ctypes.c_int
    if function(-2, os.fsencode(staged), -2, os.fsencode(destination), 2):
        raise OSError(ctypes.get_errno(), 'Atomic bundle exchange failed')

def main():
    pin_toolchain()
    try:
        state = json.loads(STATE.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        state = {}
    if '--check' in sys.argv:
        if not all(path.is_file() for path in PRORES_INPUTS):
            raise SystemExit('Build glassLink with bash App/build.sh before checking it.')
        if state.get('published_inputs') != digest(inputs()):
            raise RuntimeError('Sources changed since the last successful published build')
        run(['codesign', '--verify', '--deep', '--strict', BUILD/'glassLink.app'])
        return
    identity = os.environ.get('GLASSLINK_SIGNING_IDENTITY', '')
    if not identity:
        for line in output(['security', 'find-identity', '-v', '-p', 'codesigning']).splitlines():
            if '"Apple Development:' in line:
                identity = line.split()[1]; break
    if not identity or identity == '-':
        raise SystemExit('Create an Apple Development certificate in Xcode → Settings → Accounts → Manage Certificates, then run this command again.')
    jobs = int(os.environ.get('GLASSLINK_BUILD_JOBS', '2'))
    if not 1 <= jobs <= 16:
        raise RuntimeError('GLASSLINK_BUILD_JOBS must be between 1 and 16')
    if not all(path.is_file() for path in PRORES_INPUTS):
        if not shutil.which('cmake'):
            raise SystemExit('Install CMake before building the Intel ProRes dependencies.')
        run(['bash', PRORES_BUILD])
    fingerprint = digest(inputs())
    profiles = [pathlib.Path(os.environ[name]).resolve() for name in ['GLASSLINK_APP_PROFILE', 'GLASSLINK_CAMERA_PROFILE'] if os.environ.get(name)]
    configuration = json.dumps({'sdk': output(['xcrun', '--show-sdk-path']),
        'swift': output(['xcrun', 'swiftc', '--version']),
        'clang': output(['xcrun', 'clang', '--version']), 'identity': identity,
        'profiles': digest(profiles), 'optimization': 'clang-O3,swift-O,swift5,macOS13,incremental-batch-v1'}, sort_keys=True)
    full_key = digest(inputs(), configuration)
    if state.get('published_key') == full_key and (BUILD/'glassLink.app').exists():
        run(['codesign', '--verify', '--deep', '--strict', BUILD/'glassLink.app'])
        print('Up to date. No compilation or packaging.', flush=True)
        return
    started = time.monotonic()
    stages = state.setdefault('stages', {})
    def remember():
        temporary = STATE.with_suffix('.next.json')
        temporary.write_text(json.dumps(state, indent=2)); os.replace(temporary, STATE)
    def cached(name, files, artifacts, action):
        key = digest(files, configuration)
        artifact_files = []
        for artifact in artifacts:
            artifact_files += list(artifact.rglob('*')) if artifact.is_dir() else [artifact]
        artifact_files = [p for p in artifact_files if p.is_file()]
        previous = stages.get(name, {})
        intact = all(p.exists() for p in artifacts) and artifact_files and previous.get('outputs') == digest(artifact_files)
        if previous.get('inputs') == key and intact:
            print('Reuse '+name, flush=True); return
        print('Build '+name, flush=True); action()
        artifact_files = []
        for artifact in artifacts:
            artifact_files += [p for p in artifact.rglob('*') if p.is_file()] if artifact.is_dir() else [artifact]
        stages[name] = {'inputs': key, 'outputs': digest(artifact_files)}; remember()

    swift = sorted((ROOT/'App/Sources').rglob('*.swift'))
    headers = sorted((ROOT/'App/Sources').glob('*.h'))
    for arch in ['arm64', 'x86_64']:
        directory = BUILD/arch; directory.mkdir(exist_ok=True)
        objects = []
        for source in sorted((ROOT/'App/Sources').glob('*.[mc]')):
            target = directory/(source.stem+'.o'); objects.append(target)
            flags = ['-fobjc-arc', '-Wall', '-Wextra'] if source.suffix == '.m' else ['-std=c11']
            extra_inputs = []
            if source.name == 'ProResDecoder.m' and arch == 'x86_64':
                flags = [*flags, '-I', str(FF_SOURCE), '-I', str(FF_BUILD), '-I', str(GPU_DEPS/'MoltenVK/MoltenVK/include')]
                extra_inputs += GPU_HEADERS

            def compile_native(source=source, target=target, flags=flags):
                temporary = target.with_suffix('.next.o')
                run(['xcrun', 'clang', '-arch', arch, '-mmacosx-version-min=13.0', '-O3', *flags, '-c', source, '-o', temporary])
                os.replace(temporary, target)
            cached(arch+'/'+source.stem, [source, *headers, *extra_inputs], [target], compile_native)
        mapping = directory/'swift-output-map.json'
        entries = {'': {'swift-dependencies': str(directory/'master.swiftdeps')}}
        for source in swift:
            entries[str(source)] = {kind: str(directory/(source.stem+suffix)) for kind,suffix in
                [('object','.swift.o'),('swift-dependencies','.swiftdeps'),('dependencies','.d')]}
        encoded = json.dumps(entries, sort_keys=True, indent=2)
        if not mapping.exists() or mapping.read_text() != encoded:
            mapping.write_text(encoded)
        def compile_swift():
            arguments = ['xcrun','swiftc','-O','-swift-version','5','-target',arch+'-apple-macos13.0',
                '-incremental','-enable-batch-mode','-j',str(jobs),'-emit-dependencies',
                '-module-name','glassLink','-module-cache-path',str(directory/'modules'),
                '-output-file-map',str(mapping),'-import-objc-header',str(ROOT/'App/Sources/Engine.h'),
                *swift,*objects]
            if arch == 'x86_64': arguments += [*GPU_LIBRARIES, '-lz']
            for framework in FRAMEWORKS: arguments += ['-framework',framework]
            temporary = directory/'glasslink.next'
            run([*arguments,'-o',temporary]); os.replace(temporary,directory/'glasslink')
        cached(arch+'/Swift', [*swift,*headers,*objects,*(GPU_LIBRARIES if arch == 'x86_64' else [])], [directory/'glasslink'], compile_swift)

    environment = dict(os.environ, GLASSLINK_SIGNING_IDENTITY=identity)
    cached('audio driver and installer', [*sorted((ROOT/'App/Drivers/Audio').rglob('*.c')), ROOT/'App/Drivers/build-audio.sh'],
        [BUILD/'glassLinkAudio.driver', BUILD/'glassLinkAudio.pkg'],
        lambda: run(['bash','App/Drivers/build-audio.sh'], env=environment))
    bluetooth = BUILD/'bluetooth'
    bluetooth_sources = [p for p in (ROOT/'App/tools/bluetooth').rglob('*') if p.is_file() and '__pycache__' not in p.parts]
    cached('Intel Bluetooth receiver', [*bluetooth_sources, ROOT/'App/Sources/ReceiverVolumeModes.h', ROOT/'App/Sources/ReceiverVolumeModes.m'],
        [bluetooth/'glassLink Bluetooth Prototype.app', bluetooth/'native-a2dp-disable-probe', bluetooth/'sbc/sbc-2.1.tar.xz'],
        lambda: run(['bash', 'App/tools/bluetooth/build.sh'], env=dict(environment, GLASSLINK_BLUETOOTH_ARCH='x86_64')))
    with tempfile.TemporaryDirectory(prefix='.app-stage-', dir=BUILD) as temporary:
        app = pathlib.Path(temporary)/'glassLink.app'
        (app/'Contents/MacOS').mkdir(parents=True); (app/'Contents/Resources').mkdir()
        run(['lipo','-create',BUILD/'arm64/glasslink',BUILD/'x86_64/glasslink','-output',app/'Contents/MacOS/glasslink'])
        for resource in (ROOT/'App/Resources').iterdir():
            if resource.name == 'Info.plist': continue
            destination = app/'Contents/Resources'/resource.name
            if resource.is_dir(): shutil.copytree(resource,destination)
            else: shutil.copy2(resource,destination)
        frameworks = app/'Contents/Frameworks'; frameworks.mkdir()
        shutil.copy2(MOLTENVK, frameworks/'libMoltenVK.dylib')
        run(['codesign','--force','--sign',identity,frameworks/'libMoltenVK.dylib'])
        bluetooth_resources = app/'Contents/Resources/Bluetooth'; bluetooth_resources.mkdir()
        shutil.copytree(bluetooth/'glassLink Bluetooth Prototype.app', bluetooth_resources/'glassLink Bluetooth Prototype.app')
        run(['codesign','--force','--sign',identity,bluetooth_resources/'glassLink Bluetooth Prototype.app'])
        shutil.copy2(bluetooth/'native-a2dp-disable-probe', bluetooth_resources/'native-a2dp-disable-probe')
        run(['codesign','--force','--sign',identity,bluetooth_resources/'native-a2dp-disable-probe'])
        shutil.copy2(ROOT/'App/tools/bluetooth/install-daemon.sh', bluetooth_resources/'install-daemon.sh')
        (bluetooth_resources/'install-daemon.sh').chmod(0o755)
        licenses = app/'Contents/Resources/ThirdParty'; licenses.mkdir()
        shutil.copy2(bluetooth/'sbc/sbc-2.1/COPYING.LIB', licenses/'libsbc-LGPL-2.1.txt')
        shutil.copy2(bluetooth/'sbc/sbc-2.1.tar.xz', licenses/'sbc-2.1.tar.xz')
        shutil.copy2(FF_SOURCE/'COPYING.LGPLv2.1',licenses/'FFmpeg-LGPL-2.1.txt')
        molten_license = GPU_DEPS/'MoltenVK/LICENSE'
        if molten_license.exists(): shutil.copy2(molten_license,licenses/'MoltenVK.txt')
        shutil.copy2(ROOT/'App/Resources/Info.plist',app/'Contents/Info.plist')
        shutil.copy2(BUILD/'glassLinkAudio.pkg',app/'Contents/Resources/glassLinkAudio.pkg')
        run(['codesign','--force','--sign',identity,'--identifier','dev.kfpv.glasslink.app',app])
        environment['GLASSLINK_APP_BUNDLE'] = str(app)
        cached('camera extension', [*sorted((ROOT/'App/Drivers/Camera').rglob('*.m')), ROOT/'App/Drivers/build-camera.sh', *profiles],
            [BUILD/'dev.kfpv.glasslink.camera.extension.systemextension',BUILD/'app.entitlements'],
            lambda: run(['bash','App/Drivers/build-camera.sh'],env=environment))
        extensions = app/'Contents/Library/SystemExtensions'; extensions.mkdir(parents=True,exist_ok=True)
        run(['ditto',BUILD/'dev.kfpv.glasslink.camera.extension.systemextension',extensions/'dev.kfpv.glasslink.camera.extension.systemextension'])
        arguments = ['codesign','--force','--sign',identity,'--identifier','dev.kfpv.glasslink.app']
        if os.environ.get('GLASSLINK_APP_PROFILE'):
            shutil.copy2(os.environ['GLASSLINK_APP_PROFILE'],app/'Contents/embedded.provisionprofile')
            arguments += ['--entitlements',BUILD/'app.entitlements']
        run([*arguments,app]); run(['codesign','--verify','--deep','--strict',app])
        if digest(inputs()) != fingerprint:
            raise RuntimeError('Sources changed during the build. Previous published app retained.')
        publish(app,BUILD/'glassLink.app')
    state['published_key'] = full_key; state['published_inputs'] = fingerprint
    state['elapsed_seconds'] = round(time.monotonic()-started,3); remember()
    print(f'Published verified universal app in {state["elapsed_seconds"]:.2f}s',flush=True)

if __name__ == '__main__':
    with (BUILD/'incremental-build.lock').open('w') as lock:
        try: fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError: raise SystemExit('Another build is running')
        main()
