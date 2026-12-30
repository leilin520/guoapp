import argparse
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

from app_build import app

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description='构建 Linux 应用与 AppImage')
parser.add_argument('--from-source', action='store_true', help='从源码重新构建 libmpv')
options = parser.parse_args()
if platform.system() != 'Linux':
    raise SystemExit('Linux 构建需要在 Linux 环境下执行。')
# AppImage 只出 x86_64：预编译 libmpv 与 ffmpeg_kit 的
# Linux 原生库都只有 x86_64，arm64 机器上直接说清，
# 不编到一半才失败。
if platform.machine().lower() not in ('x86_64', 'amd64'):
    raise SystemExit('Linux AppImage 目前只支持 x86_64，当前架构：'
                     + platform.machine())
# 打包工具先查，免得 flutter 编完才发现缺 patchelf /
# appimagetool 白等一轮（见 DEVELOPMENT.md 的 Linux 依赖）。
if not shutil.which('patchelf'):
    raise SystemExit('找不到 patchelf，请先安装（修正 AppImage 内动态库 RUNPATH 用）。')
if not (shutil.which('appimagetool')
        or shutil.which('appimagetool-x86_64.AppImage')
        or os.environ.get('APPIMAGETOOL', '').strip()):
    raise SystemExit('找不到 appimagetool，请先安装并加入 PATH，'
                     '或设置 APPIMAGETOOL 环境变量指向它。')
env = os.environ.copy()
env.setdefault('GOPROXY', 'https://goproxy.cn,direct')
env.setdefault('GOSUMDB', 'off')
flutter = shutil.which('flutter')
if not flutter:
    raise SystemExit('请先将 Flutter SDK 的 bin 目录加入 PATH。')
mpv_command = [sys.executable, str(root / 'native/linux_mpv/build.py'), '--arch', 'x86_64']
if options.from_source:
    mpv_command.append('--from-source')
mpv_result = subprocess.run(mpv_command, cwd=root, env=env, capture_output=True, text=True)
if mpv_result.returncode != 0:
    # 子进程输出不能吞：libmpv 预编译包校验失败（如 CI 缺
    # libva-wayland 等系统库）时只剩 CalledProcessError，
    # 日志里看不到根因（1.1.45 Linux job 实测）。
    print(mpv_result.stdout, end='', flush=True)
    print(mpv_result.stderr, end='', file=sys.stderr, flush=True)
    raise SystemExit(f'libmpv 准备失败，退出码 {mpv_result.returncode}，见上方输出。')
mpv_lines = [line.strip() for line in mpv_result.stdout.splitlines() if line.strip()]
if mpv_result.stdout:
    print(mpv_result.stdout, end='', flush=True)
mpv_prefix = Path(mpv_lines[-1])
existing_pkg_config = env.get('PKG_CONFIG_PATH', '')
mpv_pkg_config = str(mpv_prefix / 'lib' / 'pkgconfig')
env['PKG_CONFIG_PATH'] = (
    f'{mpv_pkg_config}:{existing_pkg_config}' if existing_pkg_config else mpv_pkg_config
)
env['GUOAPP_LINUX_MPV_DIR'] = str(mpv_prefix)
subprocess.run([sys.executable, str(root / 'scripts' / 'build_native.py'), '--platform', 'linux'],
               cwd=root, env=env, check=True)
subprocess.run([flutter, 'pub', 'get', '--enforce-lockfile'], cwd=root, env=env, check=True)
subprocess.run([flutter, 'build', 'linux', '--release', '--no-pub', *app.flutter_arguments],
               cwd=root, env=env, check=True)
subprocess.run([sys.executable, str(root / 'scripts' / 'package_release.py'), '--platform', 'linux'],
               cwd=root, env=env, check=True)
