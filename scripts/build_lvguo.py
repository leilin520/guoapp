"""构建内置红果的 lvguo-core 静态库（GPL-3.0）。

源码与补丁来自 oilycn/Gnoix-HongGuoPlugin 的 Vendor/lvguo
（固定提交 b6a23b0 的上游 tarball + 0001..0005 补丁，
sha256 校验），与映果插件版同一套。CI 里拉取构建，
产物放 native/build/lvguo/<rust-target>/liblvguo_core.a，
Go 核心以 -tags lvguo 静态链接（见 build_native.py /
build_ios.py）。对应源码义务见 docs/hongguo.md。
"""
import hashlib
import os
import stat
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / 'native' / 'build' / 'lvguo'
VENDOR = WORK / 'vendor'
SOURCE = WORK / 'src'
REPO = 'https://github.com/oilycn/Gnoix-HongGuoPlugin.git'


def _remove_tree(path):
    # Windows 上 git pack 文件带只读属性，直接 rmtree 报
    # WinError 5，红果会降级 stub；删除前清只读重试。
    def onexc(func, target, _error):
        os.chmod(target, stat.S_IWRITE)
        func(target)
    shutil.rmtree(path, onexc=onexc)


def run(arguments, **kwargs):
    print('+', ' '.join(str(a) for a in arguments), flush=True)
    subprocess.run(arguments, check=True, **kwargs)


def ensure_vendor():
    if (VENDOR / 'upstream' / 'lvguo-core-b6a23b0.tar.gz').is_file():
        return
    clone = WORK / 'hongguo-plugin'
    if clone.exists():
        _remove_tree(clone)
    WORK.mkdir(parents=True, exist_ok=True)
    run(['git', 'clone', '--depth', '1', REPO, str(clone)])
    if VENDOR.exists():
        _remove_tree(VENDOR)
    shutil.copytree(clone / 'Vendor' / 'lvguo', VENDOR)
    _remove_tree(clone)


def ensure_source():
    ensure_vendor()
    tarball = VENDOR / 'upstream' / 'lvguo-core-b6a23b0.tar.gz'
    sums = (VENDOR / 'SHA256SUMS').read_text(encoding='utf-8')
    expected = sums.split()[0].strip().lower()
    digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
    if digest != expected:
        raise SystemExit('lvguo-core 源码包 sha256 校验不符，已终止。')
    stamp = SOURCE / '.yingguo-prepared'
    if stamp.is_file() and stamp.read_text(encoding='utf-8') == digest:
        return
    if SOURCE.exists():
        _remove_tree(SOURCE)
    SOURCE.mkdir(parents=True)
    with tarfile.open(tarball) as archive:
        for member in archive.getmembers():
            parts = Path(member.name).parts
            if len(parts) < 2:
                continue
            member.name = str(Path(*parts[1:]))
            if member.name.startswith('..'):
                raise SystemExit('lvguo-core 源码包包含越界路径：' + member.name)
            archive.extract(member, SOURCE)
    patch_tool = shutil.which('patch')
    if patch_tool is None and sys.platform.startswith('win'):
        # GitHub Windows runner 的 PATH 里没有 patch，Git for
        # Windows 自带一份在 usr\bin 下。
        for candidate in (r'C:\Program Files\Git\usr\bin\patch.exe',
                          r'C:\Program Files (x86)\Git\usr\bin\patch.exe'):
            if Path(candidate).is_file():
                patch_tool = candidate
                break
    if patch_tool is None:
        raise SystemExit('找不到 patch 命令，无法应用 lvguo-core 补丁。')
    for patch in sorted(VENDOR.glob('0*.patch')):
        print('应用补丁', patch.name, flush=True)
        with patch.open('rb') as handle:
            subprocess.run([patch_tool, '-p1', '--batch', '--forward'],
                           cwd=SOURCE, stdin=handle, check=True)
    cargo_toml = SOURCE / 'core' / 'Cargo.toml'
    text = cargo_toml.read_text(encoding='utf-8')
    if 'staticlib' not in text:
        old = 'crate-type = ["cdylib", "rlib"]'
        if old not in text:
            raise SystemExit('未找到预期的 crate-type 配置，请检查上游 Cargo.toml')
        cargo_toml.write_text(
            text.replace(old, 'crate-type = ["cdylib", "rlib", "staticlib"]', 1),
            encoding='utf-8')
    stamp.write_text(digest, encoding='utf-8')


def ensure_rust(target):
    env_path = os.environ.get('PATH', '')
    cargo_home = Path.home() / '.cargo' / 'bin'
    if shutil.which('cargo') is None and (cargo_home / 'cargo').exists():
        os.environ['PATH'] = str(cargo_home) + os.pathsep + env_path
    if shutil.which('cargo') is None:
        if sys.platform.startswith('win'):
            raise SystemExit('找不到 cargo：Windows 构建需要预装 Rust'
                             '（GitHub windows runner 自带 rustup）。')
        print('安装 Rust', flush=True)
        subprocess.run(
            'curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal',
            shell=True, check=True)
        os.environ['PATH'] = str(cargo_home) + os.pathsep + os.environ.get('PATH', '')
    if shutil.which('rustup'):
        run(['rustup', 'target', 'add', target])


def build(target, extra_env=None):
    """编译单个 Rust target，返回静态库路径。"""
    ensure_source()
    ensure_rust(target)
    environment = os.environ.copy()
    if extra_env:
        environment.update(extra_env)
    run(['cargo', 'build', '-p', 'lvguo-core', '--release', '--target', target],
        cwd=SOURCE, env=environment)
    library = SOURCE / 'target' / target / 'release' / 'liblvguo_core.a'
    if not library.is_file():
        raise SystemExit('lvguo-core 静态库未生成：' + str(library))
    output = WORK / target / 'liblvguo_core.a'
    output.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(library, output)
    print('lvguo-core:', output, flush=True)
    return output


ANDROID_TARGETS = {
    'arm64-v8a': ('aarch64-linux-android', 'aarch64-linux-android24-clang'),
    'armeabi-v7a': ('armv7-linux-androideabi', 'armv7a-linux-androideabi24-clang'),
    'x86_64': ('x86_64-linux-android', 'x86_64-linux-android24-clang'),
}


def build_android(abi, compilers):
    target, clang_name = ANDROID_TARGETS[abi]
    clang = compilers / clang_name
    if sys.platform.startswith('win'):
        clang = compilers / (clang_name + '.cmd')
    if not clang.exists():
        raise SystemExit('缺少 Android NDK 编译器：' + str(clang))
    key = target.upper().replace('-', '_')
    env = {
        f'CARGO_TARGET_{key}_LINKER': str(clang),
        f'CC_{target.replace("-", "_")}': str(clang),
        f'AR_{target.replace("-", "_")}': str(compilers / 'llvm-ar'),
    }
    return build(target, env)


def build_ios():
    os.environ.setdefault('IPHONEOS_DEPLOYMENT_TARGET', '15.5')
    return build('aarch64-apple-ios')


MACOS_TARGETS = {
    'arm64': 'aarch64-apple-darwin',
    'x86_64': 'x86_64-apple-darwin',
}


def build_macos(arch):
    """macOS 单架构 lvguo-core（DMG 分架构打包用，见
    build_native.py 的 darwin 分支：双切片分别链接后 lipo
    成 universal 核心，再由 package_release.py thinning）。"""
    if arch not in MACOS_TARGETS:
        raise SystemExit('不支持的 macOS 架构：' + arch)
    os.environ.setdefault('MACOSX_DEPLOYMENT_TARGET', '12.0')
    return build(MACOS_TARGETS[arch])


LINUX_TARGETS = {
    'x86_64': 'x86_64-unknown-linux-gnu',
    'aarch64': 'aarch64-unknown-linux-gnu',
}


def build_linux(arch):
    """Linux lvguo-core（AppImage 用，见 build_native.py 的
    linux 分支）。在同架构 Linux 上原生编译，链接器用系统
    gcc；reqwest 走 rustls，不依赖系统 OpenSSL。"""
    if arch not in LINUX_TARGETS:
        raise SystemExit('不支持的 Linux 架构：' + arch)
    return build(LINUX_TARGETS[arch])


def build_windows():
    """Windows lvguo-core（安装包/便携 zip 用，见
    build_native.py 的 windows 分支）。用 gnu target 与 Go
    核心的 MinGW 链接器同套 ABI；msvc target 的静态库
    MinGW 链不进去。链接器指向 MinGW gcc（runner 上叫
    gcc.exe，本地装了 MinGW-w64 时叫 x86_64-w64-mingw32-gcc）。"""
    compiler = (shutil.which('x86_64-w64-mingw32-gcc')
                or shutil.which('gcc'))
    if not compiler:
        raise SystemExit('找不到 MinGW gcc，无法编译 Windows lvguo-core。')
    target = 'x86_64-pc-windows-gnu'
    key = target.upper().replace('-', '_')
    env = {
        f'CARGO_TARGET_{key}_LINKER': compiler,
        f'CC_{target.replace("-", "_")}': compiler,
    }
    return build(target, env)


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description='构建 lvguo-core 静态库')
    parser.add_argument('--platform',
                        choices=['android', 'ios', 'macos', 'linux', 'windows'],
                        required=True)
    parser.add_argument('--abi', action='append', default=[])
    parser.add_argument('--arch', action='append', default=[],
                        choices=list(MACOS_TARGETS) + list(LINUX_TARGETS))
    options = parser.parse_args()
    if options.platform == 'ios':
        build_ios()
    elif options.platform == 'macos':
        for arch in options.arch or list(MACOS_TARGETS):
            build_macos(arch)
    elif options.platform == 'windows':
        build_windows()
    elif options.platform == 'linux':
        for arch in options.arch or ['x86_64']:
            build_linux(arch)
    else:
        sdk = os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT')
        if not sdk:
            raise SystemExit('请设置 ANDROID_HOME 为 Android SDK 目录。')
        ndk = Path(os.environ.get('ANDROID_NDK_HOME', Path(sdk) / 'ndk' / '28.2.13676358'))
        host = {'Darwin': 'darwin-x86_64', 'Linux': 'linux-x86_64',
                'Windows': 'windows-x86_64'}[__import__('platform').system()]
        compilers = ndk / 'toolchains' / 'llvm' / 'prebuilt' / host / 'bin'
        for abi in options.abi or list(ANDROID_TARGETS):
            build_android(abi, compilers)
