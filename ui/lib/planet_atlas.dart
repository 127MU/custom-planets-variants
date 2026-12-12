import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'planet_positions.dart';
import 'catalog_reference.dart';

typedef AtlasRow = Map<String, dynamic>;

Future<List<AtlasRow>> fetchAtlas() async {
  try {
    return await _readAtlas(false);
  } catch (_) {
    return _readAtlas(true);
  }
}

List<AtlasRow> decodeAtlas(Object? document, {required bool backup}) {
  final raw = backup && document is Map ? document['planets'] : document;
  if (raw is! List) throw const FormatException('Missing planets');
  final timestamp = document is Map
      ? DateTime.tryParse(document['fetchedAt'].toString())
      : null;
  final entries = <AtlasRow>[];
  for (final row in raw.whereType<AtlasRow>()) {
    final position = row['position'];
    if (row['index'] is! int ||
        row['name'] is! String ||
        position is! Map ||
        position['x'] is! num ||
        position['y'] is! num) {
      continue;
    }
    final stats = row['statistics'];
    entries.add({
      ...row,
      'players': row['players'] ?? (stats is Map ? stats['playerCount'] : null),
      'snapshot': timestamp?.toLocal().toString().split('.').first,
      'source': backup ? 'HD2-Galatic_war-Map' : 'Helldivers 2 API',
    });
  }
  if (entries.isEmpty) throw const FormatException('Empty map');
  return entries;
}

Future<List<AtlasRow>> _readAtlas(bool backup) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  try {
    return await (() async {
      final request = await client.getUrl(
        backup
            ? Uri.https(
                'jerry114514.github.io',
                '/HD2-Galatic_war-Map/data.json',
              )
            : Uri.https('api.helldivers2.dev', '/api/v1/planets'),
      );
      if (!backup) {
        request.headers.set('X-Super-Client', 'custom-planets-variants');
        request.headers.set(
          'X-Super-Contact',
          'https://github.com/127MU/custom-planets-variants',
        );
      }
      final response = await request.close();
      if (response.statusCode != 200) {
        throw const HttpException('Map unavailable');
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 8388608) {
          throw const FormatException('Map too large');
        }
        bytes.addAll(chunk);
      }
      return decodeAtlas(jsonDecode(utf8.decode(bytes)), backup: backup);
    })().timeout(Duration(seconds: backup ? 9 : 5));
  } finally {
    client.close(force: true);
  }
}

class PlanetAtlas extends StatefulWidget {
  const PlanetAtlas({
    super.key,
    required this.catalog,
    required this.targets,
    required this.english,
    required this.name,
    this.fetch = fetchAtlas,
    this.effectNames = const {},
  });
  final ValueNotifier<List<AtlasRow>> catalog;
  final List<AtlasRow> targets;
  final Map<int, String> effectNames;
  final bool english;
  final Future<List<AtlasRow>> Function()? fetch;
  final String Function(AtlasRow) name;
  @override
  State<PlanetAtlas> createState() => _PlanetAtlasState();
}

class _PlanetAtlasState extends State<PlanetAtlas> {
  final camera = TransformationController();
  final search = TextEditingController();
  final online = <int, AtlasRow>{};
  final positions = <int, Offset>{...planetPositions};
  final sectors = <int, String>{...planetSectors};
  List<(int, int)> links = supplyRoutes;
  String? refreshed;
  bool loading = false;
  @override
  void initState() {
    super.initState();
    if (widget.fetch != null) refresh();
  }

  Future<void> refresh() async {
    loading = true;
    try {
      final data = await widget.fetch!();
      if (!mounted) return;
      final fresh = <int, AtlasRow>{};
      final coords = <int, Offset>{};
      final areas = <int, String>{};
      final edges = <(int, int)>{};
      for (final row in data) {
        final id = row['index'], p = row['position'], title = row['name'];
        if (id is! int ||
            id < 0 ||
            id > 10000 ||
            p is! Map ||
            title is! String ||
            title.trim().isEmpty ||
            p['x'] is! num ||
            p['y'] is! num) {
          continue;
        }
        final pos = Offset(p['x'].toDouble(), p['y'].toDouble());
        if (!pos.isFinite || pos.dx.abs() > 2 || pos.dy.abs() > 2) continue;
        fresh[id] = {
          'id': id,
          'name': title,
          'native': title,
          for (final key in [
            'source',
            'snapshot',
            'players',
            'currentOwner',
            'activeEffects',
          ])
            key: row[key],
        };
        if (pos != Offset.zero || id == 0) coords[id] = pos;
        if (row['sector'] is String) areas[id] = row['sector'];
        if (row['waypoints'] is List) {
          for (final other in (row['waypoints'] as List).whereType<int>()) {
            if (other != id) {
              edges.add((math.min(id, other), math.max(id, other)));
            }
          }
        }
      }
      if (coords.isEmpty) return;
      online.addAll(fresh);
      positions.removeWhere((id, _) => fresh.containsKey(id));
      positions.addAll(coords);
      sectors.addAll(areas);
      if (data.every((r) => r['waypoints'] is List) &&
          fresh.length >= planetPositions.length) {
        links = edges.toList();
      }
      final now = DateTime.now();
      refreshed =
          '${now.hour.toString().padLeft(2, "0")}:${now.minute.toString().padLeft(2, "0")}';
    } catch (_) {
      // Keep the bundled coordinates and localized catalog usable offline.
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  String ownerName(String value) => switch (value) {
    'Humans' => t('超级地球', 'Super Earth'),
    'Automaton' || 'Automatons' => t('机器人', 'Automatons'),
    'Terminids' => t('终结族', 'Terminids'),
    'Illuminate' => t('光能者', 'Illuminate'),
    _ => value,
  };
  String? faction;
  int? selected;
  int filter = 0;
  bool routes = true;
  String t(String zh, String en) => widget.english ? en : zh;
  @override
  void dispose() {
    camera.dispose();
    search.dispose();
    super.dispose();
  }

  Offset? position(AtlasRow? plan, int id) {
    final p = plan?['position'];
    if (plan?['dormant'] == true &&
        p is Map &&
        p['x'] is num &&
        p['y'] is num) {
      final point = Offset(p['x'].toDouble(), p['y'].toDouble());
      if (point.isFinite && point.dx.abs() <= 2 && point.dy.abs() <= 2) {
        return point;
      }
    }
    return positions[id];
  }

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(18),
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: 1120,
      height: 760,
      child: ValueListenableBuilder<List<AtlasRow>>(
        valueListenable: widget.catalog,
        builder: (context, rows, _) {
          final plans = {for (final p in widget.targets) p['planet'] as int: p};
          final all = {...online, for (final p in rows) p['id'] as int: p};
          for (final id in plans.keys) {
            all.putIfAbsent(id, () => {'id': id});
          }
          final query = search.text.trim().toLowerCase().replaceFirst(
            RegExp(r'^#'),
            '',
          );
          final sameNames = <String, List<int>>{};
          for (final entry in online.entries) {
            final key = (entry.value['native'] as String).trim().toUpperCase();
            if (positions.containsKey(entry.key)) {
              (sameNames[key] ??= []).add(entry.key);
            }
          }
          final matches = all.keys.where((id) {
            final row = all[id]!;
            if (faction != null && online[id]?['currentOwner'] != faction) {
              return false;
            }
            if (filter == 1 && !plans.containsKey(id) ||
                filter == 2 && plans[id]?['dormant'] != true) {
              return false;
            }
            return [
              id,
              row['name'],
              row['native'],
              row['englishName'],
              row['aliases'],
              sectors[id],
              if (biomeByPlanet[id] case final key?) ...[
                key,
                biomeName(key, true),
                biomeName(key, false),
              ],
            ].whereType<Object>().join(' ').toLowerCase().contains(query);
          }).toList();
          final points = <int, Offset>{};
          for (final id in matches) {
            final pos = position(plans[id], id);
            if (pos != null) points[id] = pos;
          }
          final chosen = matches.contains(selected)
              ? selected
              : matches.length == 1
              ? matches.first
              : null;
          final colors = Theme.of(context).colorScheme;
          String name(int id) =>
              all[id]!['name'] == null && plans[id]?['dormant'] == true
              ? t('休眠星 #$id', 'Dormant #$id')
              : widget.name(all[id]!);
          void pick(int id) => setState(() => selected = id);
          void edit(int id) => Navigator.pop(context, id);
          void reset() {
            camera.value = Matrix4.identity();
          }

          Future<void> details(int id) async {
            final pos = position(plans[id], id);
            final status = online[id];
            final active = status?['activeEffects'];
            final publicEffects = active is List
                ? active.whereType<int>().toSet()
                : null;
            final nearby =
                <int>{
                  if (plans[id]?['dormant'] != true)
                    for (final (a, b) in links)
                      if (a == id || b == id) a == id ? b : a,
                }..removeWhere(
                  (n) => !all.containsKey(n) || plans[n]?['dormant'] == true,
                );
            final neighbor = await showDialog<int>(
              context: context,
              builder: (ctx) => AlertDialog(
                scrollable: true,
                title: Text(name(id)),
                content: SizedBox(
                  width: 420,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '#$id · ${sectors[id] ?? t("星区未知", "Unknown sector")}',
                      ),
                      const SizedBox(height: 12),
                      if (biomeByPlanet[id] case final biome?)
                        Text(
                          '${t("生态", "Biome")} · ${biomeName(biome, widget.english)}',
                        ),
                      Text(
                        pos == null
                            ? t('坐标待确认', 'Position unconfirmed')
                            : 'X  ${pos.dx.toStringAsFixed(4)}    Y  ${pos.dy.toStringAsFixed(4)}',
                      ),
                      if (biomeByPlanet.containsKey(id))
                        TextButton.icon(
                          icon: const Icon(Icons.landscape_outlined),
                          label: Text(t('查看同生态星球', 'Find similar planets')),
                          onPressed: () => Navigator.pop(ctx, -1),
                        ),
                      if (plans.containsKey(id))
                        Text(
                          plans[id]?['enabled'] == true
                              ? t('方案已启用', 'Plan enabled')
                              : t('方案已暂停', 'Plan paused'),
                        ),
                      if (status != null) ...[
                        const Divider(height: 28),
                        Text(
                          t('公开战况', 'Public war status'),
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                        if (status['source'] case final String source)
                          Text(
                            [
                              source,
                              if (status['snapshot'] != null)
                                status['snapshot'],
                            ].join(' · '),
                            style: Theme.of(ctx).textTheme.bodySmall,
                          ),
                        const SizedBox(height: 8),
                        if (status['currentOwner'] case final String owner)
                          Text('${t("控制方", "Owner")} · ${ownerName(owner)}'),
                        if (status['players'] case final int players)
                          Text('${t("玩家人数", "Players")} · $players'),
                        if (publicEffects != null) ...[
                          const SizedBox(height: 8),
                          Text(t('公开效果', 'Reported effects')),
                          if (publicEffects.isEmpty)
                            Text(t('暂无记录', 'None reported')),
                          Wrap(
                            spacing: 6,
                            children: [
                              for (final effect in publicEffects)
                                Chip(
                                  label: Text(
                                    widget.effectNames[effect] ?? '#$effect',
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                      const Divider(height: 28),
                      Text(
                        t('补给线相邻星球', 'Connected planets'),
                        style: Theme.of(ctx).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      if (nearby.isEmpty)
                        Text(t('当前资料没有记录相邻星球。', 'No connections recorded.')),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final n in nearby)
                            ActionChip(
                              label: Text(name(n)),
                              onPressed: () => Navigator.pop(ctx, n),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(t('关闭', 'Close')),
                  ),
                ],
              ),
            );
            if (!mounted || neighbor == null) return;
            reset();
            setState(() {
              faction = null;
              filter = 0;
              if (neighbor == -1) {
                search.text = biomeName(biomeByPlanet[id]!, widget.english);
                selected = id;
              } else {
                search.clear();
                selected = neighbor;
              }
            });
          }

          final factions =
              online.values
                  .map((row) => row['currentOwner'])
                  .whereType<String>()
                  .toSet()
                  .toList()
                ..sort();
          final list = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: search,
                onChanged: (_) {
                  reset();
                  setState(() => selected = null);
                },
                decoration: InputDecoration(
                  hintText: t('名称、编号、星区或生态', 'Name, ID, sector or biome'),
                  prefixIcon: const Icon(Icons.search),
                  isDense: true,
                  suffixIcon: search.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear),
                          onPressed: () {
                            search.clear();
                            reset();
                            setState(() => selected = null);
                          },
                        ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                children: [
                  if (factions.isNotEmpty)
                    PopupMenuButton<String>(
                      tooltip: t('按控制方筛选', 'Filter by owner'),
                      icon: Icon(
                        faction == null
                            ? Icons.filter_alt_outlined
                            : Icons.filter_alt,
                      ),
                      onSelected: (value) {
                        reset();
                        setState(() {
                          faction = value.isEmpty ? null : value;
                          selected = null;
                        });
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: '',
                          child: Text(t('全部阵营', 'All factions')),
                        ),
                        for (final value in factions)
                          CheckedPopupMenuItem(
                            value: value,
                            checked: faction == value,
                            child: Text(ownerName(value)),
                          ),
                      ],
                    ),
                  if (faction != null)
                    InputChip(
                      label: Text(ownerName(faction!)),
                      onDeleted: () => setState(() => faction = null),
                    ),
                  for (final i in [0, 1, 2])
                    ChoiceChip(
                      showCheckmark: false,
                      label: Text(
                        [
                          t('全部', 'All'),
                          t('有方案', 'Planned'),
                          t('休眠星', 'Dormant'),
                        ][i],
                      ),
                      selected: filter == i,
                      onSelected: (_) {
                        reset();
                        setState(() => filter = i);
                      },
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Expanded(
                child: matches.isEmpty
                    ? Center(
                        child: Text(
                          filter == 2
                              ? t('没有匹配的休眠星方案', 'No matching dormant plans')
                              : t('没有匹配的星球', 'No matches'),
                        ),
                      )
                    : ListView.builder(
                        key: ValueKey((query, filter)),
                        itemCount: matches.length,
                        itemBuilder: (context, i) {
                          final id = matches[i];
                          return ListTile(
                            dense: true,
                            selected: chosen == id,
                            selectedTileColor: colors.secondaryContainer,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            title: Text(
                              name(id),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '#$id${!points.containsKey(id)
                                  ? t(' · 坐标待确认', ' · Unlocated')
                                  : plans[id]?['dormant'] == true
                                  ? t(' · 休眠星', ' · Dormant')
                                  : plans.containsKey(id)
                                  ? t(' · 已有方案', ' · Planned')
                                  : ''}',
                            ),
                            onTap: () {
                              reset();
                              pick(id);
                            },
                            trailing: IconButton(
                              tooltip: t('编辑方案', 'Edit plan'),
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              onPressed: () => edit(id),
                            ),
                          );
                        },
                      ),
              ),
            ],
          );
          final map = ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: ColoredBox(
              color: const Color(0xff101f30),
              child: LayoutBuilder(
                builder: (context, c) {
                  final size = c.biggest;
                  final center = size.center(Offset.zero);
                  final extent = points.values.fold<double>(
                    1,
                    (r, p) => math.max(r, math.max(p.dx.abs(), p.dy.abs())),
                  );
                  final radius = math.max(1.0, size.shortestSide / 2 - 20);
                  final mapped = {
                    for (final e in points.entries)
                      e.key:
                          center +
                          Offset(e.value.dx, -e.value.dy) * (radius / extent),
                  };
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      InteractiveViewer(
                        transformationController: camera,
                        maxScale: 8,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapUp: (event) {
                            final near = mapped.keys
                                .where(
                                  (id) =>
                                      (mapped[id]! - event.localPosition)
                                          .distance <
                                      14 / camera.value.getMaxScaleOnAxis(),
                                )
                                .toList();
                            near.sort(
                              (a, b) => (mapped[a]! - event.localPosition)
                                  .distance
                                  .compareTo(
                                    (mapped[b]! - event.localPosition).distance,
                                  ),
                            );
                            if (near.isNotEmpty) pick(near.first);
                          },
                          child: CustomPaint(
                            key: const ValueKey("atlas-surface"),
                            painter: _Stars(
                              mapped,
                              plans,
                              chosen,
                              radius,
                              routes,
                              links,
                            ),
                          ),
                        ),
                      ),
                      IgnorePointer(
                        child: CustomPaint(
                          painter: _Names(
                            camera,
                            mapped,
                            {for (final id in mapped.keys) id: name(id)},
                            plans.keys.toSet(),
                            chosen,
                          ),
                        ),
                      ),
                      Positioned(
                        right: 8,
                        top: 56,
                        child: IconButton.filledTonal(
                          tooltip: routes
                              ? t('隐藏补给线', 'Hide supply lines')
                              : t('显示补给线', 'Show supply lines'),
                          icon: Icon(
                            routes ? Icons.route : Icons.route_outlined,
                          ),
                          onPressed: () => setState(() => routes = !routes),
                        ),
                      ),
                      Positioned(
                        right: 8,
                        top: 8,
                        child: IconButton.filledTonal(
                          tooltip: t('重置视图', 'Reset view'),
                          icon: const Icon(Icons.center_focus_strong),
                          onPressed: reset,
                        ),
                      ),
                      Positioned(
                        left: 12,
                        top: 12,
                        right: 56,
                        child: IgnorePointer(
                          child: Text(
                            loading
                                ? t('正在更新星图…', 'Refreshing…')
                                : refreshed == null
                                ? t(
                                    '离线星图 · 滚轮缩放，拖动平移',
                                    'Offline map · Scroll to zoom, drag to pan',
                                  )
                                : t(
                                    online.values.first['snapshot'] != null
                                        ? '备用快照 · ${online.values.first['snapshot']}'
                                        : '$refreshed 已更新 · 滚轮缩放，拖动平移',
                                    online.values.first['snapshot'] != null
                                        ? 'Snapshot · ${online.values.first['snapshot']}'
                                        : 'Updated $refreshed · Scroll to zoom, drag to pan',
                                  ),
                            style: const TextStyle(
                              color: Color(0xffc2d6e8),
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: 12,
                        bottom: 8,
                        child: IgnorePointer(
                          child: Row(
                            children: [
                              for (final item in [
                                (0xffbed3eb, t('普通', 'Planet')),
                                (0xff62e5b1, t('有方案', 'Planned')),
                                (0xffffb967, t('休眠星', 'Dormant')),
                              ]) ...[
                                Icon(
                                  Icons.circle,
                                  size: 8,
                                  color: Color(item.$1),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  item.$2,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(width: 12),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          );
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        t('星图', 'Map'),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: t('生态资料库', 'Biome library'),
                      icon: const Icon(Icons.landscape_outlined),
                      onPressed: () async {
                        final key = await showDialog<String>(
                          context: context,
                          builder: (_) => _BiomeLibrary(
                            english: widget.english,
                            sameNames: sameNames,
                          ),
                        );
                        if (!mounted || key == null) return;
                        reset();
                        setState(() {
                          selected = null;
                          filter = 0;
                          faction = null;
                          search.text = biomeName(key, widget.english);
                        });
                      },
                    ),
                    TextButton.icon(
                      onPressed: () => Navigator.pop(context, -1),
                      icon: const Icon(Icons.add_location_alt_outlined),
                      label: Text(t('添加休眠星', 'Add dormant planet')),
                    ),
                    const CloseButton(),
                  ],
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, c) {
                      final narrow = c.maxWidth < 640;
                      return Flex(
                        direction: narrow ? Axis.vertical : Axis.horizontal,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: map),
                          const SizedBox(width: 14, height: 10),
                          SizedBox(
                            width: narrow ? null : 298,
                            height: narrow
                                ? math.min(238, c.maxHeight * .56)
                                : null,
                            child: list,
                          ),
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        chosen == null
                            ? t('选择星球查看方案', 'Select a planet')
                            : '${name(chosen)}  ·  #$chosen${sectors[chosen] == null ? '' : '  ·  ${sectors[chosen]}'}${biomeByPlanet[chosen] == null ? '' : '  ·  ${biomeName(biomeByPlanet[chosen]!, widget.english)}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: t('星球资料', 'Planet details'),
                      icon: const Icon(Icons.info_outline),
                      onPressed: chosen == null ? null : () => details(chosen),
                    ),
                    FilledButton.icon(
                      onPressed: chosen == null ? null : () => edit(chosen),
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      label: Text(
                        plans.containsKey(chosen)
                            ? t('编辑方案', 'Edit plan')
                            : t('创建方案', 'Create plan'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class _Stars extends CustomPainter {
  _Stars(
    this.points,
    this.plans,
    this.selected,
    this.radius,
    this.routes,
    this.links,
  );
  final bool routes;
  final List<(int, int)> links;
  final Map<int, Offset> points;
  final Map<int, AtlasRow> plans;
  final int? selected;
  final double radius;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final grid = Paint()
      ..color = const Color(0xff294054)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .7;
    for (int i = 1; i <= 5; i++) {
      canvas.drawCircle(center, radius * i / 5, grid);
    }
    for (int i = 0; i < 12; i++) {
      canvas.drawLine(
        center,
        center + Offset.fromDirection(i * math.pi / 6, radius),
        grid,
      );
    }
    if (routes) {
      final line = Paint();
      for (final (a, b) in links) {
        final from = points[a], to = points[b];
        if (from == null ||
            to == null ||
            plans[a]?['dormant'] == true ||
            plans[b]?['dormant'] == true) {
          continue;
        }
        final adjacent = selected == a || selected == b;
        line.color = adjacent
            ? const Color(0xff86e8e1)
            : const Color(0x665884a1);
        line.strokeWidth = adjacent ? 1.8 : .8;
        canvas.drawLine(from, to, line);
      }
    }
    final dot = Paint();
    for (final e in points.entries) {
      dot.color = plans[e.key]?['dormant'] == true
          ? const Color(0xffffb967)
          : plans.containsKey(e.key)
          ? const Color(0xff62e5b1)
          : const Color(0xffbed3eb);
      canvas.drawCircle(e.value, plans.containsKey(e.key) ? 4.8 : 3, dot);
    }
    final here = points[selected];
    if (here != null) {
      canvas.drawCircle(
        here,
        9,
        grid
          ..color = Colors.white
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_Stars old) => true;
}

class _Names extends CustomPainter {
  _Names(this.camera, this.points, this.names, this.plans, this.selected)
    : super(repaint: camera);
  final TransformationController camera;
  final Map<int, Offset> points;
  final Map<int, String> names;
  final Set<int> plans;
  final int? selected;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = camera.value.getMaxScaleOnAxis();
    final screen = {
      for (final e in points.entries)
        e.key: MatrixUtils.transformPoint(camera.value, e.value),
    };
    final occupied = <Rect>[
      Rect.fromLTWH(0, 0, size.width, 36),
      Rect.fromLTWH(0, size.height - 30, size.width, 30),
      Rect.fromLTWH(size.width - 58, 0, 58, 108),
    ];
    final ids = <int>{?selected, ...plans, 0, ...points.keys};
    final bounds = Offset.zero & size;
    for (final id in ids) {
      final p = screen[id];
      if (p == null || !bounds.contains(p)) continue;
      final active = selected == id;
      final text = TextPainter(
        text: TextSpan(
          text: names[id],
          style: TextStyle(
            fontFamily: 'Microsoft YaHei UI',
            fontSize: active ? 14 : 11.5,
            color: active ? Colors.white : const Color(0xffdeebfa),
            shadows: const [Shadow(blurRadius: 4, color: Colors.black)],
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: math.max(1, math.min(165, size.width - 16)));
      final gap = (active ? 11 : 5) * scale + 3;
      for (final at in [
        Offset(p.dx - text.width / 2, p.dy - gap - text.height),
        Offset(p.dx - text.width / 2, p.dy + gap),
        Offset(p.dx + gap, p.dy - text.height / 2),
        Offset(p.dx - gap - text.width, p.dy - text.height / 2),
      ]) {
        final rect = (at & text.size).inflate(3);
        if (!bounds.contains(rect.topLeft) ||
            !bounds.contains(rect.bottomRight) ||
            occupied.any((r) => r.overlaps(rect))) {
          continue;
        }
        if (!active &&
            screen.values.any((point) => rect.inflate(2).contains(point))) {
          continue;
        }
        occupied.add(
          rect.inflate(
            active
                ? 4
                : scale < 1.5
                ? 6
                : 2,
          ),
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(5)),
          Paint()
            ..color = active
                ? const Color(0xff21637a)
                : const Color(0xbb101f30),
        );
        text.paint(canvas, at);
        break;
      }
      text.dispose();
    }
  }

  @override
  bool shouldRepaint(_Names old) => true;
}

class _BiomeLibrary extends StatefulWidget {
  const _BiomeLibrary({required this.english, required this.sameNames});
  final Map<String, List<int>> sameNames;
  final bool english;
  @override
  State<_BiomeLibrary> createState() => _BiomeLibraryState();
}

class _BiomeLibraryState extends State<_BiomeLibrary> {
  bool archive = false;
  String query = '';
  @override
  Widget build(BuildContext context) {
    final en = widget.english;
    final items = unlocatedRecords
        .where(
          (r) =>
              '${r.$1} ${r.$2} ${biomeName(r.$3, true)} ${biomeName(r.$3, false)}'
                  .toLowerCase()
                  .contains(query),
        )
        .toList();
    return AlertDialog(
      title: Text(en ? 'Biome library' : '生态资料库'),
      content: SizedBox(
        width: 470,
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<bool>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(
                  value: false,
                  label: Text(en ? 'Biomes' : '按生态查找'),
                ),
                ButtonSegment(
                  value: true,
                  label: Text(en ? 'Unmapped' : '未定位资料'),
                ),
              ],
              selected: {archive},
              onSelectionChanged: (v) => setState(() {
                archive = v.first;
                query = '';
              }),
            ),
            const SizedBox(height: 12),
            if (archive) ...[
              Text(
                en
                    ? 'Archive numbers are not game IDs. These records have no confirmed map position.'
                    : '资料序号不是游戏编号。这些记录没有可靠坐标，仅供查阅。',
              ),
              TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: en ? 'Name, record or biome' : '搜索名称、资料序号或生态',
                ),
                onChanged: (v) =>
                    setState(() => query = v.trim().toLowerCase()),
              ),
              Expanded(
                child: items.isEmpty
                    ? Center(child: Text(en ? 'No matches' : '没有匹配的资料'))
                    : ListView.builder(
                        itemCount: items.length,
                        itemBuilder: (_, i) {
                          final row = items[i];
                          final same =
                              widget.sameNames[row.$2.trim().toUpperCase()] ??
                              const <int>[];
                          return ListTile(
                            isThreeLine: same.isNotEmpty,
                            title: Text(
                              row.$2.isEmpty
                                  ? (en ? 'Unnamed' : '未命名')
                                  : row.$2,
                            ),
                            subtitle: Text(
                              '${en ? "Record" : "资料"} ${row.$1} · ${biomeName(row.$3, en)}${same.isEmpty
                                      ? ''
                                      : '\n${en ? "Same name in public data" : "公开目录同名星球"} · #${same.join(", #")}'}',
                            ),
                          );
                        },
                      ),
              ),
            ] else
              Expanded(
                child: ListView(
                  children: [
                    for (final key in biomes.keys)
                      ListTile(
                        title: Text(biomeName(key, en)),
                        trailing: Text(
                          '${biomeByPlanet.values.where((k) => k == key).length}  ›',
                        ),
                        onTap: () => Navigator.pop(context, key),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(en ? 'Close' : '关闭'),
        ),
      ],
    );
  }
}
