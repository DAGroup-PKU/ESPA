"""Provision the native Windows ARM64 runtime used by the public ESPA launcher."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import runpy
from pathlib import Path, PurePosixPath
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse
import urllib.request
import zipfile

_downloads = runpy.run_path(str(Path(__file__).with_name('engine_dependencies.py')))


def digest(path, algorithm):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, algorithm).hexdigest()


def fetch(cache, item):
    algorithm = item.get('algorithm', 'sha256')
    expected = item.get('digest') or item['sha256']
    name = item['filename']
    if Path(name).name != name or ':' in name or algorithm not in ('sha256', 'sha512'):
        raise ValueError('Invalid dependency descriptor')
    parts = urllib.parse.urlsplit(item['url'])
    if parts.scheme != 'https' or parts.hostname not in {
        'files.pythonhosted.org', 'pypi.nvidia.com', 'developer.download.nvidia.com',
        'download.visualstudio.microsoft.com', 'api.nuget.org', 'registry.npmjs.org', 'nodejs.org', 'huggingface.co',
    }:
        raise ValueError('Unexpected dependency origin')
    target = cache / expected / name
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.is_file() and digest(target, algorithm) == expected:
        return target
    print('Downloading', name, flush=True)
    with tempfile.TemporaryDirectory(dir=cache) as temporary:
        partial = Path(temporary) / name
        if item.get('name') == 'torch' and algorithm == 'sha256':
            # The ARM64 PyTorch wheel exceeds 1.7 GiB. Some NVIDIA mirrors limit individual connections.
            try:
                complete = _downloads['ranged_file'](item['url'], partial, expected)
            except (OSError, ValueError):
                complete = False
            if complete:
                os.replace(partial, target)
                return target
        subprocess.run(['curl.exe', '--fail', '--silent', '--show-error', '--location', '--retry', '4',
                        '--retry-all-errors', '--connect-timeout', '30', '--output', str(partial), item['url']], check=True)
        if digest(partial, algorithm) != expected:
            if algorithm != 'sha256' or partial.stat().st_size == 0:
                raise ValueError('Dependency checksum mismatch for ' + name)
            if not _downloads['ranged_file'](item['url'], partial, expected):
                raise ValueError('Dependency checksum mismatch for ' + name)
        os.replace(partial, target)
    return target


def member_target(root, name, strip, prefix):
    if not name.startswith(strip) or not name.startswith(prefix):
        return None
    relative = PurePosixPath(name[len(strip):])
    if relative.is_absolute() or '..' in relative.parts or '\\' in name or ':' in name:
        raise ValueError('Unexpected dependency archive path')
    return root.joinpath(*relative.parts)


def unpack(archive, root, item):
    if archive.suffix == '.tgz':
        with tarfile.open(archive, 'r:gz') as bundle:
            for entry in bundle:
                if entry.isdir():
                    continue
                target = member_target(root, entry.name, item['strip'], item['prefix'])
                if target is None:
                    continue
                if not entry.isfile():
                    raise ValueError('Unexpected dependency archive member')
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.extractfile(entry) as src, target.open('wb') as dst:
                    shutil.copyfileobj(src, dst)
    else:
        with zipfile.ZipFile(archive) as bundle:
            for entry in bundle.infolist():
                if entry.is_dir():
                    continue
                target = member_target(root, entry.filename, item['strip'], item['prefix'])
                if target is not None:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with bundle.open(entry) as src, target.open('wb') as dst:
                        shutil.copyfileobj(src, dst)


def prepare_sdk(sdk):
    version=max((sdk/'Include').iterdir()).name
    for family in ('um','ucrt'):
        destination=sdk/'Lib'/version/family/'arm64'
        destination.mkdir(exist_ok=True,parents=True)
        for library in (sdk/family/'arm64').glob('*.lib'):
            target=destination/library.name
            if not target.exists():
                try:
                    os.link(library,target)
                except OSError:
                    shutil.copyfile(library,target)


def environment(root):
    vc = max((root / 'msvc/VC/Tools/MSVC').iterdir()); sdk = root / 'winsdk'
    inc = max((sdk / 'Include').iterdir()); lib = sdk / 'Lib' / inc.name; cuda = root / 'cuda'
    env = os.environ.copy()
    env.update(CUDA_HOME=str(cuda), CUDA_PATH=str(cuda), VCToolsInstallDir=str(vc) + '\\',
               VCINSTALLDIR=str(root / 'msvc/VC')+'\\', VSINSTALLDIR=str(root/'msvc')+'\\',
               VCToolsVersion=vc.name, WindowsSdkDir=str(sdk)+'\\', WindowsSDKVersion=inc.name+'\\',
               UCRTVersion=inc.name, UniversalCRTSdkDir=str(sdk)+'\\', VSCMD_VER='17.14.37906',
               VSCMD_ARG_HOST_ARCH='arm64', VSCMD_ARG_TGT_ARCH='arm64', Platform='ARM64',
               DISTUTILS_USE_SDK='1', MSSdk='1', CC='cl.exe', CXX='cl.exe', NVCC_PREPEND_FLAGS='--use-local-env',
               CMAKE_BUILD_PARALLEL_LEVEL='1', MAX_JOBS='1', CMAKE_ARGS='-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL')
    env['PATH'] = os.pathsep.join(map(str,[vc/'bin/Hostarm64/arm64',sdk/'bin'/inc.name/'arm64',cuda/'bin',cuda/'nvvm/bin',env.get('PATH','')]))
    env['INCLUDE'] = os.pathsep.join(map(str,[vc/'include',*(inc/k for k in ('ucrt','shared','um','winrt','cppwinrt')),cuda/'include']))
    env['LIB'] = os.pathsep.join(map(str,[vc/'lib/arm64',lib/'ucrt/arm64',lib/'um/arm64',sdk/'ucrt/arm64',sdk/'um/arm64',cuda/'lib/arm64']))
    return env


def restore(home, *, filesystem_path=Path):
    home = Path(home)
    raw = (home/'spark-dependencies.json').read_bytes()
    lock = json.loads(raw); stamp = hashlib.sha256(raw).hexdigest()
    base = Path(os.environ.get('OPENESPA_SPARK_HOME') or Path(os.environ['LOCALAPPDATA'])/'OpenESPA/Spark')
    cache = filesystem_path(Path(os.environ.get('OPENESPA_DOWNLOAD_CACHE') or base/'downloads'))
    shared = base/'runtime'/stamp[:16]; tools = shared/'tools'; uv = base/'uv/uv.exe'
    venv = home/'python'; python = venv/'Scripts/python.exe'
    with _downloads['exclusive'](base/'.provision.lock'):
        done = shared/'tools.complete'
        if not done.is_file():
            archives=lock['archives']
            with ThreadPoolExecutor(4) as pool:
                paths=list(pool.map(lambda a: fetch(cache,a),archives))
            for item, archive in zip(archives,paths):
                unpack(archive,filesystem_path(tools/item['kind']),item)
            done.touch()
        sdk_ready=shared/'sdk-layout.complete'
        if not sdk_ready.is_file():
            prepare_sdk(filesystem_path(tools/'winsdk'))
            sdk_ready.touch()
        env=environment(tools)
        env['UV_CACHE_DIR']=str(base/'uv-cache');env['UV_PYTHON_INSTALL_DIR']=str(base/'interpreters')
        for variable in ('PYTHONPATH','PYTHONHOME','VIRTUAL_ENV','LUMI_SOURCE_ROOT'):
            env.pop(variable,None)
        receipt=home/('.spark-complete-'+stamp)
        pth=venv/'Lib/site-packages/openespa-spark.pth'
        loader='../../../modules\nimport _spark_loader; _spark_loader.install()\n'
        if not receipt.is_file() or not python.is_file():
            if not python.is_file():
                subprocess.run([uv,'--no-config','venv','--python',sys.executable,venv],env=env,check=True)
            with ThreadPoolExecutor(5) as pool:
                pkgs=list(pool.map(lambda p: fetch(cache,p),lock['packages']))
            cmd=[uv,'--no-config','pip','install','--python',python,'--no-deps']
            env['PATH']=str(venv/'Scripts')+os.pathsep+env['PATH']
            subprocess.run([*cmd,*(p for p in pkgs if p.suffix=='.whl')],env=env,check=True)
            for p in pkgs:
                if p.suffix!='.whl':
                    subprocess.run([*cmd,'--index-url','https://pypi.org/simple',p],env=env,check=True)
            for ref in json.loads((home/'reference-dependencies.json').read_text(encoding='utf-8')):
                target=member_target(home,ref['path'],'','resources/descriptions/')
                if target is None:raise ValueError('Invalid model reference path')
                archive=fetch(cache,dict(ref,filename=target.name))
                target.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(archive,target)
            pth.write_text(loader,encoding='utf-8')
            subprocess.run([python,'-I','-B','-c','import torch, freetoken, _spark_entry; assert torch.cuda.is_available()'],env=env,check=True)
            receipt.touch()
        elif not pth.is_file() or pth.read_text(encoding='utf-8')!=loader:
            pth.write_text(loader,encoding='utf-8')
    env.setdefault('TRITON_STORE_BINARY_ONLY','1')
    env.setdefault('LUMI_COMPANION_DATA',str(Path(os.environ['LOCALAPPDATA'])/'OpenESPA/companion'))
    env.setdefault('PYTHONNOUSERSITE','1')
    if 'LUMI_API_RELAY_PORT' not in env:
        with socket.socket() as listener:
            listener.bind(('127.0.0.1',0))
            env['LUMI_API_RELAY_PORT']=str(listener.getsockname()[1])
    env.update(OPENESPA_ENGINE_PYTHON=str(python),LUMI_PA_PYTHON=str(python),LUMI_ENGINE_PYTHON=str(python),
               DAPA_NATIVE_PLAYWRIGHT_ENTRY=str(tools/'playwright/index.mjs'),FREETOKEN_DISABLE_JIT='1')
    return env, tools/'node/node.exe'
