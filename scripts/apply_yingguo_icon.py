#!/usr/bin/env python3
"""CI 里把 assets/yingguo-icon-{1,2,4,5,6}.png.b64 还原并生成各平台图标
（连接器推不了二进制）。

桌面图标五款：1 胶片齿孔（默认/初始）、2 银幕弧光、4 笔触几何、
5 霓虹影院、6 国风金线。
- Android：ic_launcher（=1）+ ic_launcher_{1,2,4,5,6}（activity-alias 切换）
- iOS：AppIcon（=1）+ AppIcon2/4/5/6（alternate icons）
- macOS：AppIcon（=1）；运行时切换 Dock 图标用 assets/icons 预览图
- Linux：linux/runner/resources/app_icon.png（=1，512；窗口图标
  与 AppImage 的 .DirIcon/desktop 图标都取这份）
- Windows：windows/runner/resources/app_icon.ico（=1，多尺寸；
  exe 与 Inno Setup 安装包图标都取这份）
- 设置页预览：assets/icons/icon-{1,2,4,5,6}.png
旧 assets/yingguo-icon.png.b64 已弃用，不再读取。
"""
import base64
import io
import pathlib

from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parent.parent
ICON_IDS = (1, 2, 4, 5, 6)
DEFAULT_ID = 1

IOS_SIZES = [
    ("20x20@1x", 20), ("20x20@2x", 40), ("20x20@3x", 60),
    ("29x29@1x", 29), ("29x29@2x", 58), ("29x29@3x", 87),
    ("40x40@1x", 40), ("40x40@2x", 80), ("40x40@3x", 120),
    ("60x60@2x", 120), ("60x60@3x", 180),
    ("76x76@1x", 76), ("76x76@2x", 152), ("83.5x83.5@2x", 167),
    ("1024x1024@1x", 1024),
]
MAC_SIZES = [16, 32, 64, 128, 256, 512, 1024]
ANDROID_DENSITIES = [
    ("mdpi", 48, 108), ("hdpi", 72, 162), ("xhdpi", 96, 216),
    ("xxhdpi", 144, 324), ("xxxhdpi", 192, 432),
]


def load_master(icon_id):
    raw = base64.b64decode(
        (ROOT / f"assets/yingguo-icon-{icon_id}.png.b64").read_text())
    return Image.open(io.BytesIO(raw)).convert("RGBA")


def save(master, rel, width, height=None, rgb=False):
    target = ROOT / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    image = master.resize((width, height or width), Image.LANCZOS)
    if rgb:
        image = image.convert("RGB")
    image.save(target)
    return 1


def main():
    masters = {icon_id: load_master(icon_id) for icon_id in ICON_IDS}
    count = 0

    # 设置页预览（macOS 运行时切换也用这份字节）。
    for icon_id, master in masters.items():
        count += save(master, f"assets/icons/icon-{icon_id}.png", 256)

    # Android：每款一套 mipmap；ic_launcher 本体 = 默认 1 号。
    for icon_id, master in masters.items():
        for density, size, foreground in ANDROID_DENSITIES:
            base = f"android/app/src/main/res/mipmap-{density}"
            count += save(master, f"{base}/ic_launcher_{icon_id}.png", size)
            count += save(master, f"{base}/ic_launcher_{icon_id}_foreground.png",
                          foreground)
            count += save(master, f"{base}/ic_launcher_{icon_id}_monochrome.png",
                          foreground)
    default = masters[DEFAULT_ID]
    for density, size, foreground in ANDROID_DENSITIES:
        base = f"android/app/src/main/res/mipmap-{density}"
        count += save(default, f"{base}/ic_launcher.png", size)
        count += save(default, f"{base}/ic_launcher_foreground.png", foreground)
        count += save(default, f"{base}/ic_launcher_monochrome.png", foreground)

    # Android TV banner：默认图标居中。
    canvas = Image.new("RGBA", (640, 360), (18, 16, 46, 255))
    badge = default.resize((360, 360), Image.LANCZOS)
    canvas.paste(badge, ((640 - 360) // 2, 0))
    banner = ROOT / "android/app/src/main/res/drawable-xhdpi/tv_banner.png"
    banner.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(banner)
    count += 1

    # iOS：AppIcon = 1 号，其余为 alternate icons。
    for icon_id, master in masters.items():
        set_name = "AppIcon" if icon_id == DEFAULT_ID else f"AppIcon{icon_id}"
        prefix = "Icon" if icon_id == DEFAULT_ID else f"Icon{icon_id}"
        for suffix, size in IOS_SIZES:
            count += save(
                master,
                f"ios/Runner/Assets.xcassets/{set_name}.appiconset/"
                f"{prefix}-App-{suffix}.png",
                size, rgb=True)

    # macOS：AppIcon = 1 号（Finder 图标固定；Dock 图标运行时可换）。
    for size in MAC_SIZES:
        count += save(
            default,
            f"macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_{size}.png",
            size)

    # Linux：窗口图标 + AppImage 图标（package_release.py 取
    # bundle 里 data/app_icon.png，源头就是这份）。
    count += save(default, "linux/runner/resources/app_icon.png", 512)

    # Windows：exe / 安装包图标（.ico 多尺寸，默认 1 号）。
    ico = ROOT / "windows/runner/resources/app_icon.ico"
    ico.parent.mkdir(parents=True, exist_ok=True)
    default.resize((256, 256), Image.LANCZOS).save(
        ico, format="ICO",
        sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64),
               (128, 128), (256, 256)])
    count += 1

    print(f"icons applied: {count}")


if __name__ == "__main__":
    main()
