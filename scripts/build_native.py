import argparse
import os
import platform
import shutil
import subprocess
from pathlib import Path

from app_build import app, prepare_bundled_modules
from build_lvguo import build_android as build_lvguo_android
from build_lvguo import build_linux as build_lvguo_linux
from build_lvguo import build_macos as build_lvguo_macos
from build_lvguo import build_windows as build_lvguo_windows

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--platform', choices=['android', 'windows', 'darwin', 'linux'], required=True)
parser.add_argument('--abi', action='append', choices=['arm64-v8a', 'armeabi-v7a', 'x86_64'])
parser.add_argument('--bundle', action='append', default=[], help='内置模块目录，可多次指定；也可用逗号分隔写在环境变量 BUNDLED_MODULES 里')
options = parser.parse_args()
prepare_bundled_modules(options.bundle)

environment = os.environ.copy()
environment.setdefault('GOPROXY', 'https://goproxy.cn,direct')
environment.setdefault('GOSUMDB', 'off')
environment['CGO_ENABLED'] = '1'
go = shutil.which('go')
if not go:
    raise SystemExit('请先安装 Go 1.24.1 或更新版本。')
bootstrap_env = environment.copy()
bootstrap_env['GOSUMDB'] = os.environ.get('GOSUMDB', 'sum.golang.org')
if bootstrap_env['GOSUMDB'] == 'off':
    bootstrap_env['GOSUMDB'] = 'sum.golang.org'
toolchain_root = subprocess.check_output([go, 'env', 'GOROOT'], cwd=root / 'native',
    env=bootstrap_env, text=True).strip()
go = str(Path(toolchain_root) / 'bin' / ('go.exe' if platform.system() == 'Windows' else 'go'))

def build(goos, architecture, compiler, output, extra=None, tags=None):
    output.parent.mkdir(parents=True, exist_ok=True)
    build_env = environment.copy()
    build_env.update(GOOS=goos, GOARCH=architecture, CC=str(compiler))
    if extra:
        build_env.update(extra)
    print('Building ' + str(output.relative_to(root)), flush=True)
    tag_args = ['-tags', tags] if tags else []
    subprocess.run([go, 'build', '-trimpath', '-buildvcs=false', '-buildmode=c-shared',
                    *tag_args, *app.go_arguments, '-o', str(output), './bridge'],
                   cwd=root / 'native', env=build_env, check=True)

if options.platform == 'android':
    sdk = os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT')
    if not sdk:
        raise SystemExit('请设置 ANDROID_HOME 为 Android SDK 目录。')
    ndk = Path(os.environ.get('ANDROID_NDK_HOME', Path(sdk) / 'ndk' / '28.2.13676358'))
    host = {'Darwin': 'darwin-x86_64', 'Linux': 'linux-x86_64', 'Windows': 'windows-x86_64'}[platform.system()]
    compilers = ndk / 'toolchains' / 'llvm' / 'prebuilt' / host / 'bin'
    mappings = {
        'arm64-v8a': ('arm64', 'aarch64-linux-android24-clang'),
        'armeabi-v7a': ('arm', 'armv7a-linux-androideabi24-clang'),
        'x86_64': ('amd64', 'x86_64-linux-android24-clang'),
    }
    for abi in options.abi or list(mappings):
        architecture, name = mappings[abi]
        compiler = compilers / (name + ('.cmd' if platform.system() == 'Windows' else ''))
        if not compiler.exists():
            raise SystemExit('缺少 Android NDK 编译器：' + str(compiler))
        output = root / 'android' / 'app' / 'src' / 'main' / 'jniLibs' / abi / 'libduanju_core.so'
        # 内置红果 lvguo-core 静态库（GPL-3.0，CI 拉取构建）
        lvguo_library = build_lvguo_android(abi, compilers)
        extra = {
            'CGO_CFLAGS': '-O2 -ffunction-sections -fdata-sections',
            'CGO_LDFLAGS': '-Wl,-z,max-page-size=16384 -Wl,--pack-dyn-relocs=android -Wl,--gc-sections -Wl,--as-needed '
                           + str(lvguo_library) + ' -lm -ldl -llog',
        }
        if architecture == 'arm':
            extra['GOARM'] = '7'
        elif architecture == 'amd64':
            extra['GOAMD64'] = 'v2'
        build('android', architecture, compiler, output, extra, tags='lvguo')
elif options.platform == 'windows':
    compiler = shutil.which('x86_64-w64-mingw32-gcc') or (shutil.which('gcc') if platform.system() == 'Windows' else None)
    if not compiler:
        raise SystemExit('请安装 MinGW-w64，并将其 bin 目录加入 PATH。')
    # 内置红果 lvguo-core 静态库（GPL-3.0，CI 拉取构建），
    # 与 Android/macOS/Linux 同一套。Windows 首次接入：
    # Rust gnu target / MinGW 链接任一环节失败时降级为
    # stub（红果搜索/取流受限，分类/详情走官方接口），
    # 不能让整个安装包编不出来；CI 日志会打 warning。
    try:
        lvguo_library = build_lvguo_windows()
    except (Exception, SystemExit) as error:  # noqa: BLE001 - 降级兜底
        # build_lvguo 多数失败是 raise SystemExit（不是
        # Exception 子类），只接 Exception 降级不生效、
        # 整个 Windows job 直接挂。
        print(f'::warning::Windows lvguo-core 构建失败，红果降级为 stub：{error}',
              flush=True)
        lvguo_library = None
    if lvguo_library is not None and not Path(lvguo_library).is_file():
        print(f'::warning::Windows lvguo-core 静态库不存在（{lvguo_library}），'
              '红果降级为 stub', flush=True)
        lvguo_library = None
    if lvguo_library is not None:
        # Rust std（windows-gnu）与 reqwest/rustls 的系统库。
        system_libs = ('-lws2_32 -lbcrypt -ladvapi32 -luserenv '
                       '-lkernel32 -lntdll -lcrypt32 -lsecur32 '
                       '-liphlpapi -lpowrprof -lole32 -lshell32')
        try:
            build('windows', 'amd64', compiler,
                  root / 'windows' / 'runner' / 'duanju_core.dll',
                  {'CGO_LDFLAGS': f'-static-libgcc {lvguo_library} {system_libs}'},
                  tags='lvguo')
        except (Exception, SystemExit) as error:  # noqa: BLE001
            # 静态库编出来但 MinGW 链接失败同样降级 stub，
            # 不能让整个安装包编不出来（见上方注释承诺）。
            print(f'::warning::Windows lvguo-core 链接失败，红果降级为 stub：{error}',
                  flush=True)
            lvguo_library = None
    if lvguo_library is None:
        # 链接失败可能留下残缺 dll，先删再 stub 重编，
        # 免得打包把坏 dll 装进 setup.exe；stub 产物
        # 必须真实存在，否则明确失败而不是出空包。
        dll = root / 'windows' / 'runner' / 'duanju_core.dll'
        dll.unlink(missing_ok=True)
        build('windows', 'amd64', compiler, dll,
              {'CGO_LDFLAGS': '-static-libgcc'})
        if not dll.is_file():
            raise SystemExit('Windows 核心 stub 构建未生成 duanju_core.dll。')
elif options.platform == 'linux':
    if platform.system() != 'Linux':
        raise SystemExit('Linux 核心需要在 Linux 上构建。')
    compiler = shutil.which('gcc') or shutil.which('clang')
    if not compiler:
        raise SystemExit('请先安装 gcc 或 clang。')
    machine = platform.machine().lower()
    architecture = {'x86_64': 'amd64', 'amd64': 'amd64', 'aarch64': 'arm64', 'arm64': 'arm64'}.get(machine)
    if not architecture:
        raise SystemExit('不支持的 Linux 架构：' + machine)
    # 内置红果 lvguo-core 静态库（GPL-3.0，CI 拉取构建），
    # 与 Android/macOS 同一套；不带 lvguo 标签时红果搜索/
    # 取流走 stub 降级，AppImage 必须带上。
    lvguo_arch = 'x86_64' if architecture == 'amd64' else 'aarch64'
    lvguo_library = build_lvguo_linux(lvguo_arch)
    extra = {
        'CGO_LDFLAGS': str(lvguo_library) + ' -lm -ldl -lpthread',
    }
    build('linux', architecture, compiler,
          root / 'linux' / 'runner' / 'libduanju_core.so', extra, tags='lvguo')
else:
    if platform.system() != 'Darwin':
        raise SystemExit('macOS 核心需要在 macOS 上构建。')
    compiler = shutil.which('clang')
    if not compiler:
        raise SystemExit('需要安装 Xcode Command Line Tools。')
    # macOS 核心始终双架构 universal：Flutter macos 构建链
    # arm64 + x86_64 两切片，DMG 分架构靠打包时 lipo -thin
    # （package_release.py --arch），不在这里砍切片。
    # 红果 lvguo-core 按架构分别编译 Rust 静态库并合并进
    # 对应切片（与 iOS 同一套，见 build_ios.py）。
    output = root / 'macos' / 'DuanjuCore' / 'libDuanjuCore.a'
    slices = []
    for architecture, triple, macos_arch in [
            ('arm64', 'arm64-apple-macos12.0', 'arm64'),
            ('amd64', 'x86_64-apple-macos12.0', 'x86_64')]:
        library = root / 'native' / 'build' / 'macos' / architecture / 'libDuanjuCore.a'
        library.parent.mkdir(parents=True, exist_ok=True)
        lvguo_library = build_lvguo_macos(macos_arch)
        print('Building ' + str(library.relative_to(root)), flush=True)
        # 编译/链接参数分开，理由同 build_ios.py：链接输入
        # 塞进 CGO_CFLAGS 会触发 unused-command-line-argument。
        cflags = '-target ' + triple
        ldflags = (cflags + ' ' + str(lvguo_library) +
                   ' -liconv -lresolv -framework Security'
                   ' -framework SystemConfiguration -framework CoreFoundation')
        build_env = environment | {'GOOS': 'darwin', 'GOARCH': architecture, 'CC': str(compiler),
                                   'CGO_CFLAGS': cflags, 'CGO_LDFLAGS': ldflags}
        subprocess.run([go, 'build', '-trimpath', '-buildmode=c-archive',
                        '-tags', 'lvguo',
                        *app.go_arguments, '-o', str(library), './bridge'],
                       cwd=root / 'native', env=build_env, check=True)
        # c-archive 不并入外部静态库，用 libtool 合并，
        # 否则最终 App 链接缺 lvguo 符号（iOS 实测）。
        merged = library.with_name('libDuanjuCore-merged.a')
        subprocess.run(['libtool', '-static', '-o', str(merged),
                        str(library), str(lvguo_library)], check=True)
        merged.replace(library)
        slices.append(str(library))
    subprocess.run(['lipo', '-create', *slices, '-output', str(output)], check=True)
