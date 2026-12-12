import 'package:flutter/material.dart';

class PlanTemplates extends StatefulWidget {
  const PlanTemplates({
    super.key,
    required this.english,
    required this.current,
    required this.templates,
    required this.names,
    required this.effects,
  });
  final bool english;
  final Set<int> current;
  final Map<int, Set<int>> templates;
  final Map<int, String> names, effects;
  @override
  State<PlanTemplates> createState() => _PlanTemplatesState();
}

class _PlanTemplatesState extends State<PlanTemplates> {
  int? source;
  bool replace = false;
  String query = '';
  String t(String zh, String en) => widget.english ? en : zh;
  String label(int id) => widget.names[id] ?? '#$id';
  @override
  Widget build(BuildContext context) {
    final candidates = widget.templates.keys
        .where((id) => '${label(id)} #$id'.toLowerCase().contains(query))
        .toList();
    final original = widget.current;
    final incoming = widget.templates[source] ?? const <int>{};
    final unknown = incoming.difference(widget.effects.keys.toSet());
    final result = <int>{if (!replace) ...original, ...incoming};
    final added = result.difference(original),
        removed = original.difference(result);
    final invalid =
        result.length > 32 ||
        unknown.difference(original).isNotEmpty ||
        result.intersection({1373, 1374, 1375}).length > 1;
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(t('套用方案模板', 'Use plan template')),
      content: SizedBox(
        width: 480,
        height: 410,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              t(
                '只复制效果和天气。星球、启用状态和作战设置保持不变。保存后才生效。',
                'Copy effects and weather only. Planet, enabled status and operations stay unchanged. Save to commit.',
              ),
            ),
            const SizedBox(height: 12),
            if (source == null) ...[
              TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: t(
                    '搜索已有方案名称或编号',
                    'Search saved plans by name or ID',
                  ),
                ),
                onChanged: (v) =>
                    setState(() => query = v.trim().toLowerCase()),
              ),
              Expanded(
                child: candidates.isEmpty
                    ? Center(child: Text(t('没有匹配的方案', 'No matching plans')))
                    : ListView(
                        children: [
                          for (final id in candidates)
                            ListTile(
                              title: Text(label(id)),
                              subtitle: Text(
                                '#$id · ${widget.templates[id]!.length} ${t("个效果", "effects")}',
                              ),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => setState(() => source = id),
                            ),
                        ],
                      ),
              ),
            ] else ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.arrow_back),
                title: Text(
                  label(source!),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => setState(() {
                  source = null;
                  query = '';
                  replace = false;
                }),
              ),
              SegmentedButton<bool>(
                segments: [
                  ButtonSegment(value: false, label: Text(t('合并去重', 'Merge'))),
                  ButtonSegment(value: true, label: Text(t('替换效果', 'Replace'))),
                ],
                selected: {replace},
                onSelectionChanged: (v) => setState(() => replace = v.first),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: ListView(
                  children: [
                    Text(
                      '${result.length} / 32   ·   +${added.length}   −${removed.length}',
                    ),
                    if (result.length > 32)
                      Text(
                        t('合计超过 32 个效果，请调整选择。', 'Exceeds the 32-effect limit.'),
                        style: TextStyle(color: colors.error),
                      ),
                    if (unknown.difference(original).isNotEmpty)
                      Text(
                        t(
                          '模板含当前目录未收录的效果，无法套用。',
                          'Template contains unknown effects.',
                        ),
                        style: TextStyle(color: colors.error),
                      ),
                    if (result.intersection({1373, 1374, 1375}).length > 1)
                      Text(
                        t(
                          '存在多个风暴等级，请先调整天气。',
                          'Multiple storm levels conflict.',
                        ),
                        style: TextStyle(color: colors.error),
                      ),
                    if (added.isEmpty && removed.isEmpty)
                      Text(t('没有变化', 'No changes')),
                    for (final id in [...added, ...removed])
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          added.contains(id)
                              ? Icons.add_circle_outline
                              : Icons.remove_circle_outline,
                        ),
                        title: Text(widget.effects[id] ?? '#$id'),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('取消', 'Cancel')),
        ),
        if (source != null)
          FilledButton(
            onPressed: invalid || added.isEmpty && removed.isEmpty
                ? null
                : () => Navigator.pop(context, result),
            child: Text(t('应用到草稿', 'Apply to draft')),
          ),
      ],
    );
  }
}
