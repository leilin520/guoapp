import argparse
import hashlib
import os
import platform
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

from app_build import app, prepare_bundled_modules
from build_lvguo import build_ios as build_lvguo_ios

root = Path(__file__).resolve().parents[1]


def run(arguments, **kwargs):
    subprocess.run(arguments, cwd=kwargs.pop('cwd', root), check=True, **kwargs)


def validate_unsigned_application(application):
    executable = application / 'Runner'
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise SystemExit('iOS 包缺少可执行的 Runner。')
    run(['xcrun', 'lipo', str(executable), '-verify_arch', 'arm64'])
    if (application / 'embedded.mobileprovision').exists():
        raise SystemExit('未签名 iOS 包不应包含 provisioning profile。')
    # CarPlay entitlement 必须留在签名里巨魔才保留：整包 ad-hoc
    # 签名并带 Runner.entitlements（carplay-maps）。普通证书签名
    # 工具重签时会剥掉该 entitlement，车机不显示，见 docs/carplay.md。
    entitlements = subprocess.run(
        ['codesign', '-d', '--entitlements', ':-', str(application)],
        capture_output=True, text=True)
    if 'com.apple.developer.carplay-maps' not in (
            entitlements.stdout + entitlements.stderr):
        # 新版 codesign 的 :- 可能输出 DER 二进制，换 --xml 再查，
        # 避免 entitlement 明明在却误报 CI 失败。
        entitlements = subprocess.run(
            ['codesign', '-d', '--entitlements', '-', '--xml',
             str(application)], capture_output=True, text=True)
    if 'com.apple.developer.carplay-maps' not in (
            entitlements.stdout + entitlements.stderr):
        raise SystemExit('Runner.app 缺少 CarPlay entitlement 签名。')


def adhoc_sign_with_carplay_entitlements(application):
    entitlements = root / 'ios' / 'Runner' / 'Runner.entitlements'
    frameworks = application / 'Frameworks'
    if frameworks.is_dir():
        for item in sorted(frameworks.iterdir()):
            if item.suffix in ('.framework', '.dylib'):
                run(['codesign', '--force', '--sign', '-',
                     '--timestamp=none', str(item)])
    run(['codesign', '--force', '--sign', '-', '--timestamp=none',
         '--entitlements', str(entitlements), str(application)])


def validate_package(package, prefix, require_python=False):
    with zipfile.ZipFile(package) as archive:
        for name in [prefix + '/Runner', prefix + '/Info.plist']:
            if name not in archive.namelist() or archive.getinfo(name).file_size == 0:
                raise SystemExit('iOS 压缩包缺少必要文件：' + name)
        mpv_path = prefix + '/Frameworks/Mpv.framework/Mpv'
        if mpv_path not in archive.namelist() or b'guoapp-ios-pixelbuffer' not in archive.read(mpv_path):
            raise SystemExit('iOS 压缩包缺少 VideoToolbox 原始帧后端。')
        if require_python:
            # PY 源运行时（BeeWare CPython 3.13）：解释器、标准库
            # 与常用扩展模块 framework 缺一不可，缺了真机 dlopen
            # 或 import 才报错，CI 先拦。
            for name in [
                prefix + '/Frameworks/Python.framework/Python',
                prefix + '/python/lib/python3.13/os.py',
                prefix + '/Frameworks/_ssl.framework/_ssl',
                prefix + '/python/lib/python3.13/lib-dynload/_ssl.fwork',
            ]:
                if name not in archive.namelist() or archive.getinfo(name).file_size == 0:
                    raise SystemExit('iOS 压缩包缺少 Python 运行时文件：' + name)
        corrupt = archive.testzip()
        if corrupt:
            raise SystemExit('iOS 压缩包损坏：' + corrupt)


# BeeWare Python-Apple-support 3.13（与映果插件 CI 同版本同校验）：
# CI 现下载，仓库不带大文件。更新版本时同步改 URL 与 sha256。
PYTHON_SUPPORT_URL = (
    'https://github.com/beeware/Python-Apple-support/releases/download/'
    '3.13-b15/Python-3.13-iOS-support.b15.tar.gz'
)
PYTHON_SUPPORT_SHA256 = (
    '80175765a31babe43b0910395cf86ba4e8412adf1902b069d55b74d523ecc5d1'
)


def _sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def embed_python_runtime(application):
    """把 BeeWare CPython 3.13 嵌入 Runner.app（PY 源运行时）。

    布局与映果插件一致：Frameworks/Python.framework + python/
    精简标准库；lib-dynload 的 .so 按 PEP 730 转成
    Frameworks/<name>.framework + .fwork 占位。框架保持未签名，
    与 --no-codesign 的整包一致，交 lei 的签名工具递归签名
    （预先 ad-hoc 签名可能被签名工具跳过，导致 team 不一致
    dlopen 失败）。
    """
    cache = root / 'native' / 'build' / 'python-support'
    cache.mkdir(parents=True, exist_ok=True)
    tarball = cache / 'Python-3.13-iOS-support.b15.tar.gz'
    if not tarball.is_file() or _sha256(tarball) != PYTHON_SUPPORT_SHA256:
        run(['curl', '-fL', '--retry', '3', '--retry-delay', '5',
             '-o', str(tarball), PYTHON_SUPPORT_URL])
        if _sha256(tarball) != PYTHON_SUPPORT_SHA256:
            raise SystemExit('Python 支持包 sha256 校验不符，已终止。')
    support = cache / 'extracted'
    xcframework = support / 'Python.xcframework'
    if not xcframework.is_dir():
        if support.exists():
            shutil.rmtree(support)
        support.mkdir(parents=True)
        with tarfile.open(tarball, 'r:gz') as archive:
            for member in archive.getmembers():
                target = (support / member.name).resolve()
                if not str(target).startswith(str(support.resolve())):
                    raise SystemExit('Python 支持包含越界路径：' + member.name)
            archive.extractall(support)
    if not xcframework.is_dir():
        raise SystemExit('Python 支持包里没有 Python.xcframework。')

    frameworks = application / 'Frameworks'
    frameworks.mkdir(parents=True, exist_ok=True)
    python_framework = frameworks / 'Python.framework'
    if python_framework.exists():
        shutil.rmtree(python_framework)
    shutil.copytree(xcframework / 'ios-arm64' / 'Python.framework',
                    python_framework, symlinks=True)

    python_home = application / 'python'
    if python_home.exists():
        shutil.rmtree(python_home)
    stdlib = python_home / 'lib' / 'python3.13'
    shutil.copytree(
        xcframework / 'lib' / 'python3.13', stdlib,
        ignore=shutil.ignore_patterns(
            'test', 'idlelib', 'tkinter', 'ensurepip', 'unittest',
            'pydoc_data', 'lib2to3', 'turtledemo', '__phello__',
            '__pycache__'),
    )
    dynload = stdlib / 'lib-dynload'
    dynload.mkdir(parents=True, exist_ok=True)
    source_dynload = (xcframework / 'ios-arm64' / 'lib-arm64' /
                      'python3.13' / 'lib-dynload')
    template = xcframework / 'build' / 'iOS-dylib-Info-template.plist'
    template_info = {}
    if template.is_file():
        with open(template, 'rb') as handle:
            template_info = plistlib.load(handle)
    for shared in sorted(source_dynload.glob('*.so')):
        name = shared.name.split('.')[0]
        if name.startswith('_test') or name.startswith('xxlimited'):
            continue
        framework = frameworks / f'{name}.framework'
        if framework.exists():
            shutil.rmtree(framework)
        framework.mkdir(parents=True)
        binary = framework / name
        shutil.copy2(shared, binary)
        binary.chmod(0o755)
        info = dict(template_info)
        info['CFBundleExecutable'] = name
        info['CFBundleIdentifier'] = (
            'com.yingguo.app.python.' + name.replace('_', '-'))
        info.setdefault('CFBundleName', name)
        info.setdefault('CFBundlePackageType', 'FMWK')
        with open(framework / 'Info.plist', 'wb') as handle:
            plistlib.dump(info, handle)
        # .fwork 内容为相对 app 包根的路径，运行时按
        # dirname(sys.executable) 解析（PEP 730）。
        (dynload / f'{name}.fwork').write_text(
            f'Frameworks/{name}.framework/{name}\n', encoding='utf-8')
        (framework / f'{name}.origin').write_text(
            f'python/lib/python3.13/lib-dynload/{name}.fwork\n',
            encoding='utf-8')
    sysconfig = (xcframework / 'ios-arm64' / 'lib-arm64' / 'python3.13' /
                 '_sysconfigdata__ios_arm64-iphoneos.py')
    if sysconfig.is_file():
        shutil.copy2(sysconfig, stdlib / sysconfig.name)
    (python_framework / 'Python').chmod(0o755)
    print('已嵌入 Python 3.13 运行时（PY 源）:', application)


def write_app_config():
    display = app.display_name
    config = root / 'ios' / 'Flutter' / 'AppVariant.xcconfig'
    config.write_text(f'PRODUCT_BUNDLE_IDENTIFIER = {app.bundle_identifier}\n'
                      f'APP_DISPLAY_NAME = {display}\n', encoding='utf-8')


def build_core(simulator=False, bundles=()):
    if platform.system() != 'Darwin':
        raise SystemExit('iOS 构建需要 macOS 和完整 Xcode。')
    prepare_bundled_modules(bundles)
    go = shutil.which('go')
    if not go:
        raise SystemExit('请安装 Go 1.24.1 或更新版本。')
    environment = os.environ.copy()
    environment.setdefault('GOPROXY', 'https://goproxy.cn,direct')
    environment.setdefault('GOSUMDB', 'off')
    environment['CGO_ENABLED'] = '1'
    environment['GOTOOLCHAIN'] = os.environ.get('GOTOOLCHAIN', 'auto')
    slices = [('iphoneos', 'arm64', 'arm64-apple-ios15.5')]
    if simulator:
        slices.extend([
            ('iphonesimulator', 'arm64', 'arm64-apple-ios15.5-simulator'),
            ('iphonesimulator', 'amd64', 'x86_64-apple-ios15.5-simulator'),
        ])
    # 内置红果 lvguo-core 静态库（GPL-3.0，CI 拉取构建）；
    # 模拟器切片不链接（红果取流仅真机），用 stub 兜底。
    lvguo_library = build_lvguo_ios() if not simulator else None
    libraries = []
    for sdk, architecture, triple in slices:
        sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
        compiler = subprocess.check_output(['xcrun', '--sdk', sdk, '--find', 'clang'], text=True).strip()
        directory = root / 'native' / 'build' / 'ios' / f'{sdk}-{architecture}'
        headers = directory / 'Headers'
        headers.mkdir(parents=True, exist_ok=True)
        output = directory / 'libDuanjuCore.a'
        # 编译参数与链接参数必须分开：链接输入（.a/-l/-framework）
        # 塞进 CGO_CFLAGS 会在编译 runtime/cgo 时触发 clang
        # -Werror=unused-command-line-argument（1.0.5 CI 实测）。
        cflags = shlex.join(['-isysroot', sdk_path, '-target', triple])
        ldflags = cflags
        tag_args = []
        link_lvguo = lvguo_library is not None and sdk == 'iphoneos'
        if link_lvguo:
            ldflags += ' ' + shlex.join([str(lvguo_library), '-liconv', '-lresolv',
                                         '-framework', 'Security',
                                         '-framework', 'SystemConfiguration',
                                         '-framework', 'CoreFoundation'])
            tag_args = ['-tags', 'lvguo']
        build_env = environment | {
            'GOOS': 'ios', 'GOARCH': architecture, 'CC': compiler,
            'CGO_CFLAGS': cflags, 'CGO_LDFLAGS': ldflags,
        }
        run([go, 'build', '-trimpath', '-buildmode=c-archive', *tag_args,
             *app.go_arguments, '-o', str(output), './bridge'],
            cwd=root / 'native', env=build_env)
        if link_lvguo:
            # c-archive 不会把外部静态库并入产物，最终 App 链接会
            # 缺 lvguo 符号；用 libtool 把 lvguo-core 合并进核心库。
            # iconv/resolv/Security/SystemConfiguration 由
            # DuanjuCore.podspec 声明给最终链接。
            merged = directory / 'libDuanjuCore-merged.a'
            run(['xcrun', '--sdk', sdk, 'libtool', '-static', '-o', str(merged),
                 str(output), str(lvguo_library)])
            merged.replace(output)
        shutil.copy2(output.with_suffix('.h'), headers / 'DuanjuCore.h')
        libraries.append((sdk, output, headers))
    arguments = ['xcodebuild', '-create-xcframework']
    device = libraries[0]
    arguments.extend(['-library', str(device[1]), '-headers', str(device[2])])
    if simulator:
        universal = root / 'native' / 'build' / 'ios' / 'simulator-universal'
        universal.mkdir(parents=True, exist_ok=True)
        archive = universal / 'libDuanjuCore.a'
        run(['xcrun', 'lipo', '-create', str(libraries[1][1]), str(libraries[2][1]), '-output', str(archive)])
        arguments.extend(['-library', str(archive), '-headers', str(libraries[1][2])])
    framework = root / 'ios' / 'DuanjuCore' / 'DuanjuCore.xcframework'
    if framework.exists():
        shutil.rmtree(framework)
    run(arguments + ['-output', str(framework)])


def main():
    parser = argparse.ArgumentParser(description='构建 iOS 核心和应用')
    parser.add_argument('--core-only', action='store_true')
    parser.add_argument('--simulator', action='store_true', help='额外生成模拟器核心；不启动模拟器')
    parser.add_argument('--export-options', type=Path, help='使用自己的 Xcode 签名配置导出 IPA')
    parser.add_argument('--bundle', action='append', default=[], help='内置模块目录，可多次指定；也可用逗号分隔写在环境变量 BUNDLED_MODULES 里')
    options = parser.parse_args()
    write_app_config()
    build_core(options.simulator, options.bundle)
    if options.core_only:
        return
    flutter = shutil.which('flutter')
    if not flutter or not shutil.which('pod'):
        raise SystemExit('请安装 Flutter 和 CocoaPods。')
    run([flutter, 'pub', 'get', '--enforce-lockfile'])
    run([sys.executable, str(root / 'native/darwin_mpv/build.py'), '--platform', 'ios'])
    if options.simulator:
        run([sys.executable, str(root / 'native/darwin_mpv/build.py'),
             '--platform', 'iossimulator', '--arch', 'universal'])
    run(['pod', 'install'], cwd=root / 'ios')
    output = root / 'dist' / 'ios'
    output.mkdir(parents=True, exist_ok=True)
    version = re.search(r'^version:\s*(\S+)', (root / 'pubspec.yaml').read_text(), re.MULTILINE).group(1)
    package_version = version + app.package_version_suffix
    flutter_arguments = list(app.flutter_arguments)
    build_number = os.environ.get('PACKAGE_BUILD_NUMBER', '').strip()
    if build_number:
        if not build_number.isdigit():
            raise SystemExit('PACKAGE_BUILD_NUMBER 必须是数字。')
        flutter_arguments.append('--build-number=' + build_number)
    artifacts = []
    if options.export_options:
        config = options.export_options.expanduser().resolve()
        if not config.is_file():
            raise SystemExit('ExportOptions.plist 不存在。')
        # 签名导出路径暂不嵌入 Python 运行时（嵌入须在签名之前，
        # flutter build ipa 内部完成签名）；PY 源请用未签名包
        # 自行递归签名。见 docs/py-source.md。
        print('警告：--export-options 签名包未嵌入 Python 运行时，PY 源不可用。')
        run([flutter, 'build', 'ipa', '--release', '--no-pub', '--export-options-plist', str(config), *flutter_arguments])
        for package in (root / 'build' / 'ios' / 'ipa').glob('*.ipa'):
            destination = output / f'{app.slug}-{package_version}-ios.ipa'
            validate_package(package, 'Payload/Runner.app')
            shutil.copy2(package, destination)
            artifacts.append(destination)
    else:
        run([flutter, 'build', 'ios', '--release', '--no-codesign', '--no-pub', *flutter_arguments])
        application = root / 'build' / 'ios' / 'iphoneos' / 'Runner.app'
        embed_python_runtime(application)
        adhoc_sign_with_carplay_entitlements(application)
        validate_unsigned_application(application)
        symbols = subprocess.check_output(['xcrun', 'nm', '-gU', str(application / 'Runner')], text=True)
        for symbol in ['_DuanjuRequest', '_DuanjuFree']:
            if symbol not in symbols:
                raise SystemExit('iOS 包缺少 FFI 入口：' + symbol)
        payload = output / 'Payload'
        if payload.exists():
            shutil.rmtree(payload)
        payload.mkdir(parents=True)
        shutil.copytree(application, payload / application.name, symlinks=True)
        ipa = output / f'{app.slug}-{package_version}-ios-unsigned.ipa'
        if ipa.exists():
            ipa.unlink()
        run(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(payload), str(ipa)])
        validate_package(ipa, 'Payload/Runner.app', require_python=True)
        shutil.rmtree(payload)
        artifacts.append(ipa)
    if not artifacts:
        raise SystemExit('未生成 iOS 安装包。')
    for artifact in artifacts:
        print(artifact)


if __name__ == '__main__':
    main()
