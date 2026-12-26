import argparse
import base64
import hashlib
import os
import platform
import shutil
import struct
import subprocess
import sys
import time
import urllib.request
import zipfile
from pathlib import Path

from app_build import app

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--abi', action='append', choices=['arm64-v8a', 'armeabi-v7a', 'x86_64'])
options = parser.parse_args()
env = os.environ.copy()
if platform.system() == 'Darwin':
    env['LANG'] = 'en_US.UTF-8'
    env['LC_ALL'] = 'en_US.UTF-8'
env.setdefault('GOPROXY', 'https://goproxy.cn,direct')
env.setdefault('GOSUMDB', 'off')
flutter = shutil.which('flutter')
if not flutter:
    raise SystemExit('请先将 Flutter SDK 的 bin 目录加入 PATH。')
abi_args = [item for abi in options.abi or [] for item in ['--abi', abi]]
subprocess.run([sys.executable, str(root / 'scripts' / 'build_native.py'), '--platform', 'android', *abi_args],
               cwd=root, env=env, check=True)

# Chaquopy 预编译 CPython 3.11.17（PY 源运行时，见
# native/core/module_py_runtime_android.go 与 docs/py-source.md）：
# BeeWare Python-Android-support 已停在 3.10，Chaquopy 是现行
# 维护的预编译来源；3.12+ 无 armeabi-v7a，三 ABI 统一 3.11.17-0。
# CI 现下载，仓库不带大文件。更新版本时同步改版本号、sha256 与
# Go 侧 pyAndroidSupportVersion。
PYTHON_SUPPORT_VERSION = '3.11.17-0'
# Maven Central 对 CI 出口 IP 会 429 限流（1.1.0 首编挂在这里），
# 多镜像轮换 + 退避重试，sha256 校验兜底，任一镜像下到即止。
PYTHON_SUPPORT_BASES = [
    base + 'com/chaquo/python/target/' + PYTHON_SUPPORT_VERSION + '/'
    for base in (
        'https://repo1.maven.org/maven2/',
        'https://maven-central.storage-download.googleapis.com/maven2/',
        'https://repo.maven.apache.org/maven2/',
        'https://maven.aliyun.com/repository/public/',
    )
]
PYTHON_SUPPORT_SHA256 = {
    'arm64-v8a': '399b58d04898f2c7d5f0044e141bdf3818552e538e5f36d06d7fe0bebc298582',
    'armeabi-v7a': '7516b90fcb8a5a2df70e5f9899aab7e63fa43efa0455c3ba7b846ae54d70ee2c',
    'x86_64': 'a479a9c74ca9e900f30b6089ffd23a10d74fe7a9f427d967bceddf8f3fe206f1',
    'stdlib': '860d5684cfb30cb4b7ff71dd3ba3f9b352e7a91a7329552e1be7ca87a4ae4cf5',
}
# 解释器本体 + OpenSSL/SQLite 依赖；libpython3.so 与 *_chaquopy.so
# 是 Chaquopy Java 桥用的垫片，本项目 dlopen libpython3.11.so 直调，
# 不需要。
PYTHON_JNI_LIBS = [
    'libpython3.11.so',
    'libssl_python.so',
    'libcrypto_python.so',
    'libsqlite3_python.so',
]
# lib-dynload 里不打包的测试/示例扩展（与 iOS 精简口径一致）。
PYTHON_DYNLOAD_EXCLUDE = ('_xxtestfuzz.', 'xxlimited', 'ossaudiodev.')
# 扩展模块进 jniLibs 时必须加 lib 前缀：Android 安装器只解压
# lib/<abi>/lib<name>.so 形态的条目到 nativeLibraryDir
# （NativeLibraryHelper 的 LIB_PREFIX 校验），_ssl.cpython-311.so
# 这种原名留在 APK 里不落盘，Python import ssl/zlib 等扩展
# 全部失败，引导在 import ssl 处报错（1.0.9 真机「Python
# 引导失败」根因）。运行时 Go 侧在标准库 lib-dynload 里建
# 去前缀的符号链接指向 nativeLibraryDir 的 lib 前缀文件。
PYTHON_DYNLOAD_REQUIRED = [
    'lib_ssl.cpython-311.so',
    'lib_hashlib.cpython-311.so',
    'lib_socket.cpython-311.so',
    'lib_sqlite3.cpython-311.so',
    'lib_ctypes.cpython-311.so',
    'libzlib.cpython-311.so',
    'libunicodedata.cpython-311.so',
]
# 标准库精简（与 iOS 一致）：测试/IDE/GUI 相关不进包。
PYTHON_STDLIB_EXCLUDE = (
    'test/', 'idlelib/', 'tkinter/', 'ensurepip/', 'unittest/',
    'pydoc_data/', 'lib2to3/', 'turtledemo/', '__phello__/',
)
PYTHON_NOTICE = """\
本应用内嵌 CPython 3.11.17（PY 源运行时），预编译包来自
Chaquopy target 3.11.17-0（Maven Central com.chaquo.python:target）。
CPython 依 Python Software Foundation License 分发；
Chaquopy 依 MIT License 分发；OpenSSL 依 Apache License 2.0；
SQLite 为公有领域。完整许可文本见各项目官方仓库。
"""


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def _download_support(classifier):
    cache = root / 'native' / 'build' / 'python-android-support'
    cache.mkdir(parents=True, exist_ok=True)
    name = f'target-{PYTHON_SUPPORT_VERSION}-{classifier}.zip'
    target = cache / name
    expected = PYTHON_SUPPORT_SHA256[classifier]
    if target.is_file() and _sha256(target) == expected:
        return target
    last_error = None
    for attempt, base in enumerate(PYTHON_SUPPORT_BASES * 2):
        url = base + name
        try:
            request = urllib.request.Request(
                url, headers={'User-Agent': 'yingguo-ci/1.0'})
            with urllib.request.urlopen(request, timeout=120) as response, \
                    open(target, 'wb') as handle:
                shutil.copyfileobj(response, handle)
            if _sha256(target) == expected:
                return target
            last_error = 'sha256 不符'
        except Exception as error:  # 429/网络抖动换镜像退避重试
            last_error = error
        print(f'Python 支持包下载重试 {attempt + 1}：{url}（{last_error}）')
        time.sleep(min(5 * (attempt + 1), 30))
    raise SystemExit(f'Python 支持包下载失败：{name}（{last_error}）')



def _check_page_alignment(data, name):
    """64 位 .so 的 PT_LOAD 对齐须 >= 16KB（16KB page 设备）。"""
    if data[:4] != b'\x7fELF' or data[4] != 2:  # 非 ELF64 跳过
        return
    endian = '<' if data[5] == 1 else '>'
    phoff = struct.unpack_from(endian + 'Q', data, 0x20)[0]
    phentsize, phnum = struct.unpack_from(endian + 'HH', data, 0x36)
    for index in range(phnum):
        offset = phoff + index * phentsize
        p_type = struct.unpack_from(endian + 'I', data, offset)[0]
        if p_type != 1:  # PT_LOAD
            continue
        p_align = struct.unpack_from(endian + 'Q', data, offset + 0x30)[0]
        if p_align < 16384:
            raise SystemExit(
                f'Python 原生库未做 16KB 对齐：{name}（align={p_align}）')


def embed_python_runtime(abis):
    """把 Chaquopy CPython 3.11 嵌入 APK 源树（PY 源运行时）。

    jniLibs/<abi>/ 放 libpython + 依赖 + lib-dynload 扩展模块
    （扩展模块加 lib 前缀，legacy packaging 安装时解压到
    nativeLibraryDir，运行时经标准库 lib-dynload 符号链接导入）；
    assets/python/stdlib.zip 放
    精简标准库，首个 PY 调用时由 Go 核心解压到数据目录。
    生成物已 gitignore，仓库不带大文件。
    """
    sizes = {}
    for abi in abis:
        total = 0
        archive = zipfile.ZipFile(_download_support(abi))
        destination = root / 'android' / 'app' / 'src' / 'main' / 'jniLibs' / abi
        destination.mkdir(parents=True, exist_ok=True)
        # 清掉上一轮的 Python 库，避免版本残留混装（核心库不动）。
        for stale in destination.glob('*.so'):
            if stale.name.startswith(('libpython', 'libssl_python',
                                       'libcrypto_python',
                                       'libsqlite3_python')) or \
                    '.cpython-311.so' in stale.name:
                stale.unlink()
        written = []
        for library in PYTHON_JNI_LIBS:
            entry = f'jniLibs/{abi}/{library}'
            if entry not in archive.namelist():
                raise SystemExit('Python 支持包缺少原生库：' + entry)
            data = archive.read(entry)
            _check_page_alignment(data, entry)
            (destination / library).write_bytes(data)
            written.append(library)
            total += len(data)
        dynload_prefix = f'lib-dynload/{abi}/'
        for entry in sorted(archive.namelist()):
            if not entry.startswith(dynload_prefix) or entry.endswith('/'):
                continue
            name = entry[len(dynload_prefix):]
            if name.startswith(PYTHON_DYNLOAD_EXCLUDE):
                continue
            data = archive.read(entry)
            _check_page_alignment(data, entry)
            # lib 前缀，理由见 PYTHON_DYNLOAD_REQUIRED 上注释。
            packaged = name if name.startswith('lib') else 'lib' + name
            (destination / packaged).write_bytes(data)
            written.append(packaged)
            total += len(data)
        missing = [name for name in PYTHON_DYNLOAD_REQUIRED
                   if name not in written]
        if missing:
            raise SystemExit(
                f'Python 支持包（{abi}）缺少扩展模块：' + ', '.join(missing))
        sizes[abi] = total
        print(f'已嵌入 Python 3.11 原生库（{abi}，{len(written)} 个 .so，'
              f'{total / 1e6:.1f}MB）')

    stdlib = zipfile.ZipFile(_download_support('stdlib'))
    assets = root / 'android' / 'app' / 'src' / 'main' / 'assets' / 'python'
    assets.mkdir(parents=True, exist_ok=True)
    target = assets / 'stdlib.zip'
    kept = 0
    with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED) as output:
        for entry in sorted(stdlib.namelist()):
            if entry.endswith('/') or entry.startswith(PYTHON_STDLIB_EXCLUDE) \
                    or '__pycache__/' in entry:
                continue
            info = zipfile.ZipInfo(entry, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o600 << 16
            output.writestr(info, stdlib.read(entry))
            kept += 1
    if 'os.py' not in zipfile.ZipFile(target).namelist():
        raise SystemExit('Python 标准库打包缺少 os.py。')
    (assets / 'NOTICE.txt').write_text(PYTHON_NOTICE, encoding='utf-8')
    print(f'已嵌入 Python 标准库（{kept} 个文件，'
          f'{target.stat().st_size / 1e6:.1f}MB）；每 ABI APK 增量约 '
          + '、'.join(f'{abi} {(size + target.stat().st_size) / 1e6:.1f}MB'
                      for abi, size in sizes.items())
          + '（.so 未压缩口径，split-per-abi 分包不叠加）')


embed_python_runtime(options.abi or ['arm64-v8a', 'armeabi-v7a', 'x86_64'])

# 固定 debug 签名：无正式签名 Secrets（环境变量）且无本机
# android/key.properties 时，用仓库内公开的固定 debug 密钥签名，
# 避免每轮 CI 随机生成 debug keystore 导致 APK 无法覆盖安装。
# 有正式 Secrets / key.properties 时不覆盖（gradle 优先读
# key.properties，其次读下列环境变量）。此密钥仅供自用侧载，
# 任何人可取得，不得用于正式发布；旧版签名不同需卸载一次，
# 之后同密钥构建可直接覆盖安装。解码产物 *.p12 已 gitignore。
if not env.get('ANDROID_KEYSTORE_PATH') and not (
        root / 'android' / 'key.properties').exists():
    debug_keystore = root / 'android' / 'yingguo-debug.p12'
    debug_keystore.write_bytes(base64.b64decode(
        (root / 'android' / 'yingguo-debug.p12.b64').read_text(
            encoding='ascii')))
    env.update({
        'ANDROID_KEYSTORE_PATH': str(debug_keystore),
        'ANDROID_KEYSTORE_PASSWORD': 'yingguo-debug',
        'ANDROID_KEY_ALIAS': 'yingguo',
        'ANDROID_KEY_PASSWORD': 'yingguo-debug',
    })
    print('未配置正式签名，使用仓库固定 debug 密钥签名'
          '（旧版签名不同需卸载一次，之后可覆盖安装）。')

subprocess.run([flutter, 'pub', 'get'], cwd=root, env=env, check=True)
build_args = [flutter, 'build', 'apk', '--release', '--split-per-abi', '--no-pub', *app.flutter_arguments]
if options.abi:
    targets = {'arm64-v8a': 'android-arm64', 'armeabi-v7a': 'android-arm', 'x86_64': 'android-x64'}
    build_args += ['--target-platform', ','.join(targets[abi] for abi in options.abi)]
subprocess.run(build_args, cwd=root, env=env, check=True)
subprocess.run([sys.executable, str(root / 'scripts' / 'package_release.py'), '--platform', 'android', *abi_args],
               cwd=root, env=env, check=True)
