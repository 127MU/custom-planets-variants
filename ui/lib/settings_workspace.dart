import 'package:flutter/material.dart';

class SettingsWorkspace extends StatelessWidget {
  const SettingsWorkspace({
    super.key,
    required this.english,
    required this.selected,
    required this.onSelected,
    required this.child,
  });

  final bool english;
  final int selected;
  final ValueChanged<int> onSelected;
  final Widget child;

  static const sections = [
    ('语言与外观', 'Language & appearance', Icons.palette_outlined),
    ('背景与视频', 'Background & video', Icons.wallpaper_outlined),
    ('界面与动画', 'Interface & motion', Icons.tune),
    ('主题方案', 'Theme presets', Icons.bookmarks_outlined),
    ('诊断与日志', 'Diagnostics & logs', Icons.monitor_heart_outlined),
    ('关于与更新', 'About & updates', Icons.info_outline),
  ];

  String label(int index) => english ? sections[index].$2 : sections[index].$1;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final width = (english ? 240.0 : 188.0) * scale.clamp(1, 1.6);
    Widget group(String name) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
      child: Text(
        name,
        style: theme.textTheme.labelMedium?.copyWith(
          color: colors.onSurfaceVariant,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
    Widget entry(int index) {
      final current = selected == index;
      return Semantics(
        selected: current,
        child: ListTile(
          dense: true,
          minTileHeight: 48,
          horizontalTitleGap: 10,
          minLeadingWidth: 20,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          leading: Icon(sections[index].$3, size: 20),
          title: Text(
            label(index),
            style: TextStyle(
              fontSize: 14,
              fontWeight: current ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
          selected: current,
          selectedColor: colors.onSecondaryContainer,
          selectedTileColor: colors.secondaryContainer,
          onTap: () {
            if (!current) onSelected(index);
          },
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < width + 520;
        final menu = compact
            ? Material(
                color: colors.surfaceContainer,
                borderRadius: BorderRadius.circular(16),
                child: PopupMenuButton<int>(
                  key: const ValueKey('settings-menu'),
                  tooltip: english ? 'Settings sections' : '选择设置分类',
                  position: PopupMenuPosition.under,
                  initialValue: selected,
                  onSelected: onSelected,
                  itemBuilder: (_) => [
                    for (var i = 0; i < sections.length; i++)
                      PopupMenuItem(
                        value: i,
                        child: Row(
                          children: [
                            Icon(sections[i].$3, size: 20),
                            const SizedBox(width: 12),
                            Expanded(child: Text(label(i))),
                          ],
                        ),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      children: [
                        Icon(sections[selected].$3, size: 20),
                        const SizedBox(width: 12),
                        Expanded(child: Text(label(selected))),
                        const Icon(Icons.expand_more),
                      ],
                    ),
                  ),
                ),
              )
            : SizedBox(
                width: width,
                child: SingleChildScrollView(
                  primary: false,
                  child: Material(
                    color: colors.surfaceContainer.withValues(alpha: .88),
                    borderRadius: BorderRadius.circular(22),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          group(english ? 'Personalization' : '个性化'),
                          for (var i = 0; i < 4; i++) entry(i),
                          const Divider(height: 16, indent: 16, endIndent: 16),
                          group(english ? 'Support' : '帮助与维护'),
                          entry(4),
                          entry(5),
                        ],
                      ),
                    ),
                  ),
                ),
              );
        return Flex(
          direction: compact ? Axis.vertical : Axis.horizontal,
          crossAxisAlignment: compact
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.start,
          children: [
            menu,
            const SizedBox(width: 18, height: 12),
            Expanded(child: child),
          ],
        );
      },
    );
  }
}
