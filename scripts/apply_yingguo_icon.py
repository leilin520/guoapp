#!/usr/bin/env python3
"""CI 里把 assets/yingguo-icon.png.b64 还原并生成各平台图标（连接器推不了二进制）。"""
import base64
import io
import pathlib

from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parent.parent
TARGETS = [
    ('android/app/src/main/res/drawable-xhdpi/tv_banner.png', 640, 360),
    ('android/app/src/main/res/mipmap-hdpi/ic_launcher.png', 72, 72),
    ('android/app/src/main/res/mipmap-hdpi/ic_launcher_foreground.png', 162, 162),
    ('android/app/src/main/res/mipmap-hdpi/ic_launcher_monochrome.png', 162, 162),
    ('android/app/src/main/res/mipmap-mdpi/ic_launcher.png', 48, 48),
    ('android/app/src/main/res/mipmap-mdpi/ic_launcher_foreground.png', 108, 108),
    ('android/app/src/main/res/mipmap-mdpi/ic_launcher_monochrome.png', 108, 108),
    ('android/app/src/main/res/mipmap-xhdpi/ic_launcher.png', 96, 96),
    ('android/app/src/main/res/mipmap-xhdpi/ic_launcher_foreground.png', 216, 216),
    ('android/app/src/main/res/mipmap-xhdpi/ic_launcher_monochrome.png', 216, 216),
    ('android/app/src/main/res/mipmap-xxhdpi/ic_launcher.png', 144, 144),
    ('android/app/src/main/res/mipmap-xxhdpi/ic_launcher_foreground.png', 324, 324),
    ('android/app/src/main/res/mipmap-xxhdpi/ic_launcher_monochrome.png', 324, 324),
    ('android/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png', 192, 192),
    ('android/app/src/main/res/mipmap-xxxhdpi/ic_launcher_foreground.png', 432, 432),
    ('android/app/src/main/res/mipmap-xxxhdpi/ic_launcher_monochrome.png', 432, 432),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png', 1024, 1024),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-20x20@1x.png', 20, 20),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-20x20@2x.png', 40, 40),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-20x20@3x.png', 60, 60),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-29x29@1x.png', 29, 29),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-29x29@2x.png', 58, 58),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-29x29@3x.png', 87, 87),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-40x40@1x.png', 40, 40),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-40x40@2x.png', 80, 80),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-40x40@3x.png', 120, 120),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-60x60@2x.png', 120, 120),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-60x60@3x.png', 180, 180),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-76x76@1x.png', 76, 76),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-76x76@2x.png', 152, 152),
    ('ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-83.5x83.5@2x.png', 167, 167),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_1024.png', 1024, 1024),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_128.png', 128, 128),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_16.png', 16, 16),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png', 256, 256),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_32.png', 32, 32),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_512.png', 512, 512),
    ('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_64.png', 64, 64),
]

def main():
    raw = base64.b64decode((ROOT / "assets/yingguo-icon.png.b64").read_text())
    master = Image.open(io.BytesIO(raw)).convert("RGBA")
    for rel, width, height in TARGETS:
        target = ROOT / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        if width == height:
            image = master.resize((width, height), Image.LANCZOS)
            if "ios/" in rel:
                image = image.convert("RGB")
            image.save(target)
        else:
            canvas = Image.new("RGBA", (width, height), (18, 16, 46, 255))
            badge = master.resize((height, height), Image.LANCZOS)
            canvas.paste(badge, ((width - height) // 2, 0))
            canvas.save(target)
    print(f"icons applied: {len(TARGETS)}")

if __name__ == "__main__":
    main()
