import 'package:cpv/planet_atlas.dart';
import 'dart:convert';
import 'dart:async';
import 'package:cpv/main.dart';
import 'package:cpv/updates.dart';
import 'package:cpv/core.dart';
import 'package:cpv/expressive_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart' hide matches;
import 'dart:io';
import 'package:flutter/services.dart';

class FakeCore implements CpvApi {
  List<dynamic> targets = [];
  final Json settings = {
    'language': 'zh',
    'theme': 'light',
    'material': 'frosted',
    'opacity': .76,
    'accent': 0,
    'useSystemProxy': false,
  };
  final Json state = {'active': false, 'ready': false, 'status': 'Ready'};
  Json inventory = {'enabled': true, 'items': [], 'customization': []};
  final Json catalog = {
    'planets': [
      {'id': 64, 'name': '生化斯坦', 'englishName': 'CYBERSTAN'},
    ],
    'effects': [
      {
        'id': 1431,
        'name': '强酸变种',
        'englishName': 'CAUSTIC STRAIN',
        'groupKey': 'enemies',
        'experimental': true,
      },
      {
        'id': 1346,
        'name': '燃烧加特林',
        'englishName': 'INCENDIARY GATLING',
        'groupKey': 'variants',
        'experimental': false,
      },
    ],
  };
  Json get initial => {
    'settings': settings,
    'state': state,
    'catalog': catalog,
    'targets': targets,
  };
  @override
  Future<dynamic> call(String method, [Json args = const {}]) async {
    switch (method) {
      case 'state':
        return state;
      case 'catalog':
        return catalog;
      case 'settings':
        settings.addAll(args);
        return settings;
      case 'inventory_preview':
        if (args.isNotEmpty) inventory = args;
        return inventory;
      case 'restore_backup':
        targets = [
          {'planet': 64, 'effects': <int>[], 'enabled': false},
        ];
        return targets;
      case 'save_target':
        targets = [args['target']];
        return targets;
      default:
        return true;
    }
  }

  @override
  Future<void> close() async {}
}

class DelayedCertificateCore extends FakeCore {
  final certificate = Completer<dynamic>();
  @override
  Future<dynamic> call(String method, [Json args = const {}]) =>
      method == 'install_certificate'
      ? certificate.future
      : super.call(method, args);
}

void main() {
  test('bundled effects have bilingual descriptions', () {
    final catalog = jsonDecode(
      File('../assets/war_catalog.json').readAsStringSync(),
    );
    final patches =
        jsonDecode(File('../assets/effect_overrides.json').readAsStringSync())
            as Json;
    final rows = <String, Json>{
      for (final row in catalog['effects']) row['id'].toString(): row as Json,
    };
    patches.forEach((id, patch) {
      rows[id] = {...?rows[id], ...patch as Json};
    });
    for (final entry in rows.entries) {
      final row = entry.value;
      final details = row['stratagemDetails'];
      for (final text in [
        details?['zh'] ?? row['description'],
        details?['en'] ?? row['englishDescription'],
      ]) {
        expect(
          text is String && text.trim().isNotEmpty,
          isTrue,
          reason: entry.key,
        );
      }
    }
  });

  testWidgets('effect directory searches and resizes', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 850));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final rows = jsonDecode(
      File('../assets/war_catalog.json').readAsStringSync(),
    )['effects'];
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    Widget page() => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: 'Microsoft YaHei UI'),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(20),
          child: EffectDirectory(
            effects: rows.cast<Json>(),
            english: false,
            refreshing: false,
            onRefresh: () async {},
            surface: (child) => Card(
              child: Padding(padding: const EdgeInsets.all(12), child: child),
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('previews/effect-directory.png'),
    );
    final field = find.byType(TextField);
    await tester.enterText(field, '#1431');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('effect-1431')), findsOneWidget);
    expect(find.byKey(const ValueKey('effect-1346')), findsNothing);
    await tester.binding.setSurfaceSize(const Size(540, 700));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('effect-1431')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('复制编号'), findsOneWidget);
    Navigator.of(tester.element(find.byTooltip('复制编号'))).pop();
    await tester.pumpAndSettle();
    await tester.enterText(field, 'zzz-no-results');
    await tester.pumpAndSettle();
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });

  testWidgets('color picker synchronizes HEX, RGB and transparency', (
    tester,
  ) async {
    Color? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showDialog<Color>(
              context: context,
              builder: (_) => const CustomThemeColorDialog(
                initial: Color(0xff1778ff),
                english: true,
              ),
            ),
            child: const Text('Choose'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Choose'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '#33CC66');
    await tester.pump();
    expect(tester.widget<TextField>(fields.at(2)).controller!.text, '204');
    await tester.enterText(fields.at(1), '64');
    await tester.pump();
    expect(tester.widget<TextField>(fields.at(0)).controller!.text, '#40CC66');
    await tester.tap(find.bySemanticsLabel('Color opacity'));
    await tester.pump();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();
    expect(ExpressiveTheme.hex(result!), '#40CC66');
    expect(result!.a, closeTo(.5, .01));
  });

  setUpAll(() async {
    final sdk = Platform.environment['FLUTTER_ROOT'];
    if (sdk != null) {
      final icons = File(
        '$sdk/bin/cache/artifacts/material_fonts/materialicons-regular.otf',
      );
      if (icons.existsSync()) {
        await (FontLoader('MaterialIcons')..addFont(
              Future.value(ByteData.sublistView(icons.readAsBytesSync())),
            ))
            .load();
      }
    }
    final path = File('C:/Windows/Fonts/msyh.ttc');
    if (path.existsSync()) {
      final font = FontLoader('Microsoft YaHei UI')
        ..addFont(Future.value(ByteData.sublistView(path.readAsBytesSync())));
      await font.load();
    }
  });
  test('bilingual name and ID search', () {
    final row = {
      'id': 1431,
      'name': '强酸变种',
      'englishName': 'CAUSTIC STRAIN',
      'aliases': ['bugs_acid'],
    };
    expect(matches(row, '强酸'), isTrue);
    expect(matches(row, 'caustic'), isTrue);
    expect(matches(row, '1431'), isTrue);
    expect(matches(row, 'bugs_acid'), isTrue);
    expect(matches(row, 'other'), isFalse);
  });

  testWidgets('plan search supports both languages, IDs and reset', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore()
      ..targets = [
        {'planet': 64, 'effects': <int>[], 'enabled': true},
        {'planet': 65, 'effects': <int>[], 'enabled': false},
      ];
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('plan-search'));
    for (final query in ['生化', 'cyberstan', '#64']) {
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(find.text('生化斯坦'), findsOneWidget);
      expect(find.text('已暂停'), findsNothing);
    }
    await tester.enterText(search, '65');
    await tester.pumpAndSettle();
    expect(find.text('已暂停'), findsOneWidget);
    await tester.tap(find.text('已启用  1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('没有匹配的方案，查看全部'));
    await tester.pumpAndSettle();
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('生化斯坦'), findsOneWidget);
    expect(core.targets.length, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('settings selection survives resizing', (tester) async {
    tester.view.physicalSize = const Size(740, 710);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.tap(find.byIcon(Icons.tune_rounded));
    await tester.pumpAndSettle();
    final menu = find.byKey(const ValueKey('settings-menu'));
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('诊断与日志'));
    await tester.pumpAndSettle();
    for (final width in [1280.0, 740.0]) {
      tester.view.physicalSize = Size(width, 710);
      await tester.pumpAndSettle();
      expect(menu, width == 740 ? findsOneWidget : findsNothing);
      expect(find.text('运行诊断'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('restore requires confirmation and clears filters', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore()
      ..targets = [
        {'planet': 65, 'effects': <int>[], 'enabled': true},
      ];
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('plan-search')), '65');
    await tester.tap(find.text('已启用  1'));
    await tester.pumpAndSettle();
    for (final choice in ['取消', '确认']) {
      await tester.tap(find.byTooltip('恢复上一版方案'));
      await tester.pumpAndSettle();
      expect(core.targets.single['planet'], 65);
      await tester.tap(find.text(choice));
      await tester.pumpAndSettle();
    }
    expect(find.text('生化斯坦'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('auto-open uses one icon in both states', (tester) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.pumpAndSettle();
    final chip = find.widgetWithText(FilterChip, '自动开放');
    for (final enabled in [false, true, false]) {
      final current = tester.widget<FilterChip>(chip);
      expect(current.showCheckmark, isFalse);
      expect(current.selected, enabled);
      expect(
        (current.avatar as Icon).icon,
        enabled ? Icons.check_rounded : Icons.auto_mode,
      );
      if (enabled || core.settings['openDormantPlanets'] == null) {
        await tester.tap(chip);
        await tester.pumpAndSettle();
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('legacy card images do not change planet cards', (tester) async {
    tester.view.physicalSize = const Size(900, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore()
      ..targets = [
        {'planet': 64, 'effects': <int>[], 'enabled': true},
        {'planet': 65, 'effects': <int>[], 'enabled': true},
      ];
    core.settings['cardImages'] = {
      '64': 'missing-64.png',
      '65': 'missing-65.png',
    };
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('卡片封面'), findsNothing);
    expect(core.settings['cardImages'], {
      '64': 'missing-64.png',
      '65': 'missing-65.png',
    });
    expect(core.targets.length, 2);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'armory keeps weapon selections across searches and saves bulk mode',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final core = FakeCore();
      core.inventory['remove'] = [2112173638];
      await tester.runAsync(
        () => rootBundle.loadString('assets/armory_catalog.json'),
      );
      await tester.pumpWidget(
        CpvApp(core: core, initial: core.initial, nativeWindow: false),
      );
      await tester.tap(find.byIcon(Icons.inventory_2_outlined));
      await tester.pumpAndSettle();
      final weaponButton = find.widgetWithText(FilledButton, '选武器');
      for (
        var attempt = 0;
        attempt < 20 &&
            tester.widget<FilledButton>(weaponButton).onPressed == null;
        attempt++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(tester.widget<FilledButton>(weaponButton).onPressed, isNotNull);
      expect(find.text('隐藏的物品 ID'), findsNothing);
      await tester.ensureVisible(weaponButton);
      await tester.tap(find.text('选武器'));
      await tester.pumpAndSettle();
      final weaponSearch = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(weaponSearch, 'FAF-14');
      await tester.pumpAndSettle();
      expect(find.textContaining('仅查看，需通过战略配备使用'), findsOneWidget);
      expect(
        tester
            .widget<CheckboxListTile>(find.byType(CheckboxListTile))
            .onChanged,
        isNull,
      );
      await tester.enterText(weaponSearch, '切变');
      await tester.pumpAndSettle();
      await tester.tap(find.text('LAS-22 切变'));
      await tester.pumpAndSettle();
      await tester.enterText(weaponSearch, 'AR-23');
      await tester.pumpAndSettle();
      await tester.tap(find.text('AR-23 解放者'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认选择（2）'));
      await tester.pumpAndSettle();
      expect(find.text('LAS-22 切变、AR-23 解放者'), findsOneWidget);
      await tester.tap(find.text('解锁所有武器'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('保存方案'));
      await tester.tap(find.text('保存方案'));
      await tester.pumpAndSettle();
      expect((core.inventory['items'] as List).map((row) => row['mixId']), [
        2112173638,
        2852344585,
      ]);
      expect(core.inventory['unlockAllWeapons'], true);
      expect(core.inventory.containsKey('remove'), isFalse);
      await tester.ensureVisible(find.text('浏览配件'));
      await tester.tap(find.text('浏览配件'));
      await tester.pumpAndSettle();
      final search = find.byType(TextField).last;
      await tester.enterText(search, '4倍瞄具');
      await tester.pumpAndSettle();
      expect(find.text('4 倍瞄具'), findsOneWidget);
      await tester.enterText(search, 'COMBAT SCOPE 4x');
      await tester.pumpAndSettle();
      expect(find.text('4 倍瞄具'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test('heartbeat alone does not rebuild the workspace', () {
    expect(
      stateFingerprint({
        'active': true,
        'health': {'updated': 1, 'rewrites': 0},
      }),
      stateFingerprint({
        'active': true,
        'health': {'updated': 2, 'rewrites': 0},
      }),
    );
    expect(
      stateFingerprint({
        'active': true,
        'health': {'updated': 1, 'rewrites': 0},
      }),
      isNot(
        stateFingerprint({
          'active': true,
          'health': {'updated': 2, 'rewrites': 1},
        }),
      ),
    );
  });
  testWidgets(
    'planet creation, filtered effect selection and language switch',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final core = FakeCore();
      await tester.pumpWidget(
        CpvApp(core: core, initial: core.initial, nativeWindow: false),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加星球'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'cyberstan');
      await tester.pumpAndSettle();
      await tester.tap(find.text('生化斯坦'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '强酸');
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).last);
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(find.byType(Checkbox).last).value, isTrue);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();
      expect(core.targets, isEmpty);
      expect(tester.widget<Checkbox>(find.byType(Checkbox).last).value, isTrue);
      await tester.tap(find.text('保存方案'));
      await tester.pumpAndSettle();
      expect(core.targets.single['effects'], [1431]);
      expect(find.text('生化斯坦'), findsOneWidget);
      await tester.tap(find.text('EN'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Planet plans'), findsAtLeastNWidgets(1));
      expect(core.settings['language'], 'en');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('temporary stratagem warning allows saving multiple entries', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Json? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlanetEditor(
            target: {
              'planet': 1,
              'effects': [1129, 1143],
              'enabled': true,
            },
            effects: const [
              {'id': 1129, 'effectType': 32, 'name': '战备 A'},
              {'id': 1143, 'effectType': 32, 'name': '战备 B'},
            ],
            planets: const [],
            en: false,
            onSave: (draft) async {
              saved = draft;
            },
          ),
        ),
      ),
    );
    expect(find.textContaining('游戏内的临时配发战备有数量限制'), findsOneWidget);
    await tester.tap(find.text('保存方案'));
    await tester.pumpAndSettle();
    expect(saved?['effects'], [1129, 1143]);
    await tester.pumpWidget(const SizedBox());
  });
  test(
    'public atlas backup retains timestamp, owner and effect identifiers',
    () {
      final rows = decodeAtlas({
        'fetchedAt': '2026-12-12T08:10:00Z',
        'planets': [
          {
            'index': 7,
            'name': 'ZEA RUGOSIA',
            'position': {'x': .2, 'y': .3},
            'currentOwner': 'Humans',
            'players': 22,
            'activeEffects': [1400, 1401],
          },
          {'index': 8, 'name': 'Incomplete'},
        ],
      }, backup: true);
      expect(rows.single['snapshot'], isNotNull);
      expect(rows.single['players'], 22);
      expect(rows.single['currentOwner'], 'Humans');
      expect(rows.single['activeEffects'], [1400, 1401]);
      expect(
        () => decodeAtlas({'planets': []}, backup: true),
        throwsFormatException,
      );
    },
  );
  testWidgets('atlas refreshes once per open and falls back offline', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final catalog = ValueNotifier<List<Json>>([
      {'id': 0, 'name': '超级地球'},
    ]);
    addTearDown(catalog.dispose);
    int calls = 0;
    for (final pass in [1, 2]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlanetAtlas(
              key: ValueKey(pass),
              catalog: catalog,
              targets: const [],
              english: false,
              name: (row) => row['name'],
              fetch: () async {
                calls++;
                if (pass == 2) throw const SocketException('Offline');
                return [
                  {
                    'index': 999,
                    'name': 'Sample',
                    'position': {'x': 0.3, 'y': 0.4},
                    'sector': 'Test',
                    'currentOwner': 'Humans',
                    'players': 22,
                    'activeEffects': [1400],
                    'waypoints': [],
                  },
                ];
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('超级地球'), findsOneWidget);
      expect(find.text('Sample'), pass == 1 ? findsOneWidget : findsNothing);
      expect(find.textContaining(pass == 1 ? '已更新' : '离线星图'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Test');
      await tester.pumpAndSettle();
      if (pass == 1) {
        await tester.tap(find.byTooltip('星球资料'));
        await tester.pumpAndSettle();
        expect(find.text('玩家人数 · 22'), findsOneWidget);
        expect(find.text('#1400'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
      }
      expect(calls, pass);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('atlas selects planets and reopens dormant plans', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    final snapshot = jsonDecode(
      File('../assets/war_catalog.json').readAsStringSync(),
    );
    core.catalog['planets'] = snapshot['planets'];
    core.targets = [
      {
        'planet': 999,
        'enabled': true,
        'effects': <int>[1431],
        'dormant': true,
        'position': {'x': 0.22, 'y': -0.6},
      },
    ];
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('星图'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('atlas-surface')));
    await tester.pumpAndSettle();
    expect(find.textContaining('超级地球  ·  #0'), findsOneWidget);
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(Dialog),
      matchesGoldenFile('previews/atlas.png'),
    );
    await tester.tap(find.byTooltip('星球资料'));
    await tester.pumpAndSettle();
    expect(find.text('补给线相邻星球'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '#7');
    await tester.pumpAndSettle();
    await tester.tap(
      find
          .descendant(of: find.byType(Dialog), matching: find.byType(ListTile))
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('星球资料'));
    await tester.pumpAndSettle();
    await tester.tap(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(ActionChip),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining(' ·  #178'), findsOneWidget);
    await tester.tap(find.byTooltip('生态资料库'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('未定位资料'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'MERIDIAN IIa');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'MERIDIAN IIa'), findsOneWidget);
    await tester.tap(find.text('按生态查找'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('沙漠'));
    await tester.pumpAndSettle();
    expect(find.text('沙漠'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '#999');
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑方案'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 32  个效果'), findsOneWidget);
    await tester.tap(find.byTooltip('预览修改'));
    await tester.pumpAndSettle();
    expect(find.text('暂无修改'), findsOneWidget);
    await tester.tap(find.text('返回编辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(core.targets.single['planet'], 999);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('plan templates preview, cancel, merge, replace and validate', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1050, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    final target = {
      'planet': 64,
      'effects': <int>[1431, 1373],
      'enabled': true,
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlanetEditor(
            target: target,
            templates: [
              {
                'planet': 65,
                'effects': [1431, 1346],
              },
              {
                'planet': 66,
                'effects': [1374],
              },
              {'planet': 67, 'effects': List.generate(33, (i) => 2000 + i)},
            ],
            effects: [
              ...List<Json>.from(core.catalog['effects']),
              {'id': 1374, 'name': '风暴 II'},
            ],
            planets: List<Json>.from(core.catalog['planets']),
            en: false,
          ),
        ),
      ),
    );
    Future<void> tap(Finder f) async {
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    Future<void> choose(int id) async {
      await tap(find.byTooltip('套用方案模板'));
      await tap(find.text('#$id'));
    }

    await choose(66);
    expect(find.text('存在多个风暴等级，请先调整天气。'), findsOneWidget);
    await tap(find.text('取消').last);
    await choose(67);
    expect(find.text('合计超过 32 个效果，请调整选择。'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '应用到草稿'))
          .onPressed,
      isNull,
    );
    await tap(find.text('取消').last);
    expect(find.text('未保存'), findsNothing);
    await choose(65);
    await tap(find.text('应用到草稿'));
    expect(find.text('3 / 32  个效果'), findsOneWidget);
    await choose(65);
    await tap(find.text('替换效果'));
    await tap(find.text('应用到草稿'));
    expect(find.text('2 / 32  个效果'), findsOneWidget);
    expect(target['effects'], [1431, 1373]);
    expect(find.text('未保存'), findsOneWidget);
  });
  testWidgets('planet editor previews and persistent filters', (tester) async {
    tester.view.physicalSize = const Size(780, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ExpressiveTheme.build(
          ExpressiveTheme.seeds[1],
          Brightness.light,
          'tonalSpot',
        ),
        home: Scaffold(
          body: PlanetEditor(
            target: const {
              'planet': 64,
              'effects': <int>[1431],
              'enabled': true,
              'campaign': true,
              'campaign_type': 3,
            },
            effects: List<Json>.from(core.catalog['effects']),
            planets: List<Json>.from(core.catalog['planets']),
            en: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> preview(String name) async {
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('previews/editor-$name.png'),
      );
    }

    await preview('effects');
    await tester.tap(find.byTooltip('快捷筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('终结族变种'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'caustic_strain');
    await tester.pumpAndSettle();
    expect(find.text('强酸变种'), findsOneWidget);
    await tester.tap(find.byTooltip('快捷筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部效果'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '强酸');
    for (final item in [('星球设置', 'operations'), ('天气', 'weather')]) {
      await tester.tap(find.text(item.$1));
      await tester.pumpAndSettle();
      await preview(item.$2);
    }
    await tester.tap(find.text('效果'));
    await tester.pumpAndSettle();
    expect(find.text('强酸'), findsOneWidget);
    expect(find.byType(Checkbox), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'unknown-search');
    await tester.pumpAndSettle();
    await tester.tap(find.text('没有匹配的效果，重置筛选'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
    expect(find.text('未保存'), findsNothing);
  });

  testWidgets('weather preserves unrelated effects and only one storm', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlanetEditor(
            target: {
              'planet': 1,
              'effects': [1346],
              'enabled': true,
            },
            effects: const [],
            planets: const [],
            en: true,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Weather'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exostorm I'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 32  effects'), findsOneWidget);
    await tester.tap(find.text('Exostorm II · Experimental'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 32  effects'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('certificate actions align and diagnostics retain icon widgets', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    await tester.pumpWidget(
      CpvApp(core: core, initial: core.initial, nativeWindow: false),
    );
    await tester.tap(find.byIcon(Icons.cable_rounded));
    await tester.pumpAndSettle();
    final y = tester.getCenter(find.text('生成证书')).dy;
    expect((tester.getCenter(find.text('安装信任')).dy - y).abs(), lessThan(1));
    expect((tester.getCenter(find.text('移除信任')).dy - y).abs(), lessThan(1));
    await tester.tap(find.byIcon(Icons.tune_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('诊断与日志').first);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('运行诊断'),
      500,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.byIcon(Icons.fact_check_outlined), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(OutlinedButton, '导出诊断日志'),
        matching: find.byIcon(Icons.download),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('昼夜、傍晚'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'certificate authorization progress remains until the request finishes',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final core = DelayedCertificateCore();
      core.state['certificateExists'] = true;
      await tester.pumpWidget(
        CpvApp(core: core, initial: core.initial, nativeWindow: false),
      );
      await tester.tap(find.byIcon(Icons.cable_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('安装信任'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('安装本机证书'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      core.certificate.completeError(Exception('已取消 Windows 授权'));
      await tester.pumpAndSettle();
      expect(find.text('安装本机证书'), findsNothing);
      expect(find.textContaining('已取消 Windows 授权'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'about shows author and repository and update prompt contains release notes and mirror downloads',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final core = FakeCore();
      final updates = UpdateClient(
        fetch: (uri) async {
          if (uri.host == 'api.github.com') {
            throw const FormatException('blocked GitHub');
          }
          return {
            'schema': 1,
            'repository': projectRepository,
            'version': '2.0.3',
            'asset': 'CPV_2.0.3.exe',
            'notes': '修复更新日志',
            'sha256': '',
          };
        },
      );
      await tester.pumpWidget(
        CpvApp(
          core: core,
          initial: core.initial,
          nativeWindow: false,
          updates: updates,
          version: '2.0.2',
        ),
      );
      await tester.tap(find.byIcon(Icons.tune_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关于与更新').first);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('检查更新'),
        500,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('作者: 127MU'), findsOneWidget);
      expect(find.text(projectUri.toString()), findsOneWidget);
      await tester.ensureVisible(find.text('检查更新'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查更新'));
      await tester.pumpAndSettle();
      expect(find.text('发现新版本 2.0.3'), findsOneWidget);
      expect(find.text('修复更新日志'), findsOneWidget);
      expect(find.text('GitHub 下载'), findsOneWidget);
      expect(find.text('镜像 1 下载'), findsOneWidget);
      expect(find.text('镜像 2 下载'), findsOneWidget);
      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('responsive pages and expressive appearance previews', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = FakeCore();
    core.settings['animations'] = false;
    core.targets = [
      {
        'planet': 64,
        'effects': [1431, 1346],
        'enabled': true,
        'campaign': true,
      },
    ];
    await tester.pumpWidget(
      CpvApp(
        core: core,
        initial: core.initial,
        nativeWindow: false,
        version: '2.0.1',
      ),
    );
    await tester.pumpAndSettle();
    // Image decoding can complete after pumpAndSettle in a cold test process.
    // Wait for the logo before capturing the preview in both isolated and full runs.
    await tester.runAsync(
      () => precacheImage(
        const AssetImage('assets/cpv.png'),
        tester.element(find.byType(Image).first),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      (tester.widget<GridView>(find.byType(GridView)).gridDelegate
              as SliverGridDelegateWithFixedCrossAxisCount)
          .crossAxisCount,
      4,
    );
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('previews/01-plans-light.png'),
    );
    for (final icon in [
      Icons.auto_awesome_mosaic_outlined,
      Icons.cable_rounded,
      Icons.tune_rounded,
    ]) {
      await tester.tap(find.byIcon(icon));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await tester.scrollUntilVisible(
      find.text('卡片样式'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('卡片样式'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('实色'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('液态玻璃'), findsNothing);
    await tester.tap(find.text('实色'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('颜色模式'),
      -500,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色').last);
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('previews/02-appearance-dark.png'),
    );
    tester.view.physicalSize = const Size(900, 650);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byIcon(Icons.dashboard_outlined));
    await tester.pumpAndSettle();
    expect(
      (tester.widget<GridView>(find.byType(GridView)).gridDelegate
              as SliverGridDelegateWithFixedCrossAxisCount)
          .crossAxisCount,
      3,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
