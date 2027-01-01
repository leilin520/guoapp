import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../models.dart';

/// 混合源「阅读」分类的文本阅读页（lei 2027-01-02）：
/// 正文优先 drama.content（去 HTML 标签），没有就显示简介；
/// 附带图片在正文后纵向展示。
class TextReaderPage extends StatelessWidget {
  const TextReaderPage({super.key, required this.drama});
  final Drama drama;

  String get _body {
    final raw = drama.content.trim().isNotEmpty
        ? drama.content
        : drama.description;
    return raw
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), '\n\n')
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final body = _body;
    return Scaffold(
      appBar: AppBar(title: Text(drama.title, maxLines: 1)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
        children: [
          Text(
            drama.title,
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w700,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 16),
          if (body.isEmpty)
            Text(tr('该内容暂时没有可读的正文'))
          else
            SelectableText(
              body,
              style: theme.textTheme.bodyLarge?.copyWith(height: 1.8),
            ),
          for (final image in drama.images) ...[
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.network(image, fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const SizedBox.shrink()),
            ),
          ],
        ],
      ),
    );
  }
}
