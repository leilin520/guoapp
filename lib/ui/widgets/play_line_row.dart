import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../models.dart';

/// 详情页播放源（线路）行：列出全部播放源，探活结果（速度/不可用）
/// 跟在名字后面，可用的已按速度排在前面、不可用的在最后。
class PlayLineRow extends StatelessWidget {
  const PlayLineRow({
    super.key,
    required this.lines,
    required this.selected,
    required this.probeOf,
    required this.onSelected,
    this.titleSize = 15,
  });

  final List<PlayLine> lines;
  final int selected;
  final LineProbeResult? Function(PlayLine line) probeOf;
  final ValueChanged<int> onSelected;
  final double titleSize;

  @override
  Widget build(BuildContext context) {
    if (lines.length < 2) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          tr('播放源'),
          style: TextStyle(
            fontSize: titleSize,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 8,
              children: [
                for (var i = 0; i < lines.length; i++)
                  _chip(context, colors, i),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _chip(BuildContext context, ColorScheme colors, int index) {
    final line = lines[index];
    final probe = probeOf(line);
    final isSelected = index == selected;
    final failed = probe?.failed == true;
    final foreground = isSelected
        ? colors.onPrimary
        : failed
        ? colors.onSurfaceVariant.withValues(alpha: .55)
        : colors.onSurface;
    return Material(
      color: isSelected
          ? colors.primary
          : colors.surfaceContainerHighest.withValues(alpha: .72),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () => onSelected(index),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              if (probe?.probing == true)
                SizedBox.square(
                  dimension: 11,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.6,
                    color: foreground,
                  ),
                )
              else if (failed)
                Icon(Icons.cloud_off_rounded, size: 13, color: foreground)
              else if (probe?.ok == true)
                Icon(Icons.bolt_rounded, size: 13, color: foreground),
              Text(
                line.name.isEmpty ? tr('播放源 {0}', [index + 1]) : line.name,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                  color: foreground,
                ),
              ),
              if (probe != null)
                Text(
                  probe.label,
                  style: TextStyle(
                    fontSize: 11,
                    color: foreground.withValues(alpha: .78),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
