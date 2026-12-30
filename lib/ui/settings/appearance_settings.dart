import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

import '../../app_language.dart';
import '../../bing_wallpaper.dart';
import '../../content_translation.dart';
import '../../desktop_icon.dart';
import '../../dock_preferences.dart';
import '../../header_preferences.dart';
import '../../local_store.dart';
import '../../page_animation.dart';
import '../../theme_color.dart';
import '../app_scope.dart';
import '../shell/navigation_dock.dart';
import '../theme/app_theme.dart';
import '../theme/motion.dart';
import '../widgets/focus_ring.dart';
import '../widgets/frosted_header.dart';
import '../widgets/group_card.dart';
import '../widgets/slider_tile.dart';
import 'settings_rows.dart';
import 'translation_tile.dart';

Map<String, String> get themeModes => {
  'light': tr('浅色'),
  'dark': tr('深色'),
  'system': tr('跟随系统'),
};

Map<String, String> get displayModes => {
  'auto': tr('自动识别设备'),
  'television': tr('电视'),
  'phone': tr('手机'),
  'pad': tr('平板'),
  'window': tr('窗口'),
};

Map<String, String> get availableDisplayModes => {
  for (final MapEntry(:key, :value) in displayModes.entries)
    // macOS 固定平板模式 + 左侧竖排，不提供窗口模式。
    if ((desktopPlatform && !macLayoutPlatform) || key != 'window') key: value,
};

/// Mac/Windows/Linux 固定平板：存量设置/备份里的
/// television/phone/window 一律按平板显示与运行
/// （app.dart 同口径强制 pad），外观页不提供界面模式
/// 选择也不会被困在改不回的形态；设置摘要同此口径。
String platformDisplayMode(String mode) => macLayoutPlatform
    ? 'pad'
    : mode == 'window' && !desktopPlatform
    ? 'pad'
    : mode;

String _languageLabel(String key) =>
    key == 'system' ? tr(appLanguages[key]!) : appLanguages[key]!;

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key, required this.store});
  final LocalStore store;

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final following = scope.systemColorAvailable && store.followSystemColor;
    final colors = Theme.of(context).colorScheme;
    final theme = _Section(
      title: tr('主题模式'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            spacing: 10,
            children: [
              for (final mode in themeModes.entries)
                Expanded(
                  child: _Choice(
                    label: mode.value,
                    selected: mode.key == store.themeMode,
                    onTap: () => saveSetting(
                      context,
                      () => store.setThemeMode(mode.key),
                    ),
                    preview: _ModePreview(mode.key),
                  ),
                ),
            ],
          ),
        ),
        SwitchTile(
          title: tr('纯黑深色'),
          subtitle: tr('深色模式背景改为纯黑，适合 OLED'),
          value: store.pureBlack,
          onChanged: (value) =>
              saveSetting(context, () => store.setPureBlack(value)),
        ),
      ],
    );
    final palette = _Section(
      title: tr('主题色'),
      children: [
        SettingsTile(
          icon: Icons.auto_awesome_outlined,
          title: tr('跟随系统取色'),
          subtitle: scope.systemColorAvailable ? null : tr('本机不支持，使用预设色板'),
          enabled: scope.systemColorAvailable,
          trailing: Icon(
            following ? Icons.check_circle_rounded : Icons.circle_outlined,
            color: following ? colors.primary : colors.outline,
          ),
          onTap: scope.systemColorAvailable
              ? () =>
                    saveSetting(context, () => store.setFollowSystemColor(true))
              : null,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
          child: LayoutBuilder(
            builder: (context, box) {
              final columns = box.maxWidth >= 600
                  ? 8
                  : box.maxWidth >= 256
                  ? 4
                  : 2;
              const gap = 6.0;
              final diameter = (box.maxWidth / columns * .5).clamp(34.0, 54.0);
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final color in ThemeColor.values)
                    SizedBox(
                      width: (box.maxWidth - gap * (columns - 1)) / columns,
                      child: _Choice(
                        label: color.label,
                        selected: !following && store.themeColor == color,
                        onTap: () => saveSetting(
                          context,
                          () => store.setThemeColor(color, usePreset: true),
                        ),
                        preview: Container(
                          width: diameter,
                          height: diameter,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(color.seed),
                            border: Border.all(color: colors.outlineVariant),
                          ),
                          child: !following && store.themeColor == color
                              ? Icon(
                                  Icons.check_rounded,
                                  color:
                                      ThemeData.estimateBrightnessForColor(
                                            Color(color.seed),
                                          ) ==
                                          Brightness.dark
                                      ? Colors.white
                                      : Colors.black,
                                )
                              : null,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
    final icon = desktopIconSupported
        ? const _DesktopIconSection()
        : null;
    final wallpaper = _OnlineWallpaperSection(store: store);
    final background = _BackgroundSection(store: store);
    final interface = _Section(
      title: tr('界面与语言'),
      children: [
        ValueTile(
          title: tr('语言'),
          options: {
            for (final key in appLanguages.keys) key: _languageLabel(key),
          },
          value: store.language,
          onChanged: (value) =>
              saveSetting(context, () => store.setLanguage(value)),
        ),
        if (englishActive && ContentTranslation.supported)
          TranslationTile(store: store),
        // macOS 固定平板模式，不提供界面模式选择；其余平台保留。
        if (!macLayoutPlatform)
          ValueTile(
            title: tr('界面模式'),
            options: availableDisplayModes,
            value: platformDisplayMode(store.displayMode),
            onChanged: (value) =>
                saveSetting(context, () => store.setDisplayMode(value)),
          ),
        ValueTile(
          title: tr('页面动画'),
          options: {for (final mode in PageAnimation.values) mode: mode.label},
          value: store.pageAnimation,
          onChanged: (value) =>
              saveSetting(context, () => store.setPageAnimation(value)),
        ),
      ],
    );
    final content = _Section(
      title: tr('页面内容'),
      children: [
        SwitchTile(
          title: tr('点播页横幅'),
          subtitle: tr('显示继续观看与今日推荐'),
          value: store.exploreBanner,
          onChanged: (value) =>
              saveSetting(context, () => store.setExploreBanner(value)),
        ),
        // macOS 固定左侧竖栏，不再提供开关；其余桌面窗口保留选择。
        if (AppScope.formFactorOf(context) == FormFactor.window &&
            !macLayoutPlatform)
          SwitchTile(
            title: tr('窗口使用侧栏导航'),
            value: store.desktopSidebar,
            onChanged: (value) =>
                saveSetting(context, () => store.setDesktopSidebar(value)),
          ),
        if (scope.television)
          SwitchTile(
            title: tr('搜索字母键盘'),
            subtitle: tr('按拼音首字母搜，关闭时用系统输入法'),
            value: store.televisionKeyboard,
            onChanged: (value) =>
                saveSetting(context, () => store.setTelevisionKeyboard(value)),
          ),
      ],
    );
    final form = AppScope.formFactorOf(context);
    // 移动端（含平板）底部胶囊气泡可调材质/不透明度；桌面窄窗口的
    // 手机模式同样有底栏。电视模式没有底栏。
    final dock =
        (mobilePlatform || (form == FormFactor.phone && !macLayoutPlatform)) &&
            form != FormFactor.television
        ? _DockSection(store: store)
        : null;
    final header = form == FormFactor.phone
        ? _HeaderSection(store: store)
        : null;
    return LayoutBuilder(
      builder: (context, box) {
        final gap = (box.maxWidth * .016).clamp(12.0, 32.0);
        if (box.maxWidth < 920) {
          return Column(
            spacing: gap,
            children: [
              theme,
              palette,
              wallpaper,
              background,
              ?icon,
              ?dock,
              ?header,
              interface,
              content,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: gap,
          children: [
            Expanded(
              flex: 6,
              child: Column(
                spacing: gap,
                children: [
                  theme,
                  palette,
                  wallpaper,
                  background,
                  ?icon,
                  ?dock,
                  ?header,
                ],
              ),
            ),
            Expanded(
              flex: 5,
              child: Column(spacing: gap, children: [interface, content]),
            ),
          ],
        );
      },
    );
  }
}


/// 在线壁纸：必应最近六天壁纸，点一张下载 1920x1080 原图设为
/// 全局背景，不透明度沿用自定义背景的档位。进外观页按当日接口
/// 拉取（同日走内存缓存，跨天换新六张）；加载/失败只在本区块
/// 占位重试，不影响其他设置。
class _OnlineWallpaperSection extends StatefulWidget {
  const _OnlineWallpaperSection({required this.store});
  final LocalStore store;

  @override
  State<_OnlineWallpaperSection> createState() =>
      _OnlineWallpaperSectionState();
}

class _OnlineWallpaperSectionState extends State<_OnlineWallpaperSection> {
  List<BingWallpaper>? _wallpapers;
  var _loading = true;
  var _failed = false;
  String? _applying;
  var _requestedDay = '';
  var _dayRefreshQueued = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool force = false}) async {
    _requestedDay = wallpaperDayKey();
    if (!_loading || _failed) {
      setState(() {
        _loading = true;
        _failed = false;
      });
    }
    try {
      final wallpapers = await fetchBingWallpapers(forceRefresh: force);
      if (!mounted) return;
      setState(() {
        _wallpapers = wallpapers;
        _loading = false;
        _failed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 已有旧六张时静默保留，只在无数据时显示失败重试。
        _failed = _wallpapers == null;
      });
    }
  }

  Future<void> _apply(BingWallpaper wallpaper) async {
    if (_applying != null) return;
    if (widget.store.backgroundImage == wallpaper.fileName) return;
    setState(() => _applying = wallpaper.startDate);
    try {
      final bytes = await downloadBingWallpaper(wallpaper);
      final root = widget.store.files.root;
      await root.create(recursive: true);
      final name = wallpaper.fileName;
      await File(path.join(root.path, name)).writeAsBytes(bytes, flush: true);
      // 与选本地图一致：换掉旧背景文件；其余必应壁纸一并清掉，
      // 只留当前一张，避免按天攒文件。
      final old = widget.store.backgroundImage;
      if (old.isNotEmpty && old != name) {
        try {
          await File(path.join(root.path, old)).delete();
        } catch (_) {}
      }
      try {
        await for (final entity in root.list()) {
          final base = path.basename(entity.path);
          if (entity is File &&
              base.startsWith('bing-wallpaper-') &&
              base != name) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      } catch (_) {}
      await widget.store.setBackgroundImage(name);
      PaintingBinding.instance.imageCache.clear();
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('背景图设置失败：{0}', [failure]))),
        );
      }
    } finally {
      if (mounted) setState(() => _applying = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 页面开着跨过午夜时，下一次重建自动换新一天的六张。
    if (!_loading &&
        !_dayRefreshQueued &&
        _requestedDay != wallpaperDayKey()) {
      _dayRefreshQueued = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _dayRefreshQueued = false;
        if (mounted) _load();
      });
    }
    final colors = Theme.of(context).colorScheme;
    return _Section(
      title: tr('在线壁纸'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              tr('必应每日壁纸，点击设为背景'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: _body(context),
        ),
      ],
    );
  }

  Widget _body(BuildContext context) {
    final wallpapers = _wallpapers;
    if (wallpapers != null) {
      return _grid(wallpapers.length, (index) => _cell(wallpapers[index]));
    }
    if (_failed) {
      final colors = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(Icons.cloud_off_outlined, color: colors.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('壁纸加载失败，请检查网络'),
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            FocusRing(
              radius: 999,
              child: TextButton(
                onPressed: () => _load(force: true),
                child: Text(tr('重试')),
              ),
            ),
          ],
        ),
      );
    }
    // 加载中：六个占位格，高度与真图一致，页面不跳。
    return _grid(6, (_) => _placeholder());
  }

  Widget _grid(int count, Widget Function(int index) cell) {
    return LayoutBuilder(
      builder: (context, box) {
        final columns = box.maxWidth >= 780 ? 6 : 3;
        const gap = 8.0;
        return Column(
          spacing: gap,
          children: [
            for (var start = 0; start < count; start += columns)
              Row(
                spacing: gap,
                children: [
                  for (var index = start; index < start + columns; index++)
                    Expanded(
                      child: index < count
                          ? cell(index)
                          : const SizedBox.shrink(),
                    ),
                ],
              ),
          ],
        );
      },
    );
  }

  Widget _placeholder() {
    final colors = Theme.of(context).colorScheme;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: glassSurface(
            context,
            colors.surfaceContainerHighest,
            alpha: 0.6,
          ),
          shape: smoothShape(AppRadius.item),
        ),
      ),
    );
  }

  Widget _cell(BingWallpaper wallpaper) {
    final colors = Theme.of(context).colorScheme;
    final selected = widget.store.backgroundImage == wallpaper.fileName;
    final applying = _applying == wallpaper.startDate;
    final raw = wallpaper.startDate;
    final date = raw.length == 8
        ? '${raw.substring(0, 4)}-${raw.substring(4, 6)}-${raw.substring(6, 8)}'
        : raw;
    final caption = wallpaper.title.isEmpty
        ? date
        : '$date · ${wallpaper.title}';
    Widget cell = FocusRing(
      radius: AppRadius.item,
      child: Material(
        color: colors.surfaceContainerHighest,
        animationDuration: Duration.zero,
        shape: smoothShape(
          AppRadius.item,
          side: BorderSide(
            color: selected ? colors.primary : Colors.transparent,
            width: 2,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _applying == null ? () => _apply(wallpaper) : null,
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.network(
                  wallpaper.thumbUrl,
                  fit: BoxFit.cover,
                  cacheWidth: 640,
                  loadingBuilder: (_, child, progress) =>
                      progress == null ? child : _placeholder(),
                  errorBuilder: (_, _, _) => Center(
                    child: Icon(
                      Icons.image_not_supported_outlined,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 16, 8, 6),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(alpha: 0.55),
                        ],
                      ),
                    ),
                    child: Text(
                      caption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
                if (selected)
                  Positioned(
                    top: 6,
                    right: 6,
                    child: Icon(
                      Icons.check_circle_rounded,
                      size: 20,
                      color: colors.primary,
                      shadows: const [
                        Shadow(color: Colors.white, blurRadius: 6),
                      ],
                    ),
                  ),
                if (applying)
                  ColoredBox(
                    color: Colors.black.withValues(alpha: 0.35),
                    child: const Center(
                      child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (wallpaper.copyright.isNotEmpty) {
      cell = Tooltip(message: wallpaper.copyright, child: cell);
    }
    return Semantics(selected: selected, button: true, child: cell);
  }
}

/// 自定义背景：选一张本地图片做全局背景，不透明度五档调节。
class _BackgroundSection extends StatefulWidget {
  const _BackgroundSection({required this.store});
  final LocalStore store;

  @override
  State<_BackgroundSection> createState() => _BackgroundSectionState();
}

class _BackgroundSectionState extends State<_BackgroundSection> {
  double? _draftOpacity;
  var _busy = false;

  Future<void> _pick() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await FilePicker.pickFile(type: FileType.image);
      if (file == null) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) throw StateError(tr('图片无法读取'));
      final extension = path.extension(file.name).toLowerCase();
      final name =
          'background${extension.isEmpty ? '.jpg' : extension}';
      final root = widget.store.files.root;
      await root.create(recursive: true);
      final old = widget.store.backgroundImage;
      await File(path.join(root.path, name)).writeAsBytes(bytes, flush: true);
      if (old.isNotEmpty && old != name) {
        try {
          await File(path.join(root.path, old)).delete();
        } catch (_) {}
      }
      await widget.store.setBackgroundImage(name);
      // 同名覆盖时清掉图片缓存，立刻显示新图。
      PaintingBinding.instance.imageCache.clear();
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('背景图设置失败：{0}', [failure]))),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clear() async {
    final old = widget.store.backgroundImage;
    await widget.store.setBackgroundImage('');
    if (old.isNotEmpty) {
      try {
        await File(
          path.join(widget.store.files.root.path, old),
        ).delete();
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final hasImage = store.backgroundImage.isNotEmpty;
    final opacity = _draftOpacity ?? store.backgroundOpacity;
    const opacitySteps = [0.0, 0.25, 0.5, 0.75, 1.0];
    final selectedStep = opacitySteps[(opacity * 4).round().clamp(0, 4)];
    return _Section(
      title: tr('自定义背景'),
      children: [
        if (hasImage)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              // 预览图按显示宽解码、modulate 乘不透明度：
              // 切档重建时不再全尺寸解码 +
              // Opacity saveLayer 拖慢/闪烁。
              child: Image.file(
                File(store.backgroundImagePath),
                height: 110,
                width: double.infinity,
                cacheWidth: 800,
                fit: BoxFit.cover,
                color: Colors.white.withValues(
                  alpha: opacity.clamp(0.05, 1.0),
                ),
                colorBlendMode: BlendMode.modulate,
                errorBuilder: (_, _, _) => const SizedBox(height: 110),
              ),
            ),
          ),
        SettingsTile(
          icon: Icons.image_outlined,
          title: hasImage ? tr('更换背景图') : tr('选择背景图'),
          subtitle: tr('本地图片做全局背景'),
          enabled: !_busy,
          onTap: _busy ? null : _pick,
        ),
        if (hasImage) ...[
          // 图片不透明度五档数值选择（不用滑竿）：存量任意值
          // 选中最接近的一档，点击即生效并持久化。
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr('图片不透明度'),
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: 10),
                Row(
                  spacing: 8,
                  children: [
                    for (final step in opacitySteps)
                      Expanded(
                        child: _MaterialButton(
                          label: '${(step * 100).round()}%',
                          selected: step == selectedStep,
                          onTap: () {
                            setState(() => _draftOpacity = step);
                            saveSetting(
                              context,
                              () => store.setBackgroundOpacity(step),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          SettingsTile(
            icon: Icons.image_not_supported_outlined,
            title: tr('清除背景图'),
            onTap: _clear,
          ),
        ],
      ],
    );
  }
}

class _DesktopIconSection extends StatefulWidget {
  const _DesktopIconSection();

  @override
  State<_DesktopIconSection> createState() => _DesktopIconSectionState();
}

class _DesktopIconSectionState extends State<_DesktopIconSection> {
  int _current = defaultDesktopIconId;
  bool _switching = false;

  @override
  void initState() {
    super.initState();
    currentDesktopIconId().then((id) {
      if (mounted) setState(() => _current = id);
    });
  }

  Future<void> _choose(DesktopIcon icon) async {
    if (_switching || icon.id == _current) return;
    setState(() => _switching = true);
    try {
      await setDesktopIconId(icon.id);
      if (mounted) setState(() => _current = icon.id);
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('桌面图标切换失败：{0}', [failure]))));
      }
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final current = desktopIcons.firstWhere(
      (icon) => icon.id == _current,
      orElse: () => desktopIcons.first,
    );
    return _Section(
      title: tr('桌面图标'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              tr('当前：{0}', [tr(current.label)]),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            spacing: 10,
            children: [
              for (final icon in desktopIcons)
                Expanded(
                  child: _Choice(
                    label: tr(icon.label),
                    selected: icon.id == _current,
                    onTap: () => _choose(icon),
                    preview: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Image.asset(
                        icon.asset,
                        width: 52,
                        height: 52,
                        // 52 逻辑像素的预览按 3x 解码即可，
                        // 不整图（1024 级）解码占缓存。
                        cacheWidth: 156,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => Container(
                          width: 52,
                          height: 52,
                          color: colors.surfaceContainerHighest,
                          child: const Icon(Icons.image_outlined),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (macOSPlatform)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                tr('macOS 切换的是 Dock 图标，Finder 里仍是默认款'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => GroupCard(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 8),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Semantics(
            header: true,
            child: Text(title, style: Theme.of(context).textTheme.titleMedium),
          ),
        ),
      ),
      ...children,
    ],
  );
}

class _Choice extends StatelessWidget {
  const _Choice({
    required this.label,
    required this.selected,
    required this.preview,
    required this.onTap,
  });
  final String label;
  final bool selected;
  final Widget preview;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: FocusRing(
        radius: AppRadius.item,
        child: Material(
          color: selected
              ? glassSurface(
                  context,
                  colors.accentOn(colors.surfaceContainer),
                  alpha: 0.7,
                )
              : Colors.transparent,
          animationDuration: Duration.zero,
          shape: smoothShape(
            AppRadius.item,
            side: BorderSide(
              color: selected ? colors.primary : Colors.transparent,
              width: 1.5,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 10),
              child: Column(
                spacing: 8,
                children: [
                  preview,
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: selected
                          ? colors.primary
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ModePreview extends StatelessWidget {
  const _ModePreview(this.mode);
  final String mode;

  @override
  Widget build(BuildContext context) {
    const light = Color(0xffedf1f7);
    const dark = Color(0xff20232a);
    return LayoutBuilder(
      builder: (context, box) => Container(
        height: (box.maxWidth * .46).clamp(54.0, 120.0),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: Theme.of(context).colorScheme.outlineVariant,
          ),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              mode == 'dark' ? dark : light,
              mode == 'light' ? light : dark,
            ],
            stops: const [.5, .5],
          ),
        ),
        child: CircleAvatar(
          radius: 19,
          backgroundColor: mode == 'dark' ? light : dark,
          foregroundColor: mode == 'dark' ? dark : light,
          child: Icon(switch (mode) {
            'light' => Icons.light_mode_outlined,
            'dark' => Icons.dark_mode_outlined,
            _ => Icons.brightness_auto_outlined,
          }, size: 22),
        ),
      ),
    );
  }
}

class _DockSection extends StatefulWidget {
  const _DockSection({required this.store});

  final LocalStore store;

  @override
  State<_DockSection> createState() => _DockSectionState();
}

class _DockSectionState extends State<_DockSection> {
  int _previewIndex = 0;
  double? _draftOpacity;

  void _save(DockPreferences next) {
    saveSetting(context, () => widget.store.setDockPreferences(next));
  }

  Widget _materials(DockPreferences prefs) {
    final floating = prefs.style == DockStyle.floating;
    Widget option(DockMaterial material, String label) => _MaterialButton(
      label: label,
      selected: prefs.material == material,
      onTap: () {
        setState(() => _draftOpacity = null);
        _save(prefs.copyWith(material: material));
      },
    );

    const gap = 8.0;
    // 移动端胶囊气泡只有毛玻璃材质：磨砂 / 液态玻璃，不提供纯色。
    if (mobilePlatform) {
      return Row(
        children: [
          Expanded(child: option(DockMaterial.frosted, tr('磨砂'))),
          const SizedBox(width: gap),
          Expanded(child: option(DockMaterial.liquidGlass, tr('液态玻璃'))),
        ],
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) => TweenAnimationBuilder<double>(
        tween: Tween(end: floating ? 1.0 : 0.0),
        duration: Motion.of(context, const Duration(milliseconds: 200)),
        curve: Curves.easeOutCubic,
        builder: (context, visibility, child) => Row(
          children: [
            Expanded(child: option(DockMaterial.solid, tr('纯色'))),
            const SizedBox(width: gap),
            Expanded(child: option(DockMaterial.frosted, tr('磨砂'))),
            if (visibility > 0)
              ClipRect(
                child: Align(
                  widthFactor: visibility,
                  alignment: AlignmentDirectional.centerStart,
                  child: Opacity(opacity: visibility, child: child),
                ),
              ),
          ],
        ),
        child: IgnorePointer(
          ignoring: !floating,
          child: ExcludeFocus(
            excluding: !floating,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: gap),
              child: SizedBox(
                width: (constraints.maxWidth - 2 * gap) / 3,
                child: option(DockMaterial.liquidGlass, tr('液态玻璃')),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 移动端预览与实际一致：固定悬浮毛玻璃胶囊，保存时顺带把存的
    // 传统/纯色偏好迁移成胶囊形态。
    final stored = widget.store.dockPreferences;
    final prefs = mobilePlatform ? capsuleDockPreferences(stored) : stored;
    final previewPrefs = _draftOpacity == null
        ? prefs
        : prefs.withOpacity(_draftOpacity!);
    final destinations = [
      NavigationDestination(
        icon: const Icon(Icons.explore_outlined),
        selectedIcon: const Icon(Icons.explore),
        label: tr('点播'),
      ),
      NavigationDestination(
        icon: const Icon(Icons.live_tv_outlined),
        selectedIcon: const Icon(Icons.live_tv_rounded),
        label: tr('直播'),
      ),
      NavigationDestination(
        icon: const Icon(Icons.travel_explore_outlined),
        selectedIcon: const Icon(Icons.travel_explore_rounded),
        label: tr('发现'),
      ),
      NavigationDestination(
        icon: const Icon(Icons.bookmark_border_rounded),
        selectedIcon: const Icon(Icons.bookmark_rounded),
        label: tr('收藏'),
      ),
      NavigationDestination(
        icon: const Icon(Icons.person_outline_rounded),
        selectedIcon: const Icon(Icons.person_rounded),
        label: tr('我的'),
      ),
    ];
    final selectedIndex = _previewIndex.clamp(0, destinations.length - 1);

    return _Section(
      title: tr('底栏'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: _DockPreview(
            preferences: previewPrefs,
            destinations: destinations,
            selectedIndex: selectedIndex,
            onSelected: (index) => setState(() => _previewIndex = index),
          ),
        ),
        // 移动端固定悬浮胶囊，不提供传统全宽底栏选择。
        if (!mobilePlatform)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              spacing: 10,
              children: [
                Expanded(
                  child: _Choice(
                    label: tr('悬浮'),
                    selected: prefs.style == DockStyle.floating,
                    onTap: () =>
                        _save(prefs.copyWith(style: DockStyle.floating)),
                    preview: const _DockStylePreview(DockStyle.floating),
                  ),
                ),
                Expanded(
                  child: _Choice(
                    label: tr('传统'),
                    selected: prefs.style == DockStyle.classic,
                    onTap: () =>
                        _save(prefs.copyWith(style: DockStyle.classic)),
                    preview: const _DockStylePreview(DockStyle.classic),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
          child: _materials(prefs),
        ),
        SliderTile(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          title: tr('不透明度'),
          value: prefs.opacity,
          min: dockOpacityMin,
          max: dockOpacityMax,
          divisions: 100,
          label: (value) => '${(value * 100).round()}%',
          onPreview: (value) => setState(() => _draftOpacity = value),
          onChanged: (value) => _save(prefs.withOpacity(value)),
        ),
        SwitchTile(
          title: tr('滚动时自动收起底栏'),
          subtitle: tr('向下浏览列表时自动隐藏底栏，关闭后始终固定'),
          value: prefs.autoHide,
          onChanged: (value) => _save(prefs.copyWith(autoHide: value)),
        ),
      ],
    );
  }
}

class _DockPreview extends StatelessWidget {
  const _DockPreview({
    required this.preferences,
    required this.destinations,
    required this.selectedIndex,
    required this.onSelected,
  });

  final DockPreferences preferences;
  final List<NavigationDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final cards = [
      (
        const [Color(0xFFFF7A59), Color(0xFFFFB26B)],
        const [Color(0xFF8E3B2E), Color(0xFFB85B3F)],
      ),
      (
        const [Color(0xFF4E89FF), Color(0xFF7FD6FF)],
        const [Color(0xFF284980), Color(0xFF3E6BA3)],
      ),
      (
        const [Color(0xFF56C596), Color(0xFFA7E9AF)],
        const [Color(0xFF29664E), Color(0xFF3B8568)],
      ),
      (
        const [Color(0xFFB36BFF), Color(0xFFFF8EC7)],
        const [Color(0xFF5C338A), Color(0xFF85446C)],
      ),
    ];

    return Container(
      height: 116,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: glassSurface(context, colors.surfaceContainerLow, alpha: 0.7),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                for (final palette in cards)
                  Expanded(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(10),
                        ),
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: dark ? palette.$2 : palette.$1,
                        ),
                      ),
                      child: Align(
                        alignment: const Alignment(0, .25),
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 10),
                          height: 8,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: .35),
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: NavigationDock(
              preview: true,
              preferences: preferences,
              selectedIndex: selectedIndex,
              onSelected: onSelected,
              destinations: destinations,
            ),
          ),
        ],
      ),
    );
  }
}

class _DockStylePreview extends StatelessWidget {
  const _DockStylePreview(this.style);

  final DockStyle style;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final classic = style == DockStyle.classic;
    return Container(
      height: 54,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: glassSurface(context, colors.surfaceContainerLow, alpha: 0.7),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: classic
              ? EdgeInsets.zero
              : const EdgeInsets.fromLTRB(16, 0, 16, 6),
          child: Container(
            height: 14,
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: .28),
              borderRadius: classic ? null : BorderRadius.circular(999),
              border: classic
                  ? Border(
                      top: BorderSide(
                        color: colors.primary.withValues(alpha: .55),
                        width: 1,
                      ),
                    )
                  : Border.all(color: colors.primary.withValues(alpha: .55)),
            ),
          ),
        ),
      ),
    );
  }
}

class _MaterialButton extends StatelessWidget {
  const _MaterialButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: FocusRing(
        radius: AppRadius.item,
        child: Material(
          color: glassSurface(
            context,
            selected
                ? colors.accentOn(colors.surfaceContainer)
                : colors.surfaceContainerLow,
            alpha: 0.65,
          ),
          animationDuration: Duration.zero,
          shape: smoothShape(
            AppRadius.item,
            side: BorderSide(
              color: selected ? colors.primary : colors.outlineVariant,
              width: selected ? 1.5 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: selected ? colors.primary : colors.onSurfaceVariant,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeaderSection extends StatefulWidget {
  const _HeaderSection({required this.store});

  final LocalStore store;

  @override
  State<_HeaderSection> createState() => _HeaderSectionState();
}

class _HeaderSectionState extends State<_HeaderSection> {
  double? _draftOpacity;

  void _save(HeaderPreferences next) {
    saveSetting(context, () => widget.store.setHeaderPreferences(next));
  }

  @override
  Widget build(BuildContext context) {
    final prefs = widget.store.headerPreferences;
    final previewPrefs = _draftOpacity == null
        ? prefs
        : prefs.copyWith(opacity: _draftOpacity);

    return _Section(
      title: tr('顶栏'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: _HeaderPreview(preferences: previewPrefs),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
          child: Row(
            spacing: 8,
            children: [
              for (final option in const [
                (HeaderStyle.solid, '默认'),
                (HeaderStyle.frostedGradient, '渐变磨砂'),
              ])
                Expanded(
                  child: _MaterialButton(
                    label: tr(option.$2),
                    selected: prefs.style == option.$1,
                    onTap: () {
                      setState(() => _draftOpacity = null);
                      _save(prefs.copyWith(style: option.$1));
                    },
                  ),
                ),
            ],
          ),
        ),
        if (prefs.style == HeaderStyle.frostedGradient)
          SliderTile(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
            title: tr('不透明度'),
            value: prefs.opacity,
            min: headerOpacityMin,
            max: headerOpacityMax,
            divisions: 80,
            label: (value) => '${(value * 100).round()}%',
            onPreview: (value) => setState(() => _draftOpacity = value),
            onChanged: (value) => _save(prefs.copyWith(opacity: value)),
          ),
      ],
    );
  }
}

class _HeaderPreview extends StatelessWidget {
  const _HeaderPreview({required this.preferences});

  final HeaderPreferences preferences;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    // 背景图开启时 scaffold 已透明，预览底色取不透明的 surface。
    final surface = colors.surface;
    final dark = colors.brightness == Brightness.dark;
    final frosted = preferences.style == HeaderStyle.frostedGradient;
    final cards = [
      (
        const [Color(0xFFFF7A59), Color(0xFFFFB26B)],
        const [Color(0xFF8E3B2E), Color(0xFFB85B3F)],
      ),
      (
        const [Color(0xFF4E89FF), Color(0xFF7FD6FF)],
        const [Color(0xFF284980), Color(0xFF3E6BA3)],
      ),
      (
        const [Color(0xFF56C596), Color(0xFFA7E9AF)],
        const [Color(0xFF29664E), Color(0xFF3B8568)],
      ),
      (
        const [Color(0xFFB36BFF), Color(0xFFFF8EC7)],
        const [Color(0xFF5C338A), Color(0xFF85446C)],
      ),
    ];

    final bar = SizedBox(
      height: 46,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            Expanded(
              child: Text(
                tr('收藏'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: colors.onSurface,
                ),
              ),
            ),
            Text(
              tr('刷新'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: colors.primary,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              tr('编辑'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: colors.primary,
              ),
            ),
          ],
        ),
      ),
    );

    final grid = Padding(
      padding: EdgeInsets.fromLTRB(10, frosted ? 0 : 8, 10, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          for (final palette in cards)
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: frosted
                      ? const BorderRadius.vertical(bottom: Radius.circular(10))
                      : BorderRadius.circular(10),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: dark ? palette.$2 : palette.$1,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      Container(
                        height: 8,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .38),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      Container(
                        height: 8,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .28),
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    return Container(
      height: 124,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: glassSurface(context, surface, alpha: 0.7),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: frosted
          ? Stack(
              fit: StackFit.expand,
              children: [
                grid,
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: FrostedPageHeader(
                    topInset: 0,
                    opacity: preferences.opacity,
                    feather: 18,
                    child: bar,
                  ),
                ),
              ],
            )
          : Column(
              children: [
                ColoredBox(color: surface, child: bar),
                Expanded(child: grid),
              ],
            ),
    );
  }
}
