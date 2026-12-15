import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'expressive_theme.dart';
import 'interaction_motion.dart';
import 'startup_view.dart';
import 'settings_workspace.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:window_manager/window_manager.dart';

import 'package:url_launcher/url_launcher.dart';
import 'package:video_player_win/video_player_win.dart';
import 'updates.dart';
import 'core.dart';
import 'diagnostics.dart';
import 'planet_catalog.dart';
import 'planet_atlas.dart';
import 'catalog_reference.dart';
import 'plan_templates.dart';
import 'version.dart';
import 'wallpaper_library.dart';
import 'theme_preferences.dart';

part 'effect_directory.dart';

typedef Json = Map<String, dynamic>;
int stablePlanColumns(double width, int? previous) {
  const thresholds = [420.0, 660.0, 900.0];
  const margin = 20.0;
  if (previous == null) {
    return 1 + thresholds.where((value) => width >= value).length;
  }
  var columns = previous.clamp(1, 4);
  while (columns < 4 && width >= thresholds[columns - 1] + margin) {
    columns++;
  }
  while (columns > 1 && width < thresholds[columns - 2] - margin) {
    columns--;
  }
  return columns;
}

bool stableWideLayout(double width, bool? previous) => previous == null
    ? width >= 960
    : previous
    ? width >= 940
    : width >= 980;
bool isNightHour(int hour, int day, int night) => day == night
    ? false
    : day < night
    ? hour < day || hour >= night
    : hour >= night && hour < day;
String recordName(Json row, bool english) =>
    (english
            ? row['englishName'] ?? row['native'] ?? row['name']
            : row['name'] ?? row['englishName'])
        ?.toString() ??
    '#${row['id']}';
bool matches(Json row, String query) =>
    query.trim().isEmpty ||
    ['id', 'name', 'englishName', 'native', 'aliases', 'reference_note']
        .map((k) => row[k] ?? '')
        .join(' ')
        .toLowerCase()
        .contains(query.trim().toLowerCase());

String stateFingerprint(Json value) {
  final health = {...(value['health'] as Map? ?? {})}..remove('updated');
  return jsonEncode({...value, 'health': health});
}

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final elapsed = Stopwatch()..start();
  runApp(const StartupView());
  final diagnostics = Diagnostics.initialize(
    detailed:
        arguments.contains('--diagnostic') ||
        Platform.environment['CPV_DIAGNOSTICS'] == '1',
  );
  FlutterError.onError = (details) {
    Diagnostics.record('flutter_error', {
      'error': details.exceptionAsString(),
      'stack': details.stack?.toString(),
    }, force: true);
    FlutterError.presentError(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    Diagnostics.record('unhandled_error', {
      'error': error.toString(),
      'stack': stack.toString(),
    }, force: true);
    return false;
  };
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        size: Size(1280, 800),
        minimumSize: Size(900, 620),
        center: true,
        title: '自定义星球和变种',
        titleBarStyle: TitleBarStyle.hidden,
      ),
      () async {
        await windowManager.show();
        await windowManager.focus();
      },
    );
  }
  await diagnostics;
  await WidgetsBinding.instance.endOfFrame;
  Diagnostics.record('startup_view', {'ms':elapsed.elapsedMilliseconds});
  try {
    final core = await CpvCore.start();
    Diagnostics.record('core_started', {'ms':elapsed.elapsedMilliseconds});
    final data = Map<String, dynamic>.from(await core.call('bootstrap'));
    runApp(CpvApp(core: core, initial: data));
    WidgetsBinding.instance.addPostFrameCallback((_){
      Diagnostics.record('workspace_frame',{'ms':elapsed.elapsedMilliseconds});
    });
  } catch (e) {
    Diagnostics.record('startup_failed', {'error': e.toString()}, force: true);
    await Diagnostics.flush();
    runApp(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(40),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SelectableText(
                    '启动失败 / Unable to start\n\n${Diagnostics.safe(e.toString())}',
                  ),
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    icon: const Icon(Icons.download),
                    label: const Text('导出诊断日志 / Export diagnostic log'),
                    onPressed: () async {
                      final file = await getSaveLocation(
                        suggestedName: 'CPV-startup-diagnostics.json',
                      );
                      if (file != null) {
                        await Diagnostics.exportStartup(
                          file.path,
                          e.toString(),
                        );
                      }
                    },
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

class CpvApp extends StatefulWidget {
  const CpvApp({
    super.key,
    required this.core,
    required this.initial,
    this.nativeWindow = true,
    this.updates,
    this.version,
  });
  final CpvApi core;
  final Json initial;
  final bool nativeWindow;
  final UpdateClient? updates;

  /// 发行包清单里的版本；缺省时从可执行文件同级的 `manifest.json` 读取。
  /// 测试可以显式注入。
  final String? version;
  @override
  State<CpvApp> createState() => _CpvAppState();
}

class _CpvAppState extends State<CpvApp>
    with WidgetsBindingObserver, WindowListener, TickerProviderStateMixin {
  late Json settings, state;
  late List<Json> targets, effects;
  late final ValueNotifier<List<Json>> planetCatalog;
  List<Json> get planets => planetCatalog.value;
  late final String currentVersion;
  int page = 0;
  double pageDirection = 1;
  int? planColumns;
  bool? wideLayout;
  int settingsCategory = 0;
  int settingsRevision = 0;
  bool working = false, polling = false;
  bool checkingUpdates = false;
  bool refreshingEffects = false;
  UpdateInfo? latestUpdate;
  bool updateFailed = false;
  String query = '';
  Timer? timer, saveTimer, startupVideo, startupUpdate, startupCatalog;
  Timer? appearanceTimer;
  bool windowMinimized = false, gameRunning = false, checkingGame = false;
  Future<void>? closing;
  bool destroyingWindow = false;
  ui.Image? backgroundImage;
  WinVideoPlayerController? backgroundVideo;
  String? backgroundVideoError;
  double? frostPreview;
  int backgroundRevision = 0;
  bool loadingBackground = false;
  final workspace = GlobalKey();
  final themeControl = GlobalKey();
  final themeToggle = GlobalKey();
  final backgroundControl = GlobalKey();
  final backgroundClearControl = GlobalKey();
  final videoControl = GlobalKey();
  final workshopControl = GlobalKey();
  late final AnimationController themeReveal;
  late final AnimationController wallpaperReveal;
  WinVideoPlayerController? outgoingVideo;
  ui.Image? outgoingWallpaper;
  bool wallpaperTransitionActive = false;
  Offset wallpaperOrigin = Offset.zero;
  ui.Image? previousTheme;
  Offset revealOrigin = Offset.zero;
  bool capturingTheme = false;
  bool videoPausedForReveal = false;
  final messenger = GlobalKey<ScaffoldMessengerState>();
  final navigator = GlobalKey<NavigatorState>();
  bool get en =>
      settings['language'] == 'en' ||
      (settings['language'] == 'system' &&
          ui.PlatformDispatcher.instance.locale.languageCode != 'zh');
  String t(String zh, String english) => en ? english : zh;
  String get title => t('自定义星球和变种', 'Custom Planets & Variants');
  bool get dark => settings['scheduledTheme'] == true
      ? isNightHour(
          DateTime.now().hour,
          settings['dayHour'] as int? ?? 7,
          settings['nightHour'] as int? ?? 19,
        )
      : settings['theme'] == 'dark' ||
            settings['theme'] == 'system' &&
                WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                    Brightness.dark;
  static const imageTypes = [
    XTypeGroup(
      label: 'Images',
      extensions: ['png', 'jpg', 'jpeg', 'webp', 'bmp'],
    ),
  ];
  Color? wallpaperSeed;
  double get customColorOpacity =>
      (settings['customColorOpacity'] as num? ?? 1.0).toDouble();
  String get colorSource => settings['colorSource'] as String? ?? 'preset';
  String get palette => settings['palette'] as String? ?? 'expressive';
  int get presetIndex => (settings['accent'] as num? ?? 0).toInt().clamp(0, 3);
  Color? get customColor =>
      ExpressiveTheme.parseColor(settings['customColor'] as String? ?? '');
  Color get seed =>
      switch (colorSource) {
        'custom' => Color.alphaBlend(
          (customColor ?? ExpressiveTheme.seeds[presetIndex]).withValues(
            alpha: customColorOpacity,
          ),
          ExpressiveTheme.seeds[presetIndex],
        ),
        'wallpaper' => wallpaperSeed,
        _ => null,
      } ??
      ExpressiveTheme.seeds[presetIndex];
  Color get accent => appTheme.colorScheme.primary;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    themeReveal =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 340),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed) clearPreviousTheme();
        });
    wallpaperReveal =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 500),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed) clearOutgoingWallpaper();
        });
    currentVersion = widget.version ?? readReleaseVersion();
    if (widget.nativeWindow && Platform.isWindows) {
      windowManager.addListener(this);
      windowManager.setPreventClose(true);
    }
    settings = Json.from(widget.initial['settings']);
    if (settings['material'] == 'liquid') settings['material'] = 'frosted';
    final initialVideo = settings['backgroundVideo'];
    final initialImage = settings['backgroundImage'];
    final initialRevision = backgroundRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || initialRevision != backgroundRevision) return;
      if (initialVideo is String) {
        startupVideo = Timer(const Duration(milliseconds: 350), () {
          if (!mounted || closing != null || initialRevision != backgroundRevision || loadingBackground) return;
          unawaited(loadVideo(initialVideo, revision: initialRevision));
        });
      } else if (initialImage is String) {
        unawaited(loadBackground(initialImage));
      }
    });
    Diagnostics.enabled = settings['diagnostics'] == true;
    state = Json.from(widget.initial['state']);
    targets = rows(widget.initial['targets']);
    effects = rows(widget.initial['catalog']['effects']);
    planetCatalog = ValueNotifier(rows(widget.initial['catalog']['planets']));
    timer = Timer.periodic(const Duration(seconds: 1), (_) => poll());
    appearanceTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (settings['scheduledTheme'] == true && mounted) setState(() {});
      checkVideoPlayback();
    });
    if (widget.nativeWindow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        startupUpdate = Timer(const Duration(milliseconds: 850), () {
          if (mounted && closing == null) checkForUpdates(automatic: true);
        });
        startupCatalog = Timer(const Duration(milliseconds: 1450), () {
          if (mounted && closing == null) refreshPlanets();
        });
      });
    }
  }

  static List<Json> rows(dynamic v) =>
      (v as List).map((e) => Json.from(e)).toList();
  @override
  void didChangePlatformBrightness() {
    if (settings['theme'] == 'system') setState(() {});
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (widget.nativeWindow && Platform.isWindows) {
      await finishWindowClose();
      // The window manager has already posted WM_QUIT. Do not request a
      // second engine exit while native plugins are being torn down.
      return AppExitResponse.cancel;
    }
    await closeOnce();
    return AppExitResponse.exit;
  }

  Future<void> closeOnce() => closing ??= () async {
    timer?.cancel();
    appearanceTimer?.cancel();
    saveTimer?.cancel();
    try {
      await widget.core.call('settings', {...settings}..remove('installedCa'));
    } catch (_) {}
    await widget.core.close();
    await Diagnostics.flush();
  }();

  @override
  void onWindowClose() {
    finishWindowClose();
  }

  Future<void> finishWindowClose() async {
    if (destroyingWindow) return;
    destroyingWindow = true;
    try {
      await closeOnce();
    } finally {
      await windowManager.destroy();
    }
  }

  @override
  void dispose() {
    startupVideo?.cancel();
    startupUpdate?.cancel();
    startupCatalog?.cancel();
    planSearch.dispose();
    timer?.cancel();
    appearanceTimer?.cancel();
    saveTimer?.cancel();
    backgroundImage?.dispose();
    unawaited(backgroundVideo?.dispose() ?? Future<void>.value());
    themeReveal.dispose();
    wallpaperReveal.dispose();
    unawaited(outgoingVideo?.dispose() ?? Future<void>.value());
    previousTheme?.dispose();
    planetCatalog.dispose();
    WidgetsBinding.instance.removeObserver(this);
    if (widget.nativeWindow && Platform.isWindows) {
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  @override
  void onWindowMinimize() {
    windowMinimized = true;
    syncVideoPlayback();
  }

  @override
  void onWindowRestore() {
    windowMinimized = false;
    syncVideoPlayback();
  }

  Future<void> checkVideoPlayback() async {
    if (!Platform.isWindows ||
        backgroundVideo == null ||
        settings['pauseVideoGame'] == false ||
        checkingGame) {
      return;
    }
    checkingGame = true;
    try {
      final result = await Process.run('tasklist.exe', [
        '/FI',
        'IMAGENAME eq helldivers2.exe',
        '/FO',
        'CSV',
        '/NH',
      ]).timeout(const Duration(seconds: 5));
      gameRunning =
          result.exitCode == 0 &&
          result.stdout.toString().toLowerCase().contains('helldivers2.exe');
      await syncVideoPlayback();
    } catch (_) {
      // Leave the last known state intact if Windows cannot list processes.
    } finally {
      checkingGame = false;
    }
  }

  Future<void> syncVideoPlayback() async {
    final player = backgroundVideo;
    if (player == null) return;
    final paused =
        videoPausedForReveal ||
        (settings['pauseVideoMinimized'] != false && windowMinimized) ||
        (settings['pauseVideoGame'] != false && gameRunning);
    try {
      if (paused && player.value.isPlaying) await player.pause();
      if (!paused && !player.value.isPlaying) await player.play();
    } catch (_) {}
  }

  int actionRevision = 0;

  Future<void> poll() async {
    if (polling || working || closing != null) return;
    final revision = actionRevision;
    polling = true;
    try {
      final next = Json.from(await widget.core.call('state'));
      if (!mounted || revision != actionRevision) return;
      if (next['catalogUpdated'] != state['catalogUpdated'] ||
          next['planetsUpdated'] != state['planetsUpdated']) {
        final catalog = await widget.core.call('catalog');
        if (!mounted || revision != actionRevision) return;
        if (mounted) {
          setState(() {
            effects = rows(catalog['effects']);
            planetCatalog.value = rows(catalog['planets']);
          });
        }
      }
      if (mounted && stateFingerprint(state) != stateFingerprint(next)) {
        setState(() => state = next);
      }
    } catch (e) {
      if (mounted && revision == actionRevision) {
        setState(() => state = {'status': e.toString(), 'active': false});
      }
    } finally {
      polling = false;
    }
  }

  Future<void> refreshPlanets() async {
    try {
      final catalog = await fetchPlanetCatalog();
      if (!mounted || closing != null) return;
      final updated = await widget.core.call('save_planet_catalog', catalog);
      if (mounted && closing == null) {
        setState(() => planetCatalog.value = rows(updated));
      }
    } catch (error) {
      Diagnostics.record('planet_catalog_unavailable', {
        'error': error.toString(),
      });
    }
  }

  void note(Object value) {
    final context = workspace.currentContext;
    final width = context == null ? 0.0 : MediaQuery.sizeOf(context).width;
    messenger.currentState?.showSnackBar(
      SnackBar(
        content: Text(value.toString()),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(width >= 960 ? 278 : 100, 0, 20, 18),
      ),
    );
  }

  Future<dynamic> action(String method, [Json args = const {}]) async {
    if (working) return null;
    actionRevision++;
    setState(() => working = true);
    try {
      final result = await widget.core.call(method, args);
      if (mounted) await pollAfterAction();
      return result;
    } catch (e) {
      note(e);
      return null;
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> pollAfterAction() async {
    try {
      final next = Json.from(await widget.core.call('state'));
      if (mounted) setState(() => state = next);
    } catch (error) {
      // The command already succeeded. The next heartbeat retries the read.
      Diagnostics.record('state_refresh_failed', {
        'type': error.runtimeType.toString(),
      });
    }
  }

  Future<void> setting(Json change) async {
    final previous = {...settings};
    final revision = ++settingsRevision;
    setState(() => settings = {...settings, ...change});
    if (change.containsKey('pauseVideoMinimized') ||
        change.containsKey('pauseVideoGame')) {
      if (change['pauseVideoGame'] == false) gameRunning = false;
      unawaited(syncVideoPlayback());
      unawaited(checkVideoPlayback());
    }
    Diagnostics.enabled = settings['diagnostics'] == true;
    final snapshot = {...settings}..remove('installedCa');
    saveTimer?.cancel();
    saveTimer = Timer(const Duration(milliseconds: 250), () async {
      try {
        final next = Json.from(await widget.core.call('settings', snapshot));
        if (mounted && revision == settingsRevision) {
          setState(() => settings = next);
        }
      } catch (e) {
        if (mounted && revision == settingsRevision) {
          setState(() => settings = previous);
          Diagnostics.enabled = settings['diagnostics'] == true;
        }
        note(e);
      }
    });
  }

  bool get hiddenUnlocked => settings['specialUnlocked'] == true;
  int versionTaps = 0;
  DateTime lastVersionTap = DateTime.fromMillisecondsSinceEpoch(0);

  /// Seven quick taps on the version label ask for the hidden code.
  Future<void> tapVersion(BuildContext anchor) async {
    final now = DateTime.now();
    if (now.difference(lastVersionTap) > const Duration(seconds: 8)) {
      versionTaps = 0;
    }
    lastVersionTap = now;
    versionTaps++;
    if (versionTaps < 7) return;
    versionTaps = 0;
    await unlockHidden(anchor);
  }

  Future<void> unlockHidden(BuildContext anchor) async {
    final route = navigator.currentState;
    if (route == null) return;
    final accepted = await showDialog<bool>(
      context: route.context,
      builder: (context) => _HiddenCodeDialog(english: en),
    );
    if (!mounted || accepted != true) return;
    await setting({'specialUnlocked': !hiddenUnlocked});
  }

  void clearPreviousTheme() {
    final image = previousTheme;
    videoPausedForReveal = false;
    unawaited(syncVideoPlayback());
    if (image != null) {
      setState(() => previousTheme = null);
      WidgetsBinding.instance.addPostFrameCallback((_) => image.dispose());
    }
  }

  Future<void> changeTheme(String? mode, {GlobalKey? trigger}) async {
    if (mode == null ||
        (mode == settings['theme'] && settings['scheduledTheme'] != true)) {
      return;
    }
    final systemDark =
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
        Brightness.dark;
    final nextDark = mode == 'dark' || (mode == 'system' && systemDark);
    final revision = settingsRevision;
    if (nextDark != dark) await startReveal(trigger: trigger ?? themeControl);
    if (mounted && settingsRevision == revision) {
      await setting({'theme': mode, 'scheduledTheme': false});
    }
  }

  Future<void> startReveal({GlobalKey? trigger}) async {
    final context = workspace.currentContext;
    if (previousTheme != null) {
      themeReveal.stop();
      clearPreviousTheme();
    }
    if (context == null ||
        MediaQuery.disableAnimationsOf(context) ||
        settings['animations'] == false ||
        capturingTheme) {
      return;
    }
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderRepaintBoundary) return;
    final boundary = renderObject;
    capturingTheme = true;
    ui.Image? snapshot;
    try {
      if (backgroundVideo != null) {
        videoPausedForReveal = true;
        await syncVideoPlayback();
      }
      // Capture the workspace after the menu closes, without including the route.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          workspace.currentContext?.findRenderObject() != boundary) {
        return;
      }
      snapshot = boundary.toImageSync(pixelRatio: 1);
      if (!mounted) return;
      final control = trigger?.currentContext?.findRenderObject();
      revealOrigin = control is RenderBox && control.hasSize
          ? boundary.globalToLocal(
              control.localToGlobal(control.size.center(Offset.zero)),
            )
          : boundary.size.center(Offset.zero);
      previousTheme = snapshot;
      snapshot = null;
      themeReveal.forward(from: 0);
    } catch (_) {
      // The next frame can apply the theme directly if capture is unavailable.
    } finally {
      capturingTheme = false;
      snapshot?.dispose();
      if (previousTheme == null) {
        videoPausedForReveal = false;
        unawaited(syncVideoPlayback());
      }
    }
  }

  Future<void> loadBackground(
    String? path, {
    bool save = false,
    GlobalKey? trigger,
  }) async {
    if (wallpaperTransitionActive) clearOutgoingWallpaper();
    final revision = ++backgroundRevision;
    ui.Image? image;
    try {
      if (path != null) {
        final file = File(path);
        if (await file.length() > 24 * 1024 * 1024) {
          throw const FormatException('Image too large');
        }
        final buffer = await ui.ImmutableBuffer.fromFilePath(path);
        final codec = await ui.instantiateImageCodecWithSize(
          buffer,
          getTargetSize: (width, height) {
            final scale = math.min(1.0, 2560 / math.max(width, height));
            return ui.TargetImageSize(
              width: math.max(1, (width * scale).round()),
              height: math.max(1, (height * scale).round()),
            );
          },
        );
        try {
          image = (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      }
      final extracted = image == null
          ? null
          : await ExpressiveTheme.imageSeed(image);
      if (!mounted || revision != backgroundRevision) {
        image?.dispose();
        return;
      }
      if (save && backgroundVideo == null) await startReveal(trigger: trigger);
      if (!mounted || revision != backgroundRevision) {
        image?.dispose();
        return;
      }
      final old = backgroundImage;
      setState(() {
        backgroundImage = image;
        wallpaperSeed = extracted;
      });
      image = null;
      if (old != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
      if (save) {
        await loadVideo(
          null,
          save: true,
          revision: revision,
          imagePath: path,
          trigger: trigger,
        );
      }
    } catch (_) {
      image?.dispose();
      if (mounted && save) {
        note(
          t(
            '无法读取这张图片。请选择 24 MB 以内的图片。',
            'Could not open this image. Choose an image under 24 MB.',
          ),
        );
      }
    }
  }

  void clearOutgoingWallpaper() {
    wallpaperReveal.stop();
    final old = outgoingVideo;
    outgoingVideo = null;
    outgoingWallpaper = null;
    if (wallpaperTransitionActive && mounted) {
      setState(() => wallpaperTransitionActive = false);
    } else {
      wallpaperTransitionActive = false;
    }
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(old.dispose()),
      );
    }
  }

  Future<void> loadVideo(
    String? path, {
    bool save = false,
    int? revision,
    String? imagePath,
    GlobalKey? trigger,
  }) async {
    if (path != null && !Platform.isWindows) return;
    final operation = revision ?? ++backgroundRevision;
    WinVideoPlayerController? candidate;
    try {
      if (path != null) {
        if (!isWallpaperVideo(path) || !await File(path).exists()) {
          throw const FormatException();
        }
        if (!mounted || operation != backgroundRevision) return;
        candidate = WinVideoPlayerController.file(File(path));
        await candidate.initialize();
        if (!mounted || operation != backgroundRevision) return;
        if (!candidate.value.isInitialized || candidate.value.size.isEmpty) {
          throw const FormatException();
        }
        await candidate.setVolume(0);
        await candidate.setLooping(true);
        await candidate.play();
      }
      if (!mounted || operation != backgroundRevision) return;
      final previous = backgroundVideo;
      final context = workspace.currentContext;
      final animate =
          save &&
          context != null &&
          context.mounted &&
          !MediaQuery.disableAnimationsOf(context) &&
          settings['animations'] != false &&
          (previous != null || candidate != null);
      if (animate && previous != null) await previous.pause();
      if (!mounted || operation != backgroundRevision) {
        if (mounted) unawaited(syncVideoPlayback());
        return;
      }
      if (animate && context.mounted) {
        clearOutgoingWallpaper();
        final boundary = context.findRenderObject();
        final control = trigger?.currentContext?.findRenderObject();
        wallpaperOrigin =
            boundary is RenderBox && control is RenderBox && control.hasSize
            ? boundary.globalToLocal(
                control.localToGlobal(control.size.center(Offset.zero)),
              )
            : boundary is RenderBox
            ? boundary.size.center(Offset.zero)
            : Offset.zero;
      }
      setState(() {
        backgroundVideo = candidate;
        if (animate) {
          outgoingVideo = previous;
          outgoingWallpaper = previous == null ? backgroundImage : null;
          wallpaperTransitionActive = true;
        }
        backgroundVideoError = null;
        if (path != null) wallpaperSeed = null;
      });
      candidate = null;
      if (animate) wallpaperReveal.forward(from: 0);
      unawaited(checkVideoPlayback());
      unawaited(syncVideoPlayback());
      if (!save && path != null) {
        final preview = settings['backgroundVideoPreview'];
        if (preview is String) {
          unawaited(loadWallpaperPreview(preview, videoPath: path));
        }
      }
      if (previous != null && !animate) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(previous.dispose()),
        );
      }
      if (save) {
        await setting({
          'backgroundVideo': path,
          'backgroundVideoPreview': null,
          if (path == null) 'backgroundImage': imagePath,
        });
      }
    } catch (_) {
      if (mounted && operation == backgroundRevision) {
        final message = t(
          '无法播放视频，请确认文件仍在原位置，或尝试 MP4（H.264）。',
          'Could not play this video. Check the file location or try an H.264 MP4.',
        );
        if (save) {
          note(message);
        } else {
          setState(() => backgroundVideoError = message);
          final fallback = settings['backgroundImage'];
          if (fallback is String) unawaited(loadBackground(fallback));
        }
      }
    } finally {
      await candidate?.dispose();
    }
  }

  Future<void> chooseVideo({bool workshop = false}) async {
    setState(() => loadingBackground = true);
    try {
      final selection = workshop
          ? await showDialog<WallpaperVideo>(
              context: navigator.currentState!.overlay!.context,
              builder: (_) => WallpaperLibrary(english: en),
            )
          : (await openFile(
              acceptedTypeGroups: const [
                XTypeGroup(label: 'Video', extensions: videoExtensions),
              ],
            ))?.path;
      final path = selection is WallpaperVideo
          ? selection.path
          : selection as String?;
      if (path != null && mounted) {
        await loadVideo(
          path,
          save: true,
          trigger: workshop ? workshopControl : videoControl,
        );
        if (selection is WallpaperVideo && selection.preview != null) {
          await loadWallpaperPreview(selection.preview!, videoPath: path);
          await setting({'backgroundVideoPreview': selection.preview});
        }
      }
    } catch (_) {
      if (mounted) note(t('无法打开视频选择器', 'Could not open the video picker'));
    } finally {
      if (mounted) setState(() => loadingBackground = false);
    }
  }

  Future<void> loadWallpaperPreview(
    String path, {
    required String videoPath,
  }) async {
    final operation = backgroundRevision;
    ui.Image? image;
    try {
      final file = File(path);
      if (await file.length() > 24 * 1024 * 1024) return;
      final bytes = await file.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes, targetWidth: 64);
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      final seed = await ExpressiveTheme.imageSeed(image);
      if (mounted &&
          operation == backgroundRevision &&
          backgroundVideo?.dataSource == videoPath) {
        setState(() => wallpaperSeed = seed);
      }
    } catch (_) {
      if (mounted &&
          operation == backgroundRevision &&
          backgroundVideo?.dataSource == videoPath) {
        setState(() => wallpaperSeed = null);
      }
    } finally {
      image?.dispose();
    }
  }

  Future<void> chooseBackground() async {
    setState(() => loadingBackground = true);
    try {
      final file = await openFile(acceptedTypeGroups: imageTypes);
      if (file != null && mounted) {
        await loadBackground(file.path, save: true, trigger: backgroundControl);
      }
    } catch (_) {
      if (mounted) note(t('无法打开图片选择器', 'Could not open the image picker'));
    } finally {
      if (mounted) setState(() => loadingBackground = false);
    }
  }

  double get wallpaperVisibility =>
      (settings['wallpaperOpacity'] as num? ?? 1.0).toDouble();
  double get backgroundImageOpacity => wallpaperVisibility * (dark ? .28 : .46);

  Map<String, dynamic> get themeOptions => {
    'theme': settings['theme'] ?? 'light',
    'accent': presetIndex,
    'colorSource': colorSource,
    'palette': palette,
    'customColor':
        settings['customColor'] ??
        ExpressiveTheme.hex(ExpressiveTheme.seeds[presetIndex]),
    'material': settings['material'] ?? 'frosted',
    'opacity': settings['opacity'] ?? .76,
    'wallpaperOpacity': wallpaperVisibility,
    'customColorOpacity': customColorOpacity,
    for (final entry in const {
      'backgroundFit': 'cover',
      'backgroundX': 0.0,
      'backgroundY': 0.0,
      'backgroundBrightness': 1.0,
      'backgroundBlur': 0.0,
      'backgroundOverlay': 0.0,
      'backgroundOverlayColor': '#000000',
      'textScale': 1.0,
      'density': 'normal',
      'animations': true,
      'pauseVideoMinimized': true,
      'pauseVideoGame': true,
      'scheduledTheme': false,
      'dayHour': 7,
      'nightHour': 19,
    }.entries)
      entry.key: settings[entry.key] ?? entry.value,
  };

  Future<void> editPreset({int? index}) async {
    final presets = List<dynamic>.from(settings['themePresets'] as List? ?? []);
    if (index == null && presets.length >= 24) {
      note(t('最多保存 24 套主题。', 'You can save up to 24 presets.'));
      return;
    }
    final controller = TextEditingController(
      text: index == null ? '' : (presets[index] as Map)['name'].toString(),
    );
    final name = await showDialog<String>(
      context: navigator.currentState!.overlay!.context,
      builder: (context) => AlertDialog(
        title: Text(
          index == null
              ? t('保存主题方案', 'Save theme preset')
              : t('重命名方案', 'Rename preset'),
        ),
        content: TextField(
          controller: controller,
          maxLength: 40,
          autofocus: true,
          decoration: InputDecoration(labelText: t('方案名称', 'Preset name')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(t('保存', 'Save')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || name == null || name.isEmpty) return;
    if (index == null) {
      presets.add({
        'name': name,
        'appearance': {
          ...themeOptions,
          for (final key in [
            'backgroundImage',
            'backgroundVideo',
            'backgroundVideoPreview',
          ])
            key: settings[key],
        },
      });
    } else {
      presets[index] = {
        ...Map<String, dynamic>.from(presets[index] as Map),
        'name': name,
      };
    }
    await setting({'themePresets': presets});
  }

  Future<void> applyPreset(int index) async {
    final presets = settings['themePresets'] as List? ?? [];
    final appearance = Map<String, dynamic>.from(
      (presets[index] as Map)['appearance'] as Map,
    );
    final image = appearance.remove('backgroundImage') as String?;
    final video = appearance.remove('backgroundVideo') as String?;
    final preview = appearance.remove('backgroundVideoPreview') as String?;
    await setting(appearance);
    if (video != null) {
      await loadVideo(video, save: true);
      if (preview != null) {
        await loadWallpaperPreview(preview, videoPath: video);
        await setting({'backgroundVideoPreview': preview});
      }
    } else {
      await loadBackground(image, save: true);
    }
  }

  Future<void> removePreset(int index) async {
    final presets = List<dynamic>.from(settings['themePresets'] as List? ?? []);
    final name = (presets[index] as Map)['name'].toString();
    if (!await confirm(t('删除主题方案？', 'Delete theme preset?'), name)) return;
    presets.removeAt(index);
    if (mounted) await setting({'themePresets': presets});
  }

  Future<void> transferTheme({required bool importing}) async {
    try {
      const types = [
        XTypeGroup(label: 'CPV theme', extensions: ['json']),
      ];
      if (importing) {
        final file = await openFile(acceptedTypeGroups: types);
        if (file == null || !mounted) return;
        if (await file.length() > 64 * 1024) throw const FormatException();
        final document = jsonDecode(await file.readAsString());
        if (document is! Map ||
            document['format'] != 'cpv-theme' ||
            document['version'] != 1 ||
            document['appearance'] is! Map) {
          throw const FormatException();
        }
        final data = document['appearance'] as Map;
        final color = data['customColor'];
        final index = data['accent'];
        final opacity = data['opacity'];
        final wallpaperOpacity = data['wallpaperOpacity'];
        final colorOpacity = data['customColorOpacity'];
        if (!['light', 'dark', 'system'].contains(data['theme']) ||
            !['preset', 'custom', 'wallpaper'].contains(data['colorSource']) ||
            !ExpressiveTheme.palettes.containsKey(data['palette']) ||
            !['frosted', 'liquid', 'solid'].contains(data['material']) ||
            color is! String ||
            ExpressiveTheme.parseColor(color) == null ||
            index is! int ||
            index < 0 ||
            index >= ExpressiveTheme.seeds.length ||
            opacity is! num ||
            opacity < .2 ||
            opacity > 1 ||
            wallpaperOpacity is! num ||
            wallpaperOpacity < 0 ||
            wallpaperOpacity > 1 ||
            colorOpacity is! num ||
            colorOpacity < 0 ||
            colorOpacity > 1) {
          throw const FormatException();
        }
        if (mounted) {
          await setting({
            for (final key in themeOptions.keys)
              if (data.containsKey(key)) key: data[key],
            if (data['material'] == 'liquid') 'material': 'frosted',
            'customColor': ExpressiveTheme.hex(
              ExpressiveTheme.parseColor(color)!,
            ),
          });
        }
      } else {
        final location = await getSaveLocation(
          suggestedName: 'cpv-theme.json',
          acceptedTypeGroups: types,
        );
        if (location == null || !mounted) return;
        await File(location.path).writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'format': 'cpv-theme',
            'version': 1,
            'appearance': themeOptions,
          }),
        );
        if (mounted) note(t('主题已导出', 'Theme exported'));
      }
    } catch (_) {
      if (mounted) {
        note(
          importing
              ? t(
                  '无法导入。请选择本程序导出的主题文件。',
                  'Import failed. Choose a theme exported by this app.',
                )
              : t('无法导出主题。请检查保存位置。', 'Export failed. Check the destination.'),
        );
      }
    }
  }

  Future<void> chooseCustomColor() async {
    final result = await showDialog<Color>(
      context: navigator.currentState!.overlay!.context,
      builder: (_) => CustomThemeColorDialog(
        initial: (customColor ?? seed).withValues(alpha: customColorOpacity),
        english: en,
      ),
    );
    if (mounted && result != null) {
      await setting({
        'customColor': ExpressiveTheme.hex(result),
        'customColorOpacity': result.a,
        'colorSource': 'custom',
      });
    }
  }

  Future<void> importPlans() async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(label: 'JSON', extensions: ['json']),
      ],
    );
    if (file == null || !mounted) return;
    if (targets.isNotEmpty &&
        !await confirm(
          t('替换全部方案？', 'Replace all plans?'),
          t(
            '导入「${file.name}」将替换当前 ${targets.length} 个方案。需要长期保留时，请先导出。',
            'Importing “${file.name}” replaces all ${targets.length} plans. Export first to keep a permanent copy.',
          ),
        )) {
      return;
    }
    if (mounted) await replacePlans('import', {'path': file.path});
  }

  Future<void> restorePlans() async {
    if (!await confirm(
      t('恢复上一版方案？', 'Restore previous plans?'),
      t(
        '将全部方案恢复到上次保存前的状态。仅保留一份自动备份。没有备份时，当前方案保持不变。',
        'Restore all plans to the state before the last save. Only one backup is kept. Without a backup nothing changes.',
      ),
    )) {
      return;
    }
    if (mounted) await replacePlans('restore_backup', {});
  }

  Future<void> replacePlans(String method, Json args) async {
    final result = await action(method, args);
    if (result is! List || !mounted) return;
    setState(() {
      targets = rows(result);
      planSearch.clear();
      enabledPlansOnly = false;
    });
    note(t('当前共 ${targets.length} 个方案', '${targets.length} plans loaded'));
  }

  Future<void> exportPlans() async {
    final file = await getSaveLocation(
      suggestedName: 'cpv-plan.json',
      acceptedTypeGroups: [
        const XTypeGroup(label: 'JSON', extensions: ['json']),
      ],
    );
    if (file != null && await action('export', {'path': file.path}) == true) {
      note(t('方案已导出', 'Plan exported'));
    }
  }

  String planetName(int id) {
    final p = planets.where((p) => p['id'] == id);
    return p.isEmpty ? '#$id' : recordName(p.first, en);
  }

  Future<void> openAtlas() async {
    final choice = await showDialog<int>(
      context: navigator.currentState!.overlay!.context,
      builder: (_) => PlanetAtlas(
        fetch: widget.nativeWindow ? fetchAtlas : null,
        effectNames: {for (final row in effects) row['id'] as int: recordName(row, en)},
        catalog: planetCatalog,
        targets: targets,
        english: en,
        name: (row) => recordName(row, en),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == -1) {
      await addDormantPlanet();
    } else {
      await openPlanet(choice);
    }
  }

  Future<void> addPlanet() async {
    final p = await showDialog<Json>(
      context: navigator.currentState!.overlay!.context,
      builder: (context) =>
          PlanetPicker(planets: planets, live: planetCatalog, en: en),
    );
    if (p != null && mounted) await openPlanet(p['id'] as int);
  }

  Future<void> openPlanet(int id) async {
    final existing = targets.where((e) => e['planet'] == id);
    await edit(
      existing.isNotEmpty
          ? existing.first
          : {
              'planet': id,
              'effects': <int>[],
              'enabled': true,
              'owner': 0,
              'campaign': false,
              'force_open': false,
              'campaign_type': 0,
              'campaign_race': 0,
              'open_regions': false,
              'initialize_regions': false,
              'defense_source': -1,
              'defense_level': 20,
              'defense_hours': 48,
              'defense_count': 38,
              'campaign_count': 20,
            },
    );
  }

  Future<void> addDormantPlanet() async {
    final values = await showDialog<_DormantPlanet>(
      context: navigator.currentState!.overlay!.context,
      builder: (context) => _DormantPlanetDialog(english: en),
    );
    if (values == null || !mounted) return;
    if (targets.any((target) => target['planet'] == values.index)) {
      await openPlanet(values.index);
      return;
    }
    await edit({
      'planet': values.index,
      'effects': <int>[],
      'enabled': true,
      'owner': 2,
      'campaign': true,
      'force_open': true,
      'campaign_type': 1,
      'campaign_race': 2,
      'open_regions': false,
      'initialize_regions': false,
      'defense_source': -1,
      'defense_level': 20,
      'defense_hours': 48,
      'defense_count': 38,
      'campaign_count': 20,
      'dormant': true,
      'position': {'x': values.x, 'y': values.y},
    });
  }

  Future<void> edit(Json target) async {
    final context = navigator.currentState!.overlay!.context;
    final result = await showGeneralDialog<Json>(
      context: context,
      barrierDismissible: false,
      barrierLabel: 'Editor',
      transitionDuration:
          settings['animations'] == false || MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 260),
      pageBuilder: (context, a, b) => Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: SizedBox(
            width: math.min(MediaQuery.sizeOf(context).width - 28, 780),
            child: PlanetEditor(
              frosted:
                  settings['material'] != 'solid' &&
                  (backgroundImage != null || backgroundVideo != null),
              frostOpacity:
                  (frostPreview ??
                          (settings['opacity'] as num? ?? .76).toDouble())
                      .clamp(.2, 1),
              target: target,
              templates: targets,
              effects: effects,
              planets: planets,
              en: en,
              onSave: (draft) async {
                final data = await widget.core.call('save_target', {
                  'target': draft,
                });
                if (mounted) setState(() => targets = rows(data));
              },
            ),
          ),
        ),
      ),
      transitionBuilder: (context, a, b, child) => SlideTransition(
        position: Tween(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).chain(CurveTween(curve: Curves.easeOutCubic)).animate(a),
        child: child,
      ),
    );
    if (result != null) {
      if (mounted) {
        note(
          t('方案已保存；游戏刷新战况后应用', 'Saved; applies when the game refreshes status'),
        );
      }
    }
  }

  late ThemeData appTheme;
  (Color, Brightness, String)? themeInputs;

  Widget glass(Widget child, {EdgeInsets padding = const EdgeInsets.all(24)}) {
    final opacity =
        frostPreview ?? (settings['opacity'] as num? ?? .76).toDouble();
    final tint = appTheme.colorScheme.surfaceContainer;
    final radius = BorderRadius.circular(ExpressiveTheme.panelRadius);
    if (settings['material'] == 'solid' ||
        (backgroundImage == null && backgroundVideo == null) ||
        backgroundImageOpacity == 0 ||
        opacity == 1) {
      return Material(
        color: tint,
        borderRadius: radius,
        child: Padding(padding: padding, child: child),
      );
    }
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter.grouped(
        filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Material(
          color: tint.withValues(alpha: opacity),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }

  Widget backgroundLayer() {
    final fit = switch (settings['backgroundFit']) {
      'contain' => BoxFit.contain,
      'fill' => BoxFit.fill,
      _ => BoxFit.cover,
    };
    final alignment = Alignment(
      (settings['backgroundX'] as num? ?? 0).toDouble().clamp(-1, 1),
      (settings['backgroundY'] as num? ?? 0).toDouble().clamp(-1, 1),
    );
    final brightness = (settings['backgroundBrightness'] as num? ?? 1)
        .toDouble();
    final blur = (settings['backgroundBlur'] as num? ?? 0).toDouble();
    final overlay = (settings['backgroundOverlay'] as num? ?? 0).toDouble();
    final overlayColor =
        ExpressiveTheme.parseColor(
          settings['backgroundOverlayColor'] as String? ?? '#000000',
        ) ??
        Colors.black;
    Widget media(WinVideoPlayerController? video, ui.Image? image) {
      Widget result = video != null
          ? ClipRect(
              child: FittedBox(
                fit: fit,
                alignment: alignment,
                child: SizedBox.fromSize(
                  size: video.value.size,
                  child: WinVideoPlayer(video),
                ),
              ),
            )
          : RawImage(image: image, fit: fit, alignment: alignment);
      if (brightness != 1) {
        result = ColorFiltered(
          colorFilter: ColorFilter.matrix([
            brightness,
            0,
            0,
            0,
            0,
            0,
            brightness,
            0,
            0,
            0,
            0,
            0,
            brightness,
            0,
            0,
            0,
            0,
            0,
            1,
            0,
          ]),
          child: result,
        );
      }
      if (blur > 0) {
        result = ImageFiltered(
          imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
          child: result,
        );
      }
      return result;
    }

    Widget layer(WinVideoPlayerController? video, ui.Image? image) => Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: appTheme.colorScheme.surface),
        if (video != null || image != null)
          Opacity(opacity: backgroundImageOpacity, child: media(video, image)),
        if (overlay > 0 && (video != null || image != null))
          ColoredBox(color: overlayColor.withValues(alpha: overlay)),
      ],
    );
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          layer(backgroundVideo, backgroundImage),
          if (wallpaperTransitionActive)
            AnimatedBuilder(
              animation: wallpaperReveal,
              builder: (context, child) => ClipPath(
                key: const ValueKey('wallpaper-reveal'),
                clipper: ThemeRevealClipper(
                  wallpaperOrigin,
                  Curves.easeInOutCubic.transform(wallpaperReveal.value),
                ),
                child: child,
              ),
              child: layer(outgoingVideo, outgoingWallpaper),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final inputs = (seed, dark ? Brightness.dark : Brightness.light, palette);
    if (themeInputs != inputs) {
      themeInputs = inputs;
      appTheme = ExpressiveTheme.build(inputs.$1, inputs.$2, inputs.$3);
    }
    final density = switch (settings['density']) {
      'compact' => VisualDensity.compact,
      'comfortable' => const VisualDensity(horizontal: 2, vertical: 2),
      _ => VisualDensity.standard,
    };
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      themeAnimationDuration: Duration.zero,
      scaffoldMessengerKey: messenger,
      navigatorKey: navigator,
      title: title,
      locale: Locale(en ? 'en' : 'zh'),
      supportedLocales: const [Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: appTheme.copyWith(visualDensity: density),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations:
              MediaQuery.disableAnimationsOf(context) ||
              settings['animations'] == false,
          textScaler: TextScaler.linear(
            (settings['textScale'] as num? ?? 1).toDouble().clamp(.85, 1.3),
          ),
        ),
        child: child ?? const SizedBox.shrink(),
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(
                key: workspace,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: appTheme.colorScheme.surface,
                  ),
                  child: BackdropGroup(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        backgroundLayer(),
                        SafeArea(
                          child: LayoutBuilder(
                            builder: (context, box) {
                              final wide = stableWideLayout(
                                box.maxWidth,
                                wideLayout,
                              );
                              wideLayout = wide;
                              final expandedSidebar =
                                  wide && settings['sidebarCollapsed'] != true;
                              return Padding(
                                padding: EdgeInsets.all(wide ? 22 : 12),
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    TweenAnimationBuilder<double>(
                                      tween: Tween(end: expandedSidebar ? 1.0 : 0.0),
                                      duration: MediaQuery.disableAnimationsOf(context)
                                          ? Duration.zero
                                          : const Duration(milliseconds: 330),
                                      curve: Curves.easeInOutCubicEmphasized,
                                      builder: (context, progress, _) => SizedBox(
                                        key: const ValueKey('sidebar-frame'),
                                        width: 64 + 168 * progress,
                                        child: sidebar(progress, expandedSidebar, canToggle: wide),
                                      ),
                                    ),
                                    SizedBox(width: wide ? 24 : 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          topbar(),
                                          const SizedBox(height: 22),
                                          Expanded(
                                            child: AnimatedSwitcher(
                                              layoutBuilder:
                                                  (current, previous) =>
                                                      current ??
                                                      const SizedBox.shrink(),
                                              duration:
                                                  settings['animations'] ==
                                                          false ||
                                                      MediaQuery.disableAnimationsOf(
                                                        context,
                                                      )
                                                  ? Duration.zero
                                                  : const Duration(
                                                      milliseconds: 230,
                                                    ),
                                              switchInCurve:
                                                  Curves.easeOutQuart,
                                              transitionBuilder:
                                                  (
                                                    child,
                                                    animation,
                                                  ) => AnimatedBuilder(
                                                    animation: animation,
                                                    child: child,
                                                    builder: (context, child) =>
                                                        Transform.translate(
                                                          offset: Offset(
                                                            0,
                                                            pageDirection *
                                                                16 *
                                                                (1 -
                                                                    animation
                                                                        .value),
                                                          ),
                                                          child: child,
                                                        ),
                                                  ),
                                              child: KeyedSubtree(
                                                key: ValueKey(page),
                                                child: switch (page) {
                                                  0 => plansPage(),
                                                  1 => catalogPage(),
                                                  2 => connectionPage(),
                                                  4 => inventoryPage(),
                                                  5 => specialPage(),
                                                  _ => settingsPage(),
                                                },
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                        if (widget.nativeWindow && Platform.isWindows)
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            height: MediaQuery.sizeOf(context).width >= 960
                                ? 22
                                : 12,
                            child: windowDrag(
                              const SizedBox.expand(),
                              key: const ValueKey('window-top-drag-zone'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (previousTheme case final image?)
                IgnorePointer(
                  child: ExcludeSemantics(
                    child: AnimatedBuilder(
                      animation: themeReveal,
                      builder: (context, child) => ClipPath(
                        key: const ValueKey('appearance-reveal'),
                        clipper: ThemeRevealClipper(
                          revealOrigin,
                          Curves.easeInOutCubic.transform(themeReveal.value),
                        ),
                        child: child,
                      ),
                      child: RawImage(image: image, fit: BoxFit.fill),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget sidebar(double progress, bool wide, {required bool canToggle}) {
    final reveal = const Interval(
      .36,
      1,
      curve: Curves.easeOut,
    ).transform(progress);
    final lift = const Interval(
      .32,
      1,
      curve: Curves.easeInOut,
    ).transform(progress);
    final inset = 9 + 3 * progress;
    final inner = 64 + 168 * progress - 2 * inset;
    Widget labelSlot(Widget label) => Expanded(
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.centerLeft,
          minWidth: 156,
          maxWidth: 156,
          child: Opacity(opacity: reveal, child: label),
        ),
      ),
    );
    final colors = appTheme.colorScheme;
    final destinations = [
      (t('星球方案', 'Planet plans'), Icons.dashboard_outlined, Icons.dashboard),
      (
        t('效果列表', 'Effect library'),
        Icons.auto_awesome_mosaic_outlined,
        Icons.auto_awesome_mosaic,
      ),
      (t('连接游戏', 'Connect game'), Icons.cable_rounded, Icons.cable),
      (t('软件设置', 'App settings'), Icons.tune_rounded, Icons.tune),
      (t('军械库', 'Armory'), Icons.inventory_2_outlined, Icons.inventory_2),
      if (hiddenUnlocked)
        (t('特殊功能', 'Special'), Icons.extension_outlined, Icons.extension),
    ];
    return glass(
      Padding(
        padding: EdgeInsets.all(inset),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 48 + (canToggle ? 40 * (1 - lift) : 0),
              child: Stack(
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    height: 48,
                    child: windowDrag(
                      Row(
                        children: [
                          SizedBox(
                            width: 46 - 6 * progress,
                            child: Center(
                              child: Image.asset(
                                'assets/cpv.png',
                                width: 32,
                                height: 32,
                              ),
                            ),
                          ),
                          if (reveal > 0)
                            labelSlot(
                              Padding(
                                padding: const EdgeInsets.only(right: 30),
                                child: BrandTitle(
                                  text: title,
                                  style: appTheme.textTheme.titleSmall,
                                ),
                              ),
                            ),
                        ],
                      ),
                      height: 48,
                      key: const ValueKey('window-logo-drag-zone'),
                    ),
                  ),
                  if (canToggle)
                    Positioned(
                      right: 3 * (1 - progress),
                      top: 4 + 40 * (1 - lift),
                      width: 40,
                      height: 40,
                      child: IconButton(
                        tooltip: wide
                            ? t('收起侧边栏', 'Collapse sidebar')
                            : t('展开侧边栏', 'Expand sidebar'),
                        icon: Transform.rotate(
                          angle: progress * 3.14159265,
                          child: const Icon(
                            Icons.keyboard_double_arrow_right_rounded,
                            size: 21,
                          ),
                        ),
                        onPressed: () => setting({'sidebarCollapsed': wide}),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  for (final index in [0, 1, 4, 2, 3, if (hiddenUnlocked) 5])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Builder(
                        builder: (context) {
                          final (label, icon, selectedIcon) =
                              destinations[index];
                          final selected = index == page;
                          final shape = RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              16 - 2 * progress,
                            ),
                          );
                          return Semantics(
                            selected: selected,
                            child: AnimatedPhysicalModel(
                              duration: MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              shape: BoxShape.rectangle,
                              borderRadius: shape.borderRadius.resolve(
                                Directionality.of(context),
                              ),
                              clipBehavior: Clip.antiAlias,
                              elevation: 0,
                              shadowColor: Colors.transparent,
                              color: selected
                                  ? colors.secondaryContainer
                                  : Colors.transparent,
                              child: Material(
                                color: Colors.transparent,
                                child: Tooltip(
                                  message: label,
                                  excludeFromSemantics: wide,
                                  child: InkWell(
                                    child: SizedBox(
                                      height: 46,
                                      child: Row(
                                        children: [
                                          SizedBox(
                                            width: 46,
                                            child: Icon(
                                              selected ? selectedIcon : icon,
                                              size: 22,
                                              color: selected
                                                  ? colors.onSecondaryContainer
                                                  : colors.onSurfaceVariant,
                                            ),
                                          ),
                                          if (reveal > 0)
                                            labelSlot(
                                              Text(
                                                label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: appTheme
                                                    .textTheme
                                                    .labelLarge
                                                    ?.copyWith(
                                                      color: selected
                                                          ? colors
                                                                .onSecondaryContainer
                                                          : colors
                                                                .onSurfaceVariant,
                                                      fontWeight: selected
                                                          ? FontWeight.w800
                                                          : FontWeight.w500,
                                                    ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    onTap: () {
                                      if (page == index) return;
                                      setState(() {
                                        pageDirection = index > page ? 1 : -1;
                                        page = index;
                                        query = '';
                                      });
                                    },
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
            const Divider(height: 16),
            SizedBox(
              height: 120 - 80 * lift,
              child: Stack(
                children: [
                  Positioned(
                    left: 3 * (1 - progress),
                    top: 0,
                    width: 40,
                    height: 40,
                    child: Tooltip(
                      message: dark
                          ? t('切换浅色模式', 'Use light mode')
                          : t('切换深色模式', 'Use dark mode'),
                      child: IconButton(
                        key: themeToggle,
                        icon: Icon(
                          dark
                              ? Icons.light_mode_outlined
                              : Icons.dark_mode_outlined,
                        ),
                        onPressed: () => changeTheme(
                          dark ? 'light' : 'dark',
                          trigger: themeToggle,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 3 + 37 * (progress / .32).clamp(0.0, 1.0),
                    top: 40 * (1 - lift),
                    width: 40,
                    height: 40,
                    child: Tooltip(
                      message: t('切换语言', 'Switch language'),
                      child: IconButton(
                        onPressed: () =>
                            setting({'language': en ? 'zh' : 'en'}),
                        icon: Text(
                          en ? '中' : 'EN',
                          style: appTheme.textTheme.labelLarge,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    right: 0,
                    top: 80 * (1 - lift),
                    height: 40,
                    width: 46 + (inner - 46) * .28,
                    child: Tooltip(
                      message: 'v$currentVersion',
                      child: InkWell(
                        key: const ValueKey('version-label'),
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => tapVersion(context),
                        onLongPress: () => unlockHidden(context),
                        child: Center(
                          child: reveal == 0
                              ? const Icon(Icons.info_outline_rounded, size: 19)
                              : FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    'v$currentVersion',
                                    style: appTheme.textTheme.labelSmall
                                        ?.copyWith(
                                          color: colors.onSurfaceVariant,
                                        ),
                                  ),
                                ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      padding: EdgeInsets.zero,
    );
  }

  Widget topbar() => Row(
    children: [
      Expanded(
        child: windowDrag(
          Text(
            '${t('工作台', 'Workspace')}  /  ${[t('星球方案', 'Planet plans'), t('效果列表', 'Effect library'), t('连接游戏', 'Connect game'), t('软件设置', 'App settings'), t('军械库', 'Armory'), t('特殊功能', 'Special')][page]}',
            style: const TextStyle(fontSize: 13),
          ),
          key: const ValueKey('window-header-drag-zone'),
        ),
      ),
      windowDrag(
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: (state['ready'] == true ? Colors.green : accent).withValues(
              alpha: .12,
            ),
            borderRadius: BorderRadius.circular(30),
          ),
          child: Row(
            children: [
              if (working || state['preparing'] == true)
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  Icons.circle,
                  size: 8,
                  color: state['ready'] == true ? Colors.green : accent,
                ),
              const SizedBox(width: 8),
              Text(
                state['ready'] == true
                    ? t('代理就绪', 'Proxy ready')
                    : state['active'] == true
                    ? t('连接中', 'Connecting')
                    : t('未开启代理', 'Proxy off'),
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
        key: const ValueKey('window-status-drag-zone'),
      ),
      if (widget.nativeWindow && Platform.isWindows) ...[
        const SizedBox(width: 12),
        WindowCaptionButton.minimize(
          brightness: dark ? Brightness.dark : Brightness.light,
          onPressed: () => windowManager.minimize(),
        ),
        WindowCaptionButton.maximize(
          brightness: dark ? Brightness.dark : Brightness.light,
          onPressed: () async {
            if (await windowManager.isMaximized()) {
              await windowManager.unmaximize();
            } else {
              await windowManager.maximize();
            }
          },
        ),
        WindowCaptionButton.close(
          brightness: dark ? Brightness.dark : Brightness.light,
          onPressed: () => windowManager.close(),
        ),
      ],
    ],
  );
  Widget windowDrag(Widget child, {Key? key, double height = 36}) =>
      widget.nativeWindow && Platform.isWindows
      ? DragToMoveArea(
          key: key,
          child: SizedBox(
            height: height,
            child: Align(alignment: Alignment.centerLeft, child: child),
          ),
        )
      : child;
  Widget heading(String title, String subtitle, List<Widget> actions) {
    final colors = appTheme.colorScheme;
    return Material(
      color: colors.surfaceContainerLow.withValues(alpha: .94),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .45)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final titleBlock = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: appTheme.textTheme.headlineSmall?.copyWith(
                    color: colors.onSurface,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: appTheme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            );
            if (actions.isEmpty) return titleBlock;
            final toolbar = Wrap(spacing: 6, runSpacing: 6, children: actions);
            final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1, 2);
            if (bounds.maxWidth >= (actions.length >= 3 ? 720 : 550) * scale) {
              return Row(
                children: [
                  Expanded(child: titleBlock),
                  const SizedBox(width: 18),
                  toolbar,
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [titleBlock, const SizedBox(height: 12), toolbar],
            );
          },
        ),
      ),
    );
  }

  bool enabledPlansOnly = false;
  final planSearch = TextEditingController();

  Widget plansPage() {
    final enabled = targets.where((item) => item['enabled'] == true).toList();
    final needle = planSearch.text.trim().toLowerCase();
    final matchingIds = {
      if (needle.isNotEmpty)
        for (final p in planets)
          if ("${p['name']} ${p['englishName']}".toLowerCase().contains(needle))
            p['id'],
    };
    final visible = (enabledPlansOnly ? enabled : targets)
        .where(
          (item) =>
              needle.isEmpty ||
              matchingIds.contains(item['planet']) ||
              '#${item['planet']}'.contains(needle),
        )
        .toList();
    void reset() => setState(() {
      planSearch.clear();
      enabledPlansOnly = false;
    });
    final colors = appTheme.colorScheme;
    final search = TextField(
      key: const ValueKey('plan-search'),
      controller: planSearch,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: colors.surface.withValues(alpha: .82),
        prefixIcon: const Icon(Icons.search_rounded, size: 20),
        hintText: t('搜索星球名称或 ID', 'Planet name or ID'),
        suffixIcon: planSearch.text.isEmpty
            ? null
            : IconButton(
                tooltip: t('清空搜索', 'Clear search'),
                icon: const Icon(Icons.close_rounded, size: 18),
                onPressed: () => setState(planSearch.clear),
              ),
        border: OutlineInputBorder(
          borderSide: BorderSide.none,
          borderRadius: BorderRadius.circular(14),
        ),
      ),
    );
    final filters = Wrap(
      spacing: 6,
      children: [
        for (final active in [false, true])
          ChoiceChip(
            showCheckmark: false,
            selected: enabledPlansOnly == active,
            label: Text(
              active
                  ? t('已启用  ${enabled.length}', 'Enabled  ${enabled.length}')
                  : t('全部  ${targets.length}', 'All  ${targets.length}'),
            ),
            onSelected: (_) => setState(() => enabledPlansOnly = active),
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        glass(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LayoutBuilder(
                builder: (context, bounds) {
                  final title = Text(
                    t('星球方案', 'Planet plans'),
                    style: appTheme.textTheme.titleLarge?.copyWith(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  );
                  final actions = Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: working ? null : openAtlas,
                        icon: const Icon(Icons.map_outlined, size: 18),
                        label: Text(t('星图', 'Map')),
                      ),
                      IconButton(
                        tooltip: t('导入', 'Import'),
                        onPressed: working ? null : importPlans,
                        icon: const Icon(
                          Icons.file_download_outlined,
                          size: 20,
                        ),
                      ),
                      IconButton(
                        tooltip: t('导出全部方案', 'Export all plans'),
                        onPressed: working || targets.isEmpty
                            ? null
                            : exportPlans,
                        icon: const Icon(Icons.ios_share_rounded, size: 20),
                      ),
                      IconButton(
                        tooltip: t('恢复上一版方案', 'Restore previous plans'),
                        onPressed: working ? null : restorePlans,
                        icon: const Icon(Icons.restore_rounded, size: 20),
                      ),
                      IconButton(
                        tooltip: t('休眠星', 'Dormant'),
                        onPressed: working ? null : addDormantPlanet,
                        icon: const Icon(Icons.public_off, size: 20),
                      ),
                      Tooltip(
                        message: t(
                          '自动为所有休眠星生成节点与战役',
                          'Give every dormant planet a node and a campaign',
                        ),
                        child: FilterChip(
                          showCheckmark: false,
                          selected: settings['openDormantPlanets'] == true,
                          onSelected: (value) =>
                              setting({'openDormantPlanets': value}),
                          avatar: Icon(
                            settings['openDormantPlanets'] == true
                                ? Icons.check_rounded
                                : Icons.auto_mode,
                            size: 16,
                          ),
                          label: Text(t('自动开放', 'Auto-open')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: working ? null : addPlanet,
                        icon: const Icon(Icons.add, size: 18),
                        label: Text(t('添加星球', 'Add planet')),
                      ),
                    ],
                  );
                  if (bounds.maxWidth <
                      660 * MediaQuery.textScalerOf(context).scale(1)) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [title, const SizedBox(height: 8), actions],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: title),
                      actions,
                    ],
                  );
                },
              ),
              if (targets.isNotEmpty) ...[
                const SizedBox(height: 14),
                LayoutBuilder(
                  builder: (context, bounds) {
                    if (bounds.maxWidth <
                        510 * MediaQuery.textScalerOf(context).scale(1)) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [search, const SizedBox(height: 8), filters],
                      );
                    }
                    return Row(
                      children: [
                        Expanded(child: search),
                        const SizedBox(width: 16),
                        filters,
                      ],
                    );
                  },
                ),
              ],
            ],
          ),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        ),
        const SizedBox(height: 16),
        Expanded(
          child: targets.isEmpty
              ? emptyPlans()
              : visible.isEmpty
              ? Center(
                  child: TextButton.icon(
                    icon: const Icon(Icons.filter_alt_off_outlined),
                    label: Text(t('没有匹配的方案，查看全部', 'No matches · Show all')),
                    onPressed: reset,
                  ),
                )
              : LayoutBuilder(
                  builder: (context, c) {
                    final columns = stablePlanColumns(c.maxWidth, planColumns);
                    planColumns = columns;
                    return GridView.builder(
                      padding: const EdgeInsets.only(bottom: 16),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: columns,
                        mainAxisExtent:
                            236 +
                            100 *
                                (MediaQuery.textScalerOf(context).scale(1) - 1)
                                    .clamp(0, 1),
                        crossAxisSpacing: settings['density'] == 'compact'
                            ? 8
                            : settings['density'] == 'comfortable'
                            ? 20
                            : 14,
                        mainAxisSpacing: settings['density'] == 'compact'
                            ? 8
                            : settings['density'] == 'comfortable'
                            ? 20
                            : 14,
                      ),
                      itemCount: visible.length,
                      itemBuilder: (context, i) => KeyedSubtree(
                        key: ValueKey(visible[i]['planet']),
                        child: planetCard(visible[i]),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget emptyPlans() => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 700),
      child: glass(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.layers_outlined, size: 56, color: accent),
            const SizedBox(height: 22),
            Text(
              t('从一颗星球开始', 'Start with a planet'),
              style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            Text(
              t(
                '添加星球后，为它组合变种、天气与作战规则。',
                'Add a planet, then shape its variants, weather and operations.',
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 26),
            FilledButton.icon(
              onPressed: addPlanet,
              icon: const Icon(Icons.add),
              label: Text(t('创建第一个方案', 'Create your first plan')),
            ),
          ],
        ),
        padding: const EdgeInsets.all(42),
      ),
    ),
  );
  Widget planetCard(Json target) {
    final ids = List<int>.from(target['effects']);
    final summary = ids.isEmpty
        ? t('尚未选择效果', 'No effects selected')
        : ids
              .take(2)
              .map((id) {
                final found = effects.where((e) => e['id'] == id);
                return found.isEmpty ? '#$id' : recordName(found.first, en);
              })
              .join(' · ');
    final operation = target['campaign'] == true || target['force_open'] == true
        ? switch (target['campaign_type'] ?? 0) {
            0 => t('普通作战', 'Standard operations'),
            3 => t('城市作战', 'City operations'),
            4 => t('防守作战', 'Defense operations'),
            _ => t('自定义作战', 'Custom operations'),
          }
        : t('沿用游戏作战', 'Current game operations');
    final active = target['enabled'] == true;
    final colors = appTheme.colorScheme;
    final tone = active ? colors.primary : colors.onSurfaceVariant;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: tone.withValues(alpha: .11),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(
                active
                    ? Icons.public_rounded
                    : Icons.pause_circle_outline_rounded,
                color: tone,
                size: 21,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                layoutBuilder: (current, previous) => Stack(
                  alignment: Alignment.centerLeft,
                  children: [...previous, ?current],
                ),
                child: Text(
                  active ? t('已启用', 'Enabled') : t('已暂停', 'Paused'),
                  key: ValueKey(active),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: appTheme.textTheme.labelMedium?.copyWith(
                    color: tone,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            Switch(
              value: target['enabled'] == true,
              onChanged: working
                  ? null
                  : (value) async {
                      final data = await action('save_target', {
                        'target': {...target, 'enabled': value},
                      });
                      if (data is List && mounted) {
                        setState(() => targets = rows(data));
                      }
                    },
            ),
          ],
        ),
        const SizedBox(height: 10),
        Tooltip(
          message: planetName(target['planet']),
          child: Text(
            planetName(target['planet']),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '#${target['planet']} · ${ids.length} ${t('个效果', 'effects')}',
          style: const TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 6),
        Tooltip(
          message: summary,
          child: Text(
            summary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              color: appTheme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const Spacer(),
        Divider(
          height: 12,
          color: colors.outlineVariant.withValues(alpha: .55),
        ),
        Row(
          children: [
            Expanded(
              child: Tooltip(
                message: operation,
                child: Text(
                  operation,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ),
            IconButton(
              tooltip: t('删除方案', 'Remove plan'),
              visualDensity: VisualDensity.compact,
              onPressed: working
                  ? null
                  : () async {
                      if (!await confirm(
                        t('删除此星球方案？', 'Remove this planet plan?'),
                        t('只移除本地方案。', 'Only this local plan will be removed.'),
                      )) {
                        return;
                      }
                      final data = await action('remove_target', {
                        'planet': target['planet'],
                      });
                      if (data is List && mounted) {
                        setState(() => targets = rows(data));
                      }
                    },
              icon: const Icon(Icons.delete_outline, size: 17),
            ),
            const SizedBox(width: 4),
            FilledButton.tonal(
              onPressed: () => edit(target),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                minimumSize: const Size(60, 36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(t('编辑', 'Edit')),
            ),
          ],
        ),
      ],
    );
    const padding = EdgeInsets.all(16);
    return MotionCard(
      key: ValueKey('planet-motion-${target['planet']}'),
      child: glass(content, padding: padding),
    );
  }

  Widget catalogPage() => EffectDirectory(
    effects: effects,
    english: en,
    refreshing: refreshingEffects,
    onRefresh: refreshEffects,
    surface: (child) => glass(child, padding: const EdgeInsets.all(14)),
  );

  Future<void> refreshEffects() async {
    setState(() => refreshingEffects = true);
    try {
      final next = Json.from(await widget.core.call('bootstrap'));
      final rows = _CpvAppState.rows(next['catalog']?['effects'] ?? const []);
      if (!mounted) return;
      final known = effects.map((row) => row['id']).toSet();
      final added = rows.where((row) => !known.contains(row['id'])).length;
      if (rows.isEmpty) {
        note(t('没有读到效果，已保留原目录。', 'No effects found. Kept the current library.'));
        return;
      }
      setState(() => effects = rows);
      note(
        t(
          '效果目录已更新：新增 $added 条，共 ${rows.length} 条',
          'Effect library updated: $added new, ${rows.length} total',
        ),
      );
    } catch (error) {
      note(error);
    } finally {
      if (mounted) setState(() => refreshingEffects = false);
    }
  }
  Future<void> installCertificateWithAuthorization() async {
    final progress = showDialog<void>(
      context: navigator.currentState!.overlay!.context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(t('安装本机证书', 'Install local certificate')),
          content: Row(
            children: [
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Text(
                  t(
                    '请在 Windows UAC 窗口中授权。授权后自动安装并检查当前用户的信任状态。',
                    'Authorize the Windows UAC dialog. Installation and current-user trust verification then run automatically.',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    try {
      await action('install_certificate');
    } finally {
      if (mounted) {
        navigator.currentState!.pop();
        await progress;
      }
    }
  }

  Future<bool> confirm(String title, String message) async =>
      await showDialog<bool>(
        context: navigator.currentState!.overlay!.context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(t('确认', 'Confirm')),
            ),
          ],
        ),
      ) ??
      false;
  String get connectionStatus {
    final status = state['status']?.toString() ?? '';
    final separator = status.indexOf(' / ');
    if (separator < 0) return status;
    return en
        ? status.substring(separator + 3)
        : status.substring(0, separator);
  }

  Widget connectionPage() => ListView(
    padding: const EdgeInsets.only(bottom: 24),
    children: [
      heading(
        t('连接游戏', 'Connect game'),
        t(
          '仅处理必要的游戏 API，登录与反作弊连接不解密。',
          'Only the required game API is intercepted. Login and anti-cheat remain outside decryption.',
        ),
        [],
      ),
      const SizedBox(height: 24),
      glass(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.power_settings_new, color: accent),
                const SizedBox(width: 12),
                Text(
                  t('变种代理', 'Variant proxy'),
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Switch(
                  value: state['active'] == true,
                  onChanged: working
                      ? null
                      : (value) => action(value ? 'start' : 'stop'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SelectableText(connectionStatus),
            if (state['health']?['statuses'] != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  (state['health']?['statuses'] ?? 0) > 0
                      ? t(
                          '已捕获战况 ${state['health']?['statuses']} 次，改写 ${state['health']?['rewrites'] ?? 0} 次',
                          'Captured ${state['health']?['statuses']} status responses, rewrote ${state['health']?['rewrites'] ?? 0}',
                        )
                      : t(
                          '等待游戏连接；进入游戏后会刷新战况与库存',
                          'Waiting for the game; status and inventory refresh once it connects',
                        ),
                ),
              ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                metric(t('战况', 'Status'), state['health']?['statuses'] ?? 0),
                metric(t('改写', 'Rewrites'), state['health']?['rewrites'] ?? 0),
                metric(
                  t('上游错误', 'Upstream errors'),
                  state['health']?['failures']?['connect'] ?? 0,
                ),
                metric(
                  t('战备许可', 'Permits'),
                  state['health']?['item_catalog']?['permits'] ?? 0,
                ),
                metric(
                  t('库存写入', 'Inventory rows'),
                  state['health']?['inventory']?['added'] ?? 0,
                ),
                metric(
                  t('战团条目', 'Warbond items'),
                  state['health']?['progression']?['warbonds'] ?? 0,
                ),
                metric(
                  t('进度改写', 'Progression rewrites'),
                  state['health']?['progression']?['added'] ?? 0,
                ),
                metric(
                  t('休眠星节点', 'Dormant nodes'),
                  state['health']?['dormant'] ?? 0,
                ),
                metric(
                  t('开放战役', 'Opened campaigns'),
                  state['health']?['opened'] ?? 0,
                ),
              ],
            ),
            const Divider(height: 34),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('使用电脑已有的代理', 'Use the computer’s existing proxy')),
              subtitle: Text(
                t(
                  '通过系统中已配置的 HTTP 代理连接游戏接口。先停止本程序代理再切换。',
                  'Routes game API requests through the HTTP proxy configured in Windows. Stop this app’s proxy before switching.',
                ),
              ),
              value: settings['useSystemProxy'] == true,
              onChanged: working || state['active'] == true
                  ? null
                  : (v) => setting({'useSystemProxy': v}),
            ),
          ],
        ),
      ),
      const SizedBox(height: 18),
      glass(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t('01  本机证书', '01  Local certificate'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            Text(
              state['trusted'] == true
                  ? t('当前用户已信任本机证书', 'Trusted by the current user')
                  : state['certificateExists'] == true
                  ? t('证书已生成，尚未信任', 'Generated, not yet trusted')
                  : t(
                      '首次使用需生成并信任本机证书。',
                      'Generate and trust a local certificate before first use.',
                    ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: working || state['active'] == true
                      ? null
                      : () => action('prepare_certificate'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(132, 48),
                  ),
                  child: Text(t('生成证书', 'Generate')),
                ),
                FilledButton.tonal(
                  onPressed: working || state['certificateExists'] != true
                      ? null
                      : () async {
                          if (await confirm(
                            t('信任本机证书？', 'Trust the local certificate?'),
                            t(
                              '同意后将请求 Windows UAC 授权，仅将此代理的 CA 加入当前用户信任库，用于必要游戏 API 的 HTTPS 解密。',
                              'After confirmation, Windows UAC authorization is requested to add this proxy CA to the current-user trust store for the required game API.',
                            ),
                          )) {
                            await installCertificateWithAuthorization();
                          }
                        },
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(132, 48),
                  ),
                  child: Text(t('安装信任', 'Trust certificate')),
                ),
                TextButton(
                  onPressed: working
                      ? null
                      : () async {
                          if (await confirm(
                            t('移除本程序安装的证书？', 'Remove the owned certificate?'),
                            t(
                              '只移除本程序记录的证书。',
                              'Only the certificate recorded by this app will be removed.',
                            ),
                          )) {
                            await action('remove_certificate');
                          }
                        },
                  style: TextButton.styleFrom(
                    minimumSize: const Size(132, 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 17,
                    ),
                  ),
                  child: Text(t('移除信任', 'Remove trust')),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 18),
      glass(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              t('02  配置 Steam', '02  Connect Steam'),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            Text(
              t(
                '复制启动选项并粘贴到游戏属性 → 通用 → 启动选项。先退出游戏，再重新启动。',
                'Copy launch options into game Properties → General → Launch Options. Fully exit the game before restarting.',
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              children: [
                OutlinedButton.icon(
                  onPressed: working
                      ? null
                      : () async {
                          final result = await action('steam_options');
                          if (result is String) {
                            await Clipboard.setData(
                              ClipboardData(text: result),
                            );
                            note(
                              t('Steam 启动选项已复制', 'Steam launch options copied'),
                            );
                          }
                        },
                  icon: const Icon(Icons.copy, size: 18),
                  label: Text(t('复制启动选项', 'Copy launch options')),
                ),
                FilledButton.icon(
                  onPressed: working || state['ready'] != true
                      ? null
                      : () => action('launch_game'),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(t('通过 Steam 启动', 'Launch via Steam')),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 18),
      glass(
        Row(
          children: [
            const Icon(Icons.folder_open_outlined),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                t(
                  '若代理核心未找到，可手动选择配套运行时的 python.exe。',
                  'If the proxy core is missing, select python.exe from the bundled runtime.',
                ),
              ),
            ),
            TextButton(
              onPressed: working
                  ? null
                  : () async {
                      final file = await openFile(
                        acceptedTypeGroups: [
                          const XTypeGroup(label: 'EXE', extensions: ['exe']),
                        ],
                      );
                      if (file != null) await setting({'runtime': file.path});
                    },
              child: Text(t('选择运行时', 'Locate runtime')),
            ),
          ],
        ),
      ),
    ],
  );
  Widget metric(String label, dynamic n) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    decoration: BoxDecoration(
      color: accent.withValues(alpha: .09),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text('$label  $n'),
  );
  Future<void> openBrowser(Uri uri) async {
    if (uri.scheme != 'https' ||
        !['github.com', 'gh-proxy.com', 'ghfast.top'].contains(uri.host)) {
      return;
    }
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        note(
          t(
            '无法打开浏览器，可复制仓库地址手动访问',
            'Could not open the browser; copy the repository address to open it manually',
          ),
        );
      }
    } catch (e) {
      note(t('打开浏览器失败', 'Could not open the browser'));
    }
  }

  Future<void> checkForUpdates({bool automatic = false}) async {
    if (checkingUpdates || !mounted) return;
    setState(() {
      checkingUpdates = true;
      updateFailed = false;
    });
    try {
      final result = await (widget.updates ?? UpdateClient()).check();
      if (!mounted) return;
      setState(() => latestUpdate = result);
      // 开发环境读不到发行包清单时按 0.0.0 比较，仍能提示新版本。
      if (result.newerThan(currentVersion.isEmpty ? '0.0.0' : currentVersion)) {
        while (mounted &&
            closing == null &&
            (working || navigator.currentState?.canPop() == true)) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        if (!mounted || closing != null) return;
        await showDialog<void>(
          context: navigator.currentState!.overlay!.context,
          builder: (context) => AlertDialog(
            title: Text('${t('发现新版本', 'New version')} ${result.version}'),
            content: SizedBox(
              width: 650,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${t('当前版本', 'Current version')}: '
                      '${currentVersion.isEmpty ? '—' : currentVersion}',
                    ),
                    const SizedBox(height: 16),
                    SelectableText(
                      result.notes.isEmpty
                          ? t('此发行版未提供更新日志', 'No release notes were supplied')
                          : result.notes,
                    ),
                    if (result.sha256.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      SelectableText(
                        'SHA-256: ${result.sha256}',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ],
                    const SizedBox(height: 16),
                    Text(
                      t(
                        '下载会在默认浏览器打开；镜像为第三方下载线路。',
                        'Downloads open in your default browser. Mirrors are third-party download routes.',
                      ),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  TextButton(
                    onPressed: () => openBrowser(result.releaseUri),
                    child: Text(t('查看发行版', 'Release page')),
                  ),
                  OutlinedButton(
                    onPressed: () => openBrowser(result.downloadUri(0)),
                    child: Text(t('GitHub 下载', 'GitHub download')),
                  ),
                  FilledButton(
                    onPressed: () => openBrowser(result.downloadUri(1)),
                    child: Text(t('镜像 1 下载', 'Mirror 1 download')),
                  ),
                  OutlinedButton(
                    onPressed: () => openBrowser(result.downloadUri(2)),
                    child: Text(t('镜像 2 下载', 'Mirror 2 download')),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(t('稍后再说', 'Later')),
                  ),
                ],
              ),
            ],
          ),
        );
      } else if (!automatic) {
        note(t('当前已是最新正式版', 'You are running the latest stable release'));
      }
    } catch (_) {
      if (mounted) {
        setState(() => updateFailed = true);
        if (!automatic) {
          note(
            t(
              '更新检查失败，已尝试 GitHub 和两条镜像线路，请稍后重试',
              'GitHub and both mirror update sources failed; please try again later',
            ),
          );
        }
      }
    } finally {
      if (mounted) setState(() => checkingUpdates = false);
    }
  }

  Future<void> runDiagnostics() async {
    final report = await action('diagnose');
    if (report is! Map || !mounted) return;
    await showDialog<void>(
      context: navigator.currentContext!,
      builder: (context) => AlertDialog(
        title: Text(t('诊断结果', 'Diagnostic results')),
        content: SizedBox(
          width: 600,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final check in report['checks'] as List)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          check['status'] == 'error'
                              ? Icons.error_outline
                              : check['status'] == 'ok'
                              ? Icons.check_circle_outline
                              : Icons.info_outline,
                          color: check['status'] == 'error'
                              ? Colors.red
                              : accent,
                        ),
                        const SizedBox(width: 12),
                        Expanded(child: Text(check['detail'].toString())),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  Future<void> exportDiagnostics() async {
    final file = await getSaveLocation(
      suggestedName:
          'CPV-diagnostics-${DateTime.now().millisecondsSinceEpoch}.json',
    );
    if (file == null) return;
    await Diagnostics.flush();
    if (await action('export_diagnostics', {
          'path': file.path,
          'client': {
            'operating_system': Platform.operatingSystemVersion,
            'language': en ? 'en' : 'zh',
            'theme': settings['theme'],
            'material': settings['material'],
          },
        }) ==
        true) {
      note(t('诊断日志已导出', 'Diagnostic log exported'));
    }
  }

  Widget inventoryPage() => _InventoryPage(
    core: widget.core,
    english: en,
    proxyState: state,
    surface: (child) => glass(child),
    heading: heading,
  );

  Widget specialPage() => _SpecialPage(
    core: widget.core,
    english: en,
    proxyState: state,
    surface: (child) => glass(child),
    heading: heading,
  );

  Widget paletteSwatch(String key) {
    final colors = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: appTheme.brightness,
      dynamicSchemeVariant: ExpressiveTheme.palettes[key]!,
    );
    return ClipOval(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ColoredBox(
            color: colors.primary,
            child: const SizedBox(width: 9, height: 18),
          ),
          ColoredBox(
            color: colors.tertiary,
            child: const SizedBox(width: 9, height: 18),
          ),
        ],
      ),
    );
  }

  Widget settingsPage() => SettingsWorkspace(
    english: en,
    selected: settingsCategory,
    onSelected: (index) => setState(() => settingsCategory = index),
    child: MotionEntrance(
      key: ValueKey('settings-motion-$settingsCategory'),
      child: settingsContents(),
    ),
  );

  Widget settingsContents() => ListView(
    key: PageStorageKey('settings-category-$settingsCategory'),
    primary: false,
    padding: const EdgeInsets.only(bottom: 24),
    children: [
      if (settingsCategory == 0 || settingsCategory == 1)
        glass(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (settingsCategory == 0) ...[
                settingRow(
                  t('语言', 'Language'),
                  t('同时支持中英文名称搜索', 'Search names in either language'),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'zh', label: Text('中文')),
                      ButtonSegment(value: 'en', label: Text('English')),
                    ],
                    selected: {en ? 'en' : 'zh'},
                    onSelectionChanged: (v) => setting({'language': v.first}),
                  ),
                ),
                const SizedBox(height: 10),
                settingRow(
                  t('颜色模式', 'Color mode'),
                  t('浅色、深色或跟随系统', 'Light, dark or follow the system'),
                  DropdownButton<String>(
                    key: themeControl,
                    value: settings['theme'] ?? 'light',
                    items: [
                      for (final v in ['light', 'dark', 'system'])
                        DropdownMenuItem(
                          value: v,
                          child: Text(
                            v == 'light'
                                ? t('浅色', 'Light')
                                : v == 'dark'
                                ? t('深色', 'Dark')
                                : t('跟随系统', 'System'),
                          ),
                        ),
                    ],
                    onChanged: changeTheme,
                  ),
                ),
                const Divider(height: 32),
                settingRow(
                  t('取色来源', 'Color source'),
                  t(
                    '从预设、自定义颜色或当前背景生成配色。',
                    'Generate colors from a preset, a custom color or the current background.',
                  ),
                  DropdownButton<String>(
                    value: colorSource,
                    items: [
                      DropdownMenuItem(
                        value: 'preset',
                        child: Text(t('预设色', 'Preset')),
                      ),
                      DropdownMenuItem(
                        value: 'custom',
                        child: Text(t('自定义色', 'Custom')),
                      ),
                      DropdownMenuItem(
                        value: 'wallpaper',
                        child: Text(t('背景取色', 'From background')),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) setting({'colorSource': value});
                    },
                  ),
                ),
                const SizedBox(height: 12),
                if (colorSource == 'preset')
                  Wrap(
                    spacing: 8,
                    children: [
                      for (var i = 0; i < ExpressiveTheme.seeds.length; i++)
                        ChoiceChip(
                          label: Text(
                            [
                              t('紫', 'Violet'),
                              t('绿', 'Green'),
                              t('棕', 'Brown'),
                              t('蓝', 'Blue'),
                            ][i],
                          ),
                          showCheckmark: false,
                          avatar: CircleAvatar(
                            backgroundColor: presetIndex == i ? appTheme.colorScheme.onSecondaryContainer : Colors.transparent,
                            radius: 10,
                            child: CircleAvatar(backgroundColor: ExpressiveTheme.seeds[i], radius: 8),
                          ),
                          selected: presetIndex == i,
                          onSelected: (_) => setting({'accent': i}),
                        ),
                    ],
                  )
                else if (colorSource == 'custom')
                  OutlinedButton.icon(
                    onPressed: chooseCustomColor,
                    icon: const Icon(Icons.colorize),
                    label: Text(ExpressiveTheme.hex(customColor ?? seed)),
                  )
                else if (wallpaperSeed == null)
                  Text(
                    t(
                      backgroundVideo != null
                          ? '没有可用的壁纸预览图，当前使用预设色。'
                          : '未从背景取得有效颜色，当前使用预设色。',
                      backgroundVideo != null
                          ? 'No wallpaper preview is available; using the preset color.'
                          : 'Using the preset until a background provides a usable color.',
                    ),
                  ),
                const SizedBox(height: 16),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 8),
                  title: Text(t('更多配色设置', 'More color settings')),
                  subtitle: Text(
                    t('配色风格、导入导出和恢复默认', 'Palette, import, export and reset'),
                  ),
                  children: [
                    Text(
                      t('配色风格', 'Palette style'),
                      style: appTheme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      t(
                        '改变主题色的搭配方式。',
                        'Changes how the theme combines colors.',
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final (key, label) in [
                          ('expressive', t('表现力', 'Expressive')),
                          ('tonalSpot', t('柔和', 'Soft')),
                          ('vibrant', t('鲜明', 'Vibrant')),
                          ('fidelity', t('忠于原色', 'Faithful')),
                          ('monochrome', t('单色', 'Monochrome')),
                        ])
                          ChoiceChip(
                            avatar: paletteSwatch(key),
                            label: Text(label),
                            selected: palette == key,
                            showCheckmark: false,
                            onSelected: (selected) {
                              if (selected) setting({'palette': key});
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final (label, fill, ink) in [
                          (
                            t('主要操作', 'Primary action'),
                            appTheme.colorScheme.primary,
                            appTheme.colorScheme.onPrimary,
                          ),
                          (
                            t('已选项目', 'Selection'),
                            appTheme.colorScheme.secondaryContainer,
                            appTheme.colorScheme.onSecondaryContainer,
                          ),
                          (
                            t('内容卡片', 'Card'),
                            appTheme.colorScheme.surfaceContainerHigh,
                            appTheme.colorScheme.onSurface,
                          ),
                        ])
                          Chip(
                            label: Text(label, style: TextStyle(color: ink)),
                            backgroundColor: fill,
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: () => transferTheme(importing: true),
                          icon: const Icon(Icons.file_open_outlined),
                          label: Text(t('导入主题', 'Import theme')),
                        ),
                        TextButton.icon(
                          onPressed: () => transferTheme(importing: false),
                          icon: const Icon(Icons.ios_share),
                          label: Text(t('导出主题', 'Export theme')),
                        ),
                        TextButton.icon(
                          onPressed: () => setting({
                            'theme': 'system',
                            'accent': 0,
                            'colorSource': 'preset',
                            'palette': 'expressive',
                            'customColor': ExpressiveTheme.hex(
                              ExpressiveTheme.seeds.first,
                            ),
                            'customColorOpacity': 1.0,
                            'material': 'frosted',
                            'opacity': .76,
                            'wallpaperOpacity': 1.0,
                            'backgroundFit': 'cover',
                            'backgroundX': 0.0,
                            'backgroundY': 0.0,
                            'backgroundBrightness': 1.0,
                            'backgroundBlur': 0.0,
                            'backgroundOverlay': 0.0,
                            'backgroundOverlayColor': '#000000',
                            'textScale': 1.0,
                            'density': 'normal',
                            'animations': true,
                            'pauseVideoMinimized': true,
                            'pauseVideoGame': true,
                            'scheduledTheme': false,
                            'dayHour': 7,
                            'nightHour': 19,
                          }),
                          icon: const Icon(Icons.restart_alt),
                          label: Text(t('恢复默认主题', 'Reset theme')),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
              if (settingsCategory == 1) ...[
                settingRow(
                  t('自定义背景', 'Custom background'),
                  t(
                    '使用图片或静音循环视频作为背景。',
                    'Use an image or a muted looping video as the background.',
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        key: backgroundControl,
                        onPressed: loadingBackground ? null : chooseBackground,
                        icon: const Icon(Icons.image_outlined),
                        label: Text(t('选择图片', 'Choose image')),
                      ),
                      if (Platform.isWindows) ...[
                        OutlinedButton.icon(
                          key: videoControl,
                          onPressed: loadingBackground ? null : chooseVideo,
                          icon: const Icon(Icons.video_file_outlined),
                          label: Text(t('选择视频', 'Choose video')),
                        ),
                        OutlinedButton.icon(
                          key: workshopControl,
                          onPressed: loadingBackground
                              ? null
                              : () => chooseVideo(workshop: true),
                          icon: const Icon(Icons.wallpaper_outlined),
                          label: const Text('Wallpaper Engine'),
                        ),
                      ],
                      TextButton(
                        key: backgroundClearControl,
                        onPressed:
                            loadingBackground ||
                                (settings['backgroundImage'] == null &&
                                    settings['backgroundVideo'] == null)
                            ? null
                            : () => loadBackground(
                                null,
                                save: true,
                                trigger: backgroundClearControl,
                              ),
                        child: Text(t('恢复默认', 'Restore default')),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 32),
                if (backgroundVideoError case final error?) Text(error),
                if (backgroundVideo != null)
                  Text(
                    File(backgroundVideo!.dataSource).uri.pathSegments.last,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (backgroundImage != null || backgroundVideo != null) ...[
                  Text(t('背景可见度', 'Background visibility')),
                  Slider(
                    value: wallpaperVisibility,
                    label: '${(wallpaperVisibility * 100).round()}%',
                    divisions: 20,
                    onChanged: (value) => setting({'wallpaperOpacity': value}),
                  ),
                  const Divider(height: 32),
                ],
              ],
            ],
          ),
        ),
      if (settingsCategory >= 1 && settingsCategory <= 3) ...[
        if (settingsCategory == 1) const SizedBox(height: 18),
        glass(
          ThemePreferences(
            section: settingsCategory,
            settings: settings,
            english: en,
            change: (value) => setting(value),
            savePreset: () => editPreset(),
            applyPreset: (index) => applyPreset(index),
            renamePreset: (index) => editPreset(index: index),
            removePreset: (index) => removePreset(index),
          ),
        ),
      ],
      if (settingsCategory == 0) ...[
        const SizedBox(height: 18),
        glass(
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(t('卡片样式', 'Card style')),
            subtitle: Text(t('调整背景透出程度', 'Adjust background visibility')),
            children: [
              const SizedBox(height: 12),
              Text(
                t(
                  '磨砂会模糊背景图片，实色卡片使用统一的主题底色。',
                  'Frosted cards blur the background image. Solid cards use an opaque theme surface.',
                ),
              ),
              const SizedBox(height: 20),
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                    value: 'frosted',
                    icon: const Icon(Icons.blur_on),
                    label: Text(t('磨砂', 'Frosted')),
                  ),
                  ButtonSegment(
                    value: 'solid',
                    icon: const Icon(Icons.rectangle_outlined),
                    label: Text(t('实色', 'Solid')),
                  ),
                ],
                selected: {settings['material'] ?? 'frosted'},
                onSelectionChanged: (v) => setting({'material': v.first}),
              ),
              const SizedBox(height: 24),
              Text(t('磨砂卡片遮挡背景的程度', 'Frosted background coverage')),
              const SizedBox(height: 10),
              frostSample(),
              Slider(
                value:
                    frostPreview ??
                    (settings['opacity'] as num? ?? .76).toDouble(),
                min: .2,
                max: 1,
                divisions: 80,
                label:
                    '${((frostPreview ?? (settings['opacity'] as num? ?? .76).toDouble()) * 100).round()}%',
                onChanged: (settings['material'] ?? 'frosted') == 'frosted'
                    ? (v) => setState(() => frostPreview = v)
                    : null,
                onChangeEnd: (settings['material'] ?? 'frosted') == 'frosted'
                    ? (v) {
                        frostPreview = null;
                        setting({'opacity': v});
                      }
                    : null,
              ),
              Text(
                t(
                  '向左可看见更多背景，向右文字更清楚。这个滑条用于磨砂样式。',
                  'Move left to reveal the background or right to improve text contrast. Applies to frosted cards.',
                ),
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      ],
      if (settingsCategory == 4) ...[
        const SizedBox(height: 18),
        glass(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t('诊断与日志', 'Diagnostics & logs'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 16),
              settingRow(
                t('详细记录问题', 'Record troubleshooting details'),
                t(
                  '记录启动、操作耗时与异常，便于排查卡顿或无法启动。',
                  'Records startup, operation timing and errors for troubleshooting.',
                ),
                Switch(
                  value: settings['diagnostics'] == true,
                  onChanged: (v) => setting({'diagnostics': v}),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                t(
                  '检查配置目录、程序文件完整性、证书与代理状态；不会自动启动代理或修改系统设置。日志不含账号、认证信息、请求正文、证书私钥或截图。',
                  'Checks profile access, application files, certificate and proxy status without starting the proxy or changing system settings. Logs exclude account data, credentials, request bodies, private keys and screenshots.',
                ),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  FilledButton.icon(
                    onPressed: working ? null : runDiagnostics,
                    icon: const Icon(Icons.fact_check_outlined),
                    label: Text(t('运行诊断', 'Run diagnostics')),
                  ),
                  OutlinedButton.icon(
                    onPressed: working ? null : exportDiagnostics,
                    icon: const Icon(Icons.download),
                    label: Text(t('导出诊断日志', 'Export diagnostic log')),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                t(
                  '窗口无法打开时，可使用 --diagnostic 启动；启动错误始终记录。',
                  'If the window fails to open, launch with --diagnostic. Startup errors are always recorded.',
                ),
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      ],
      if (settingsCategory == 5) ...[
        const SizedBox(height: 18),
        glass(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t('关于', 'About'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              InkWell(
                key: const ValueKey('version-label-settings'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => tapVersion(context),
                onLongPress: () => unlockHidden(context),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Text(
                    '$title${currentVersion.isEmpty ? '' : ' · $currentVersion'}\n'
                    'Rust + Flutter · Material 3 Expressive\nAGPL-3.0-only',
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text('${t('作者', 'Author')}: 127MU'),
              const SizedBox(height: 8),
              SelectableText(projectUri.toString()),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                children: [
                  OutlinedButton(
                    onPressed: () => openBrowser(projectUri),
                    child: Text(t('打开项目仓库', 'Open repository')),
                  ),
                  FilledButton.icon(
                    onPressed: checkingUpdates ? null : () => checkForUpdates(),
                    icon: const Icon(Icons.download),
                    label: Text(
                      checkingUpdates
                          ? t('正在检查更新…', 'Checking…')
                          : t('检查更新', 'Check for updates'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                t(
                  '每次启动自动检查；GitHub 无法访问时自动尝试两条镜像线路。',
                  'Checks at every launch and tries two mirror routes when GitHub cannot be reached.',
                ),
                style: const TextStyle(fontSize: 12),
              ),
              if (updateFailed)
                Text(
                  t(
                    '本次更新检查未成功，可点击重试。',
                    'The last update check failed; you can retry.',
                  ),
                  style: const TextStyle(fontSize: 12),
                ),
            ],
          ),
        ),
      ],
    ],
  );
  Widget frostSample() {
    final colors = appTheme.colorScheme;
    final solid = settings['material'] == 'solid';
    final opacity =
        frostPreview ?? (settings['opacity'] as num? ?? .76).toDouble();
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [
                    colors.primary,
                    colors.tertiaryContainer,
                    colors.tertiary,
                  ],
                ),
              ),
            ),
          ),
          DecoratedBox(
            key: const ValueKey('frost-preview'),
            decoration: BoxDecoration(
              color: colors.surfaceContainer.withValues(
                alpha: solid ? 1 : opacity,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Text(
                t('卡片预览', 'Card preview'),
                style: appTheme.textTheme.labelLarge,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget settingRow(String title, String subtitle, Widget control) {
    final colors = appTheme.colorScheme;
    final icon = switch (title) {
      '颜色模式' || 'Color mode' => Icons.contrast,
      '取色来源' || 'Color source' => Icons.palette_outlined,
      '自定义背景' || 'Custom background' => Icons.wallpaper_outlined,
      '语言' || 'Language' => Icons.language,
      _ => Icons.tune,
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow.withValues(alpha: .8),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant.withValues(alpha: .45)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: LayoutBuilder(
          builder: (context, c) {
            final description = Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 22, color: colors.onSurfaceVariant),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
            if (c.maxWidth < 520) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [description, const SizedBox(height: 12), control],
              );
            }
            return Row(
              children: [
                Expanded(child: description),
                const SizedBox(width: 24),
                Flexible(child: control),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _DormantPlanet {
  const _DormantPlanet(this.index, this.x, this.y);

  final int index;
  final double x;
  final double y;
}

class _DormantPlanetDialog extends StatefulWidget {
  const _DormantPlanetDialog({required this.english});

  final bool english;

  @override
  State<_DormantPlanetDialog> createState() => _DormantPlanetDialogState();
}

class _DormantPlanetDialogState extends State<_DormantPlanetDialog> {
  final index = TextEditingController();
  final x = TextEditingController(text: '0');
  final y = TextEditingController(text: '0');
  String? error;

  String t(String zh, String en) => widget.english ? en : zh;

  @override
  void dispose() {
    index.dispose();
    x.dispose();
    y.dispose();
    super.dispose();
  }

  void submit() {
    final number = int.tryParse(index.text.trim());
    final dx = double.tryParse(x.text.trim());
    final dy = double.tryParse(y.text.trim());
    if (number == null || number < 0 || number > 10000) {
      setState(
        () => error = t('星球编号需为 0–10000', 'Planet index must be 0-10000'),
      );
      return;
    }
    if (dx == null ||
        dy == null ||
        !dx.isFinite ||
        !dy.isFinite ||
        dx.abs() > 2 ||
        dy.abs() > 2) {
      setState(
        () => error = t('坐标需在 -2 到 2 之间', 'Position must stay within -2..2'),
      );
      return;
    }
    Navigator.pop(context, _DormantPlanet(number, dx, dy));
  }

  Widget field(TextEditingController controller, String label) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(labelText: label),
    ),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('添加休眠星', 'Add dormant planet')),
    content: SizedBox(
      width: 340,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          field(index, t('星球编号', 'Planet index')),
          Row(
            children: [
              Expanded(child: field(x, 'X')),
              const SizedBox(width: 10),
              Expanded(child: field(y, 'Y')),
            ],
          ),
          if (error != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(t('取消', 'Cancel')),
      ),
      FilledButton(onPressed: submit, child: Text(t('添加', 'Add'))),
    ],
  );
}

class _HiddenCodeDialog extends StatefulWidget {
  const _HiddenCodeDialog({required this.english});

  final bool english;

  @override
  State<_HiddenCodeDialog> createState() => _HiddenCodeDialogState();
}

class _HiddenCodeDialogState extends State<_HiddenCodeDialog> {
  final controller = TextEditingController();

  String t(String zh, String en) => widget.english ? en : zh;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void submit(String value) =>
      Navigator.pop(context, value.trim().toLowerCase() == '127_mu');

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('隐藏口令', 'Hidden code')),
    content: TextField(
      controller: controller,
      autofocus: true,
      obscureText: false,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(labelText: t('输入口令', 'Enter code')),
      onSubmitted: submit,
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: Text(t('取消', 'Cancel')),
      ),
      FilledButton(
        onPressed: () => submit(controller.text),
        child: Text(t('确认', 'Confirm')),
      ),
    ],
  );
}

class _InventoryPage extends StatefulWidget {
  const _InventoryPage({
    required this.core,
    required this.english,
    required this.proxyState,
    required this.surface,
    required this.heading,
  });

  final CpvApi core;
  final bool english;
  final Json proxyState;
  final Widget Function(Widget) surface;
  final Widget Function(String, String, List<Widget>) heading;

  @override
  State<_InventoryPage> createState() => _InventoryPageState();
}

enum _ArmoryCatalogKind { weapon, attachment, stratagem }

class _InventoryPageState extends State<_InventoryPage> {
  final add = TextEditingController();
  final trialsPlanet = TextEditingController();
  List<Json> trialEffects = [];
  List<int> trialsSelected = [];
  String? trialMessage;
  final customization = TextEditingController();
  List<Json> weapons = [], attachments = [], attachmentChanges = [];
  List<Json> stratagems = [];
  List<Json> stratagemReference = [];
  Set<int> previewCategories = {};
  Set<int> attachmentUnlockWeapons = {};
  Set<int> weaponsWithAttachmentLicenses = {};
  bool enabled = false, busy = true, loaded = false;
  bool unlockAllWeapons = false;
  bool unlockAllStratagems = false;
  bool unlockEverything = false;
  String? message;
  String t(String zh, String en) => widget.english ? en : zh;

  @override
  void initState() {
    super.initState();
    load();
  }

  String trialLabel(int id) {
    for (final row in trialEffects) {
      if (row['id'] == id) {
        return (widget.english ? row['englishName'] : row['name']) as String? ??
            '#$id';
      }
    }
    return t('未知战备', 'Unknown');
  }

  Future<void> pickTrials() async {
    var query = '';
    final chosen = <int>{...trialsSelected};
    final result = await showDialog<List<int>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) {
          final rows = trialEffects
              .where(
                (row) =>
                    (widget.english ? row['englishName'] : row['name'])
                            .toString()
                            .toLowerCase()
                            .contains(query.toLowerCase()) ||
                    '${row['id']}'.contains(query),
              )
              .toList();
          return AlertDialog(
            title: Text(t('战备试用（最多 3 个）', 'Stratagem trial (up to 3)')),
            content: SizedBox(
              width: 460,
              height: 420,
              child: Column(
                children: [
                  TextField(
                    autofocus: true,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: t('搜索战备名或效果 ID', 'Search name or effect id'),
                    ),
                    onChanged: (value) => refresh(() => query = value),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final row = rows[index];
                        final id = row['id'] as int;
                        final selected = chosen.contains(id);
                        return CheckboxListTile(
                          dense: true,
                          value: selected,
                          title: Text(
                            '${(widget.english ? row['englishName'] : row['name']) ?? '#$id'} · #$id',
                          ),
                          onChanged: (value) {
                            refresh(() {
                              if (value == true) {
                                if (chosen.length < 3) chosen.add(id);
                              } else {
                                chosen.remove(id);
                              }
                            });
                          },
                        );
                      },
                    ),
                  ),
                  Text(
                    t('已选 ${chosen.length}/3', '${chosen.length}/3 selected'),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, chosen.toList()),
                child: Text(t('确定', 'Confirm')),
              ),
            ],
          );
        },
      ),
    );
    if (result != null && mounted) {
      setState(() {
        trialsSelected = result;
        trialMessage = null;
      });
    }
  }

  Future<void> saveTrials() async {
    final planet = int.tryParse(trialsPlanet.text.trim()) ?? 0;
    try {
      await widget.core.call('settings', {
        'trialStratagems': trialsSelected,
        'trialsPlanet': planet,
      });
      if (!mounted) return;
      setState(() {
        trialMessage = t(
          '试用已保存；进游戏或等下一次战况刷新后生效。',
          'Trial saved; it applies on the next status refresh.',
        );
      });
    } catch (error) {
      if (mounted) {
        setState(() => trialMessage = Diagnostics.safe(error.toString()));
      }
    }
  }

  Future<void> load() async {
    try {
      var source = await rootBundle.loadString('assets/armory_catalog.json');
      try {
        // The core merges every weapon and stratagem id the game reported, so
        // new releases show up without editing the packaged catalog.
        final live = await widget.core.call('armory_catalog');
        if (live is Map && live['weapons'] is List) {
          source = jsonEncode(live);
        }
      } catch (_) {
        // Keep the packaged catalog when the core has no capture yet.
      }
      final results = await Future.wait([widget.core.call('inventory_preview')]);
      final plan = Json.from(results[0]);
      final catalog = Json.from(jsonDecode(source));
      // 战备试用：取效果目录里 effectType 32 的临时配发战备，以及当前保存的选择。
      try {
        final boot = Json.from(await widget.core.call('bootstrap'));
        final settings = boot['settings'];
        final saved = settings is Map ? settings : const <String, dynamic>{};
        final effects = _CpvAppState.rows(
          (boot['catalog'] is Map ? (boot['catalog'] as Map)['effects'] : null) ??
              const [],
        );
        final trialRows = effects
            .where((row) => row['effectType'] == 32)
            .toList();
        final chosen = ((saved['trialStratagems'] as List?) ?? const [])
            .cast<int>()
            .toList();
        final planet = saved['trialsPlanet'] as int? ?? 0;
        if (mounted) {
          setState(() {
            trialEffects = trialRows;
            trialsSelected = chosen;
            trialsPlanet.text = planet > 0 ? '$planet' : '';
          });
        }
      } catch (_) {
        // Trial options are optional; the rest of the page still loads.
      }
      final reference = catalog['stratagemReference'] is Map
          ? Json.from(catalog['stratagemReference'] as Map)
          : null;
      if (!mounted) return;
      add.text = (plan['items'] as List).map((row) => row['mixId']).join(', ');
      final overrides = plan['customization'] as List;
      customization.text = overrides.isEmpty
          ? ''
          : const JsonEncoder.withIndent('  ').convert(overrides);
      setState(() {
        weapons = _CpvAppState.rows(catalog['weapons']);
        attachments = _CpvAppState.rows(catalog['attachments']);
        stratagems = _CpvAppState.rows(catalog['stratagems']);
        stratagemReference = reference == null
            ? stratagems
            : _CpvAppState.rows(reference['live'] ?? const []);
        previewCategories = (plan['previewCategories'] as List? ?? [])
            .cast<int>()
            .toSet();
        attachmentUnlockWeapons =
            (plan['attachmentUnlockWeapons'] as List? ?? [])
                .cast<int>()
                .toSet();
        weaponsWithAttachmentLicenses =
            (catalog['attachmentUnlockIds'] as Map<String, dynamic>).keys
                .map(int.parse)
                .toSet();
        attachmentChanges = _CpvAppState.rows(plan['attachmentChanges'] ?? []);
        enabled = plan['enabled'] == true;
        unlockAllWeapons = plan['unlockAllWeapons'] == true;
        unlockAllStratagems = plan['unlockAllStratagems'] == true;
        unlockEverything = plan['unlockEverything'] == true;
        loaded = true;
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => message = t('无法读取军械库方案', 'Could not load the armory plan'),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String hexId(int value) =>
      '0x${value.toRadixString(16).toUpperCase().padLeft(8, '0')}';

  String weaponName(Json weapon) {
    final name =
        (widget.english ? weapon['name'] : weapon['zh'] ?? weapon['name'])
            as String;
    final code = weapon['code'] as String;
    final includesCode =
        code.isNotEmpty &&
        name.toLowerCase().startsWith(code.toLowerCase()) &&
        (name.length == code.length ||
            !RegExp(r'[a-zA-Z0-9]').hasMatch(name[code.length]));
    final label = [
      if (!includesCode) code,
      name,
    ].where((s) => s.isNotEmpty).join(' ');
    return label.isEmpty ? t('未命名武器', 'Unnamed weapon') : label;
  }

  String weaponKind(Json weapon) => switch (weapon['kind']) {
    'primary' => t('主武器', 'Primary'),
    'secondary' => t('副武器', 'Secondary'),
    'throwable' => t('投掷物', 'Throwable'),
    _ => t('支援武器', 'Support weapon'),
  };

  bool hasInventoryId(Json weapon) =>
      weapon['id'] != 0 && weapon['kind'] != 'support';

  String attachmentName(Json attachment) {
    if (attachment['id'] == 0) return t('空配件（占位）', 'Empty slot marker');
    final localized = attachment['zh'] as String?;
    if (!widget.english && localized != null && localized.isNotEmpty) {
      return localized;
    }
    final names = (attachment['names'] as List).cast<String>();
    return names.isEmpty ? t('未命名配件', 'Unnamed attachment') : names.join(' / ');
  }

  String stratagemLabel(Json row) {
    final name =
        (widget.english ? row['name'] : row['zh'] ?? row['name']) as String;
    final code = (row['code'] as String?) ?? '';
    return [
      if (code.isNotEmpty && !name.toLowerCase().startsWith(code.toLowerCase()))
        code,
      name,
    ].join(' ');
  }

  String slotName(int slot) => switch (slot) {
    1 => t('下挂', 'Underbarrel'),
    2 => t('瞄具', 'Optics'),
    3 => t('涂装', 'Paint'),
    4 => t('枪口', 'Muzzle'),
    5 => t('弹匣或散热器', 'Magazine or heatsink'),
    6 => t('弹种', 'Ammo type'),
    7 => t('备用弹种', 'Alternate ammo'),
    8 => t('内部组件', 'Internals'),
    9 => t('扳机', 'Trigger'),
    _ => t('未知槽位', 'Unknown slot'),
  };

  Future<List<Json>?> pickCatalog(
    String title,
    List<Json> rows, {
    required _ArmoryCatalogKind kind,
    Set<int>? checked,
  }) async {
    var query = '';
    return showDialog<List<Json>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) {
          final filtered = <({Json item, String name, String detail})>[];
          for (final item in rows) {
            final name = switch (kind) {
              _ArmoryCatalogKind.weapon => weaponName(item),
              _ArmoryCatalogKind.attachment => attachmentName(item),
              _ArmoryCatalogKind.stratagem =>
                (widget.english ? item['name'] : item['zh'] ?? item['name'])
                    as String,
            };
            final id = item['id'] as int;
            final detail = switch (kind) {
              _ArmoryCatalogKind.weapon => [
                weaponKind(item),
                if (id != 0) hexId(id) else item['entity'],
                if (item['kind'] == 'support')
                  t('仅查看，需通过战略配备使用', 'Browse only. Use as a stratagem.')
                else if (!hasInventoryId(item))
                  t('仅查看，缺少库存 ID', 'Browse only. No inventory ID.'),
              ].join(' · '),
              _ArmoryCatalogKind.attachment => [
                hexId(id),
                ...(item['slots'] as List).cast<int>().map(slotName),
              ].join(' · '),
              _ArmoryCatalogKind.stratagem => [
                (widget.english ? item['categoryEn'] : item['categoryZh'])
                        ?.toString() ??
                    t('分类未核对', 'Category unverified'),
                if ((item['code'] as String?)?.isNotEmpty == true) item['code'],
                if (item['zhStatus'] != 'verified')
                  t('中文未核对', 'Chinese unverified'),
                if (item['codeStatus'] == 'unconfirmed')
                  t('型号未确认', 'Model unconfirmed'),
                if (item['equipChannel'] == 'ship')
                  t('装备：舰船管理 → 战备', 'Equip: Ship Management → Stratagems')
                else if (item['equipChannel'] == 'mission')
                  t('任务目标，不是配装战备', 'Mission objective, not a loadout stratagem')
                else if (item['equipChannel'] == 'event')
                  t('活动奖励，不是常驻配装', 'Event reward, not a persistent loadout'),
                t('战备数据 ID ${hexId(id)}', 'Stratagem data ID ${hexId(id)}'),
              ].join(' · '),
            };
            final aliases = (item['names'] as List?)?.join(' ') ?? '';
            final searchable =
                '$name $detail $id ${item['name'] ?? ''} ${item['zh'] ?? ''} $aliases'
                    .toLowerCase();
            final compact = searchable.replaceAll(RegExp(r'\s+'), '');
            if (query
                .trim()
                .toLowerCase()
                .split(RegExp(r'\s+'))
                .every(
                  (word) => searchable.contains(word) || compact.contains(word),
                )) {
              filtered.add((item: item, name: name, detail: detail));
            }
          }
          return AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 580,
              height: math.min(450.0, MediaQuery.sizeOf(context).height * .58),
              child: Column(
                children: [
                  TextField(
                    autofocus: true,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: t(
                        '搜索名称、型号、槽位或 ID',
                        'Search name, model, slot or ID',
                      ),
                    ),
                    onChanged: (value) => refresh(() => query = value),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: filtered.isEmpty
                        ? Center(
                            child: Text(t('没有匹配条目', 'No matching entries')),
                          )
                        : ListView.builder(
                            itemCount: filtered.length,
                            itemBuilder: (context, index) {
                              final row = filtered[index];
                              if (checked != null) {
                                final id = row.item['id'] as int;
                                return CheckboxListTile(
                                  title: Text(row.name),
                                  subtitle: Text(row.detail),
                                  value: checked.contains(id),
                                  onChanged: !hasInventoryId(row.item)
                                      ? null
                                      : (value) => refresh(() {
                                          if (value == true) {
                                            checked.add(id);
                                          } else {
                                            checked.remove(id);
                                          }
                                        }),
                                );
                              }
                              return ListTile(
                                title: Text(row.name),
                                subtitle: Text(row.detail),
                                onTap: () =>
                                    Navigator.pop(context, [row.item]),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(
                  kind == _ArmoryCatalogKind.stratagem
                      ? t('关闭', 'Close')
                      : t('取消', 'Cancel'),
                ),
              ),
              if (checked != null)
                FilledButton(
                  onPressed: () => Navigator.pop(context, [
                    for (final id in checked) <String, dynamic>{'id': id},
                  ]),
                  child: Text(
                    t('确认选择（${checked.length}）', 'Apply (${checked.length})'),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Future<Json?> pickOne(
    String title,
    List<Json> rows, {
    required _ArmoryCatalogKind kind,
  }) async => (await pickCatalog(title, rows, kind: kind))?.single;

  Future<void> chooseWeapon() async {
    try {
      final selection = await pickCatalog(
        t('选择武器或投掷物', 'Choose weapons or throwables'),
        weapons,
        kind: _ArmoryCatalogKind.weapon,
        checked: parseIds(add.text).toSet(),
      );
      if (!mounted || selection == null) return;
      setState(() {
        add.text = selection.map((row) => row['id']).join(', ');
        message = null;
      });
    } on FormatException catch (error) {
      setState(() => message = error.message);
    }
  }

  Future<void> browseAttachments() async {
    final attachment = await pickOne(
      t('配件目录', 'Attachment catalog'),
      attachments,
      kind: _ArmoryCatalogKind.attachment,
    );
    if (attachment == null || !mounted) return;
    final id = hexId(attachment['id'] as int);
    await Clipboard.setData(ClipboardData(text: id));
    if (mounted) {
      setState(
        () => message =
            '${attachmentName(attachment)} · $id · ${t('已复制 ID', 'ID copied')}',
      );
    }
  }

  Future<void> chooseAttachmentWeapons() async {
    final selection = await pickCatalog(
      t('选择要解锁配件的武器', 'Choose weapons to unlock attachments for'),
      weapons
          .where((item) => weaponsWithAttachmentLicenses.contains(item['id']))
          .toList(),
      kind: _ArmoryCatalogKind.weapon,
      checked: attachmentUnlockWeapons.toSet(),
    );
    if (!mounted || selection == null) return;
    setState(() {
      attachmentUnlockWeapons = selection
          .map((row) => row['id'] as int)
          .toSet();
      if (attachmentUnlockWeapons.isNotEmpty) enabled = true;
      message = null;
    });
  }

  Future<void> addAttachmentChange() async {
    final weapon = await pickOne(
      t('选择要改配件的武器', 'Choose weapon to customize'),
      weapons.where(hasInventoryId).toList(),
      kind: _ArmoryCatalogKind.weapon,
    );
    if (weapon == null || !mounted) return;
    final from = await pickOne(
      t('选择原有配件', 'Choose existing attachment'),
      attachments.where((item) => (item['slots'] as List).isNotEmpty).toList(),
      kind: _ArmoryCatalogKind.attachment,
    );
    if (from == null || !mounted) return;
    final slots = (from['slots'] as List).toSet();
    final candidates = attachments
        .where(
          (item) =>
              item['id'] != from['id'] &&
              (item['slots'] as List).any(slots.contains),
        )
        .toList();
    final to = await pickOne(
      t('选择同槽位的替换配件', 'Choose replacement in the same slot'),
      candidates,
      kind: _ArmoryCatalogKind.attachment,
    );
    if (to == null || !mounted) return;
    setState(() {
      attachmentChanges.removeWhere(
        (rule) => rule['weapon'] == weapon['id'] && rule['from'] == from['id'],
      );
      attachmentChanges.add({
        'weapon': weapon['id'],
        'from': from['id'],
        'to': to['id'],
      });
      message = null;
    });
  }

  String catalogLabel(List<Json> rows, int id, String Function(Json) name) {
    for (final row in rows) {
      if (row['id'] == id) return name(row);
    }
    return hexId(id);
  }

  String selectedWeapons(String text) {
    try {
      return parseIds(
        text,
      ).map((id) => catalogLabel(weapons, id, weaponName)).join(t('、', ', '));
    } on FormatException {
      return '';
    }
  }

  List<int> parseIds(String input) {
    final ids = <int>{};
    for (final value
        in input.split(RegExp(r'[\s,，]+')).where((v) => v.isNotEmpty)) {
      final id = int.tryParse(value);
      if (id == null || id < 1 || id > 0xffffffff) {
        throw FormatException(t('无效的物品 ID', 'Invalid item ID'));
      }
      ids.add(id);
    }
    return ids.toList();
  }

  String inventoryStatus() {
    if (widget.proxyState['ready'] != true) {
      return t(
        '代理尚未就绪，请先在连接页启动代理。',
        'Start the proxy on the Connection page first.',
      );
    }
    final report = (widget.proxyState['health'] as Map?)?['inventory'] as Map?;
    final added = report?['added'] ?? 0;
    return switch (report?['status']) {
      'applied' => t(
        '最近一次库存响应已改写，新增 $added 项。',
        'Latest inventory response: $added added.',
      ),
      'unchanged' => t(
        '游戏已读取库存，这次响应没有变化。',
        'The game fetched inventory. This response was unchanged.',
      ),
      'unsupported_response' => t(
        '游戏返回的库存格式不兼容，响应保持原样。',
        'The inventory response format was unsupported.',
      ),
      'http_error' => t(
        '最近一次库存请求返回 HTTP ${report?['http_status']}。',
        'Latest inventory request returned HTTP ${report?['http_status']}.',
      ),
      'missing_plan' || 'invalid_plan' || 'disabled' => t(
        '上次读取时没有可用的已启用方案。',
        'No enabled, valid plan was available on the last request.',
      ),
      _ => t(
        '本次连接还未收到库存响应。保存方案后，请完全退出游戏，再通过 Steam 启动。',
        'No inventory response yet. Save the plan, exit the game completely, then start it via Steam.',
      ),
    };
  }

  String itemCatalogStatus() {
    final report =
        (widget.proxyState['health'] as Map?)?['item_catalog'] as Map?;
    final added = report?['added'] ?? 0;
    final missing = report?['missing_templates'] ?? 0;
    return switch (report?['status']) {
      'applied' =>
        missing == 0
            ? t('物品目录已补入 $added 项。', 'Added $added items to the item catalog.')
            : t(
                '物品目录已补入 $added 项，另有 $missing 项缺少模板。',
                'Added $added items to the item catalog. No template for $missing items.',
              ),
      'missing_template' => t(
        '物品目录中找不到 $missing 项所需的同类模板。',
        'No matching item catalog template for $missing items.',
      ),
      'unsupported_response' => t(
        '游戏返回的物品目录格式不兼容。',
        'The item catalog response format was unsupported.',
      ),
      'http_error' => t(
        '物品目录请求返回 HTTP ${report?['http_status']}。',
        'Item catalog request returned HTTP ${report?['http_status']}.',
      ),
      'waiting' || null => t(
        '等待游戏读取物品目录。',
        'Waiting for the game to fetch the item catalog.',
      ),
      _ => t(
        '最近一次物品目录响应保持原样。',
        'The latest item catalog response was unchanged.',
      ),
    };
  }

  Future<void> save({bool disable = false}) async {
    setState(() {
      busy = true;
      message = null;
    });
    try {
      final plan = disable
          ? Json.from(await widget.core.call('inventory_preview'))
          : <String, dynamic>{
              'enabled': enabled,
              'unlockAllWeapons': unlockAllWeapons,
              if (unlockAllStratagems) 'unlockAllStratagems': true,
              if (unlockEverything) 'unlockEverything': true,
              if (previewCategories.isNotEmpty)
                'previewCategories': previewCategories.toList()..sort(),
              if (attachmentUnlockWeapons.isNotEmpty)
                'attachmentUnlockWeapons': attachmentUnlockWeapons.toList()
                  ..sort(),
              'items': [
                for (final id in parseIds(add.text))
                  {'mixId': id, 'amount': 1, 'isDiscovered': true},
              ],
              'customization': customization.text.trim().isEmpty
                  ? []
                  : jsonDecode(customization.text),
              if (attachmentChanges.isNotEmpty)
                'attachmentChanges': attachmentChanges,
            };
      if (disable) plan['enabled'] = false;
      await widget.core.call('inventory_preview', plan);
      if (!mounted) return;
      setState(() {
        if (disable) enabled = false;
        message = t(
          '已保存。游戏下次读取库存时会写入解锁项。',
          'Saved. Unlocks are written on the next inventory request.',
        );
      });
    } catch (error) {
      if (mounted) setState(() => message = Diagnostics.safe(error.toString()));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    add.dispose();
    customization.dispose();
    super.dispose();
  }

  Widget armoryHeading(IconData icon, String label) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: theme.colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(
            icon,
            size: 19,
            color: theme.colorScheme.onSecondaryContainer,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            label,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.only(bottom: 20),
    children: [
      widget.heading(
        t('军械库', 'Armory'),
        t(
          '解锁武器、战备、配件和外观；本地配装同样在游戏内解锁。',
          'Unlock weapons, stratagems, attachments and cosmetics.',
        ),
        [],
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            armoryHeading(
              Icons.inventory_2_outlined,
              t('军械库状态', 'Armory status'),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                t('启用库存解锁（实验性）', 'Enable inventory unlock (experimental)'),
              ),
              subtitle: Text(
                t(
                  '需要开启连接页的代理。保存后在游戏下次读取库存时写入解锁项。',
                  'Start the proxy on the Connection page. Changes are written as unlocks on the next inventory request.',
                ),
              ),
              value: enabled,
              onChanged: busy || !loaded
                  ? null
                  : (value) => setState(() => enabled = value),
            ),
            Text(
              t(
                '解锁只改写本机军械库的库存响应，进度仍保存在游戏侧。',
                'Unlock only rewrites the local armory inventory response; progress stays on the game side.',
              ),
            ),
            const SizedBox(height: 8),
            Text(inventoryStatus()),
            if (enabled && widget.proxyState['ready'] == true)
              Text(itemCatalogStatus()),
          ],
        ),
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            armoryHeading(Icons.category_outlined, t('物品分类', 'Categories')),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('解锁军械库全部内容', 'Unlock everything in the armory')),
              subtitle: Text(
                t(
                  '物品目录中的全部类别、全部武器、全部配件和全部战备许可一次性解锁。',
                  'Unlocks every catalog category, weapon, attachment and stratagem permit at once.',
                ),
              ),
              value: unlockEverything,
              onChanged: busy || !loaded
                  ? null
                  : (value) => setState(() {
                      unlockEverything = value;
                      if (value) enabled = true;
                    }),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('解锁所有武器', 'Unlock all weapons')),
              subtitle: Text(
                t(
                  '批量解锁主武器、副武器和投掷物。未发布和未命名条目属于实验性解锁。支援武器需通过战略配备使用。',
                  'Unlock primary weapons, secondary weapons and throwables. Unreleased and unnamed entries are experimental. Support weapons are used as stratagems.',
                ),
              ),
              value: unlockAllWeapons,
              onChanged: busy || !loaded
                  ? null
                  : (value) => setState(() {
                      unlockAllWeapons = value;
                      if (value) enabled = true;
                    }),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(t('解锁所有战备', 'Unlock all stratagems')),
              subtitle: Text(
                t(
                  '保存后，游戏重新读取库存时会写入全部已上线战备许可（包括物品目录未单列的条目），可直接装备。',
                  'After saving, the next inventory refresh writes every released stratagem permit, including entries the item catalog does not list, ready to equip.',
                ),
              ),
              value: unlockAllStratagems,
              onChanged: busy || !loaded
                  ? null
                  : (value) => setState(() {
                      unlockAllStratagems = value;
                      if (value) enabled = true;
                    }),
              secondary: OutlinedButton(
                onPressed: !loaded || busy
                    ? null
                    : () => pickCatalog(
                        t('战备目录', 'Stratagem catalog'),
                        stratagemReference,
                        kind: _ArmoryCatalogKind.stratagem,
                      ),
                child: Text(t('浏览战备', 'Browse stratagems')),
              ),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(t('战备试用', 'Stratagem trial')),
              subtitle: Text(
                t(
                  '临时配发最多 3 个战备到指定星球，任务里可直接选用，不需要先拥有。',
                  'Trial up to three stratagems on one planet; usable in missions without owning them.',
                ),
              ),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: trialsPlanet,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: t('目标星球编号', 'Target planet index'),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton(
                      onPressed: busy || trialEffects.isEmpty ? null : pickTrials,
                      child: Text(
                        t(
                          '选择战备（${trialsSelected.length}/3）',
                          'Choose (${trialsSelected.length}/3)',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.tonal(
                      onPressed: busy || trialEffects.isEmpty
                          ? null
                          : () => saveTrials(),
                      child: Text(t('保存试用', 'Save trial')),
                    ),
                  ],
                ),
                if (trialsSelected.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        for (final id in trialsSelected)
                          Chip(
                            label: Text(
                              '${trialLabel(id)} · #$id',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (trialMessage != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(trialMessage!),
                  ),
              ],
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(t('更多解锁选项', 'More unlock options')),
              children: [
                for (final (category, zh, en) in const [
                  (2, '全部武器配件', 'All weapon attachments'),
                  (3, '商店外观（护甲、头盔和披风）', 'Store armor, helmets and capes'),
                  (4, '载具涂装', 'Vehicle patterns'),
                  (5, '强化增益', 'Boosters'),
                  (7, '动作与表情', 'Emotes'),
                  (8, '胜利姿势', 'Victory poses'),
                  (
                    0,
                    '军债入口（内容仍需奖章购买）',
                    'Warbond access (contents still cost medals)',
                  ),
                  (9, '横幅（实验性）', 'Banners (experimental)'),
                  (23, '称号（实验性）', 'Titles (experimental)'),
                ])
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(t(zh, en)),
                    value: previewCategories.contains(category),
                    onChanged: busy || !loaded
                        ? null
                        : (value) => setState(() {
                            if (value) {
                              previewCategories.add(category);
                              enabled = true;
                            } else {
                              previewCategories.remove(category);
                            }
                          }),
                  ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(t('按武器解锁配件', 'Unlock attachments by weapon')),
                  subtitle: Text(
                    previewCategories.contains(2)
                        ? t('已开启全部武器配件。', 'All weapon attachments are enabled.')
                        : t(
                            '已选 ${attachmentUnlockWeapons.length} 件武器。仅解锁物品目录里已有的配件。',
                            '${attachmentUnlockWeapons.length} weapons selected. Uses attachments from the item catalog.',
                          ),
                  ),
                  trailing: OutlinedButton(
                    onPressed: busy || !loaded || previewCategories.contains(2)
                        ? null
                        : chooseAttachmentWeapons,
                    child: Text(t('选择武器', 'Choose weapons')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            armoryHeading(Icons.view_list_outlined, t('物品列表', 'Items')),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: add,
                    enabled: loaded && !busy,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: t('解锁的物品 ID', 'Unlock item IDs'),
                      hintText: t(
                        '逗号或空格分隔，可输入 0x 十六进制',
                        'Comma or space separated. 0x hex accepted.',
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  onPressed: loaded && !busy ? chooseWeapon : null,
                  icon: const Icon(Icons.add),
                  label: Text(t('选武器', 'Pick weapon')),
                ),
              ],
            ),
            if (selectedWeapons(add.text).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(selectedWeapons(add.text)),
              ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            armoryHeading(Icons.extension_outlined, t('配件', 'Attachments')),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  onPressed: loaded && !busy ? browseAttachments : null,
                  child: Text(t('浏览配件', 'Browse attachments')),
                ),
                OutlinedButton(
                  onPressed: loaded && !busy ? addAttachmentChange : null,
                  child: Text(t('添加配件替换', 'Add attachment replacement')),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              t(
                '替换仅在该武器已有的配件方案中找到原配件时生效。同槽位的配件也可能不兼容。',
                'A replacement applies only to presets containing the selected attachment. Items in the same slot may still be incompatible.',
              ),
            ),
            for (final (index, rule) in attachmentChanges.indexed)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(catalogLabel(weapons, rule['weapon'], weaponName)),
                subtitle: Text(
                  '${catalogLabel(attachments, rule['from'], attachmentName)} → '
                  '${catalogLabel(attachments, rule['to'], attachmentName)}',
                ),
                trailing: IconButton(
                  tooltip: t('移除这项替换', 'Remove this replacement'),
                  onPressed: busy
                      ? null
                      : () => setState(() => attachmentChanges.removeAt(index)),
                  icon: const Icon(Icons.delete_outline),
                ),
              ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(t('配件覆盖（高级）', 'Customization overrides (advanced)')),
              children: [
                TextField(
                  controller: customization,
                  enabled: loaded && !busy,
                  minLines: 3,
                  maxLines: 8,
                  decoration: InputDecoration(
                    labelText: t('配件 JSON 数组', 'Customization JSON array'),
                    helperText:
                        'mixId32, index, activeIndex, slots[8], modes[4]',
                  ),
                ),
              ],
            ),
            const Divider(height: 28),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: busy || !loaded ? null : () => save(),
                  child: Text(t('保存方案', 'Save plan')),
                ),
                OutlinedButton(
                  onPressed: busy || !loaded ? null : () => save(disable: true),
                  child: Text(t('关闭解锁', 'Disable unlock')),
                ),
              ],
            ),
            if (message != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(message!),
              ),
          ],
        ),
      ),
    ],
  );
}

class _SpecialPage extends StatefulWidget {
  const _SpecialPage({
    required this.core,
    required this.english,
    required this.proxyState,
    required this.surface,
    required this.heading,
  });

  final CpvApi core;
  final bool english;
  final Json proxyState;
  final Widget Function(Widget) surface;
  final Widget Function(String, String, List<Widget>) heading;

  @override
  State<_SpecialPage> createState() => _SpecialPageState();
}

class _SpecialPageState extends State<_SpecialPage> {
  final coinCount = TextEditingController(text: '10');
  final coinGap = TextEditingController(text: '2');
  final factor = TextEditingController(text: '10');
  final green = TextEditingController(text: '0');
  final orange = TextEditingController(text: '0');
  final pink = TextEditingController(text: '0');
  final search = TextEditingController();
  List<Json> weapons = const [];
  List<Json> logs = const [];
  int coinMode = 0;
  bool busy = false, loaded = false, logBusy = false;
  bool unlimited = false;
  bool stopRequested = false;
  int repeatCount = 1;
  int sent = 0;
  bool rewardBadges = true;
  Json? weapon;
  Json? last;
  String message = '';

  String t(String zh, String en) => widget.english ? en : zh;

  @override
  void initState() {
    super.initState();
    load();
    refreshLog();
  }

  Future<void> refreshLog() async {
    if (logBusy) return;
    logBusy = true;
    try {
      final reply = Json.from(await widget.core.call('special_log'));
      if (!mounted) return;
      setState(() => logs = _CpvAppState.rows(reply['entries'] ?? const []));
    } catch (_) {
      // A missing log file simply means nothing has run yet.
    } finally {
      logBusy = false;
    }
  }

  @override
  void dispose() {
    stopRequested = true;
    for (final controller in [coinCount, coinGap, factor, green, orange, pink, search]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> load() async {
    try {
      final raw = await rootBundle.loadString('assets/armory_catalog.json');
      final catalog = Json.from(jsonDecode(raw));
      if (!mounted) return;
      setState(() {
        weapons = _CpvAppState.rows(catalog['weapons']);
        loaded = true;
      });
    } catch (error) {
      if (mounted) setState(() => message = Diagnostics.safe(error.toString()));
    }
  }

  bool get ready => widget.proxyState['ready'] == true;

  bool get tokenCaptured =>
      ((widget.proxyState['health'] as Map?)?['special'] as Map?)?['token'] ==
      true;

  int intOf(TextEditingController controller, int fallback) =>
      int.tryParse(controller.text.trim()) ?? fallback;

  String label(Json row) {
    final code = (row['code'] as String?) ?? '';
    final name = (widget.english ? row['name'] : row['zh'] ?? row['name']) as String;
    return [code, name].where((value) => value.isNotEmpty).join(' ');
  }

  Future<void> run(String action, Json params) async {
    final total = unlimited ? -1 : repeatCount;
    stopRequested = false;
    sent = 0;
    setState(() {
      busy = true;
      message = '';
    });
    var failed = false;
    while (!stopRequested && (total < 0 || sent < total) && sent < 100000) {
      failed = !await runOnce(action, params);
      sent++;
      if (mounted) setState(() => sent);
      if (failed) break;
      if (stopRequested || (total >= 0 && sent >= total)) break;
      final gap = intOf(coinGap, 2).clamp(0, 60);
      await Future<void>.delayed(Duration(milliseconds: 300 + gap * 100));
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      message = [
        message,
        if (unlimited || repeatCount > 1)
          t('共执行 $sent 次', 'Ran $sent times'),
        if (stopRequested) t('已停止', 'Stopped'),
      ].where((part) => part.isNotEmpty).join(' · ');
    });
  }

  Future<bool> runOnce(String action, Json params) async {
    try {
      var reply = Json.from(
        await widget.core.call('special', {'action': action, 'params': params}),
      );
      if (reply['pending'] == true) {
        for (var attempt = 0; attempt < 90; attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          final result = Json.from(await widget.core.call('special_result'));
          if (result.isEmpty || result['id'] == null) continue;
          if (result['pending'] == true) continue;
          reply = result;
          break;
        }
      }
      if (!mounted) return true;
      setState(() {
        last = reply;
        message = (reply['message'] ?? '').toString();
      });
      return reply['ok'] != false;
    } catch (error) {
      if (mounted) setState(() => message = Diagnostics.safe(error.toString()));
      return false;
    } finally {
      await refreshLog();
    }
  }

  Future<void> pickWeapon() async {
    var query = '';
    final picked = await showDialog<Json>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, refresh) {
          final rows = weapons
              .where(
                (row) => label(row).toLowerCase().contains(query.toLowerCase()) ||
                    '${row['id']}'.contains(query),
              )
              .take(200)
              .toList();
          return AlertDialog(
            title: Text(t('选择武器', 'Choose a weapon')),
            content: SizedBox(
              width: 520,
              height: 420,
              child: Column(
                children: [
                  TextField(
                    autofocus: true,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: t('搜索型号、名称或 ID', 'Search model, name or ID'),
                    ),
                    onChanged: (value) => refresh(() => query = value),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: ListView.builder(
                      itemCount: rows.length,
                      itemBuilder: (context, index) => ListTile(
                        title: Text(label(rows[index])),
                        subtitle: Text(
                          'ID ${rows[index]['id']} · ${rows[index]['kind']}',
                        ),
                        onTap: () => Navigator.pop(context, rows[index]),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(t('取消', 'Cancel')),
              ),
            ],
          );
        },
      ),
    );
    if (picked != null && mounted) setState(() => weapon = picked);
  }

  Json samples() => {
    'samples': [
      intOf(green, 0),
      intOf(orange, 0),
      intOf(pink, 0),
    ],
  };

  Widget numberField(
    String labelText,
    TextEditingController controller, {
    String? hint,
  }) => TextField(
    controller: controller,
    enabled: !busy,
    keyboardType: TextInputType.number,
    decoration: InputDecoration(labelText: labelText, hintText: hint),
  );

  Widget statusCard() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        ready
            ? t('代理已就绪。进游戏后会自动抓到会话。', 'Proxy ready. The session is captured when the game connects.')
            : t('先在连接页启动代理，再进入游戏。', 'Start the proxy on the Connect page, then open the game.'),
      ),
      const SizedBox(height: 6),
      Text(tokenCaptured ? t('已抓到会话', 'Session captured') : t('尚未抓到会话', 'No session yet')),
      const SizedBox(height: 6),
      Builder(
        builder: (context) {
          final health = widget.proxyState['health'] as Map?;
          final catalog = health?['item_catalog'] as Map?;
          final inventory = health?['inventory'] as Map?;
          final permits = catalog?['permits'] ?? 0;
          final categories = (catalog?['categories'] as Map?)?.length ?? 0;
          final written = inventory?['added'] ?? 0;
          final warbonds = (health?['progression'] as Map?)?['warbonds'] ?? 0;
          return Text(
            t(
              '物品目录：$permits 条战备许可 / $categories 个类别；最近一次库存写入 $written 项；战团条目 $warbonds 条',
              'Catalog: $permits stratagem permits in $categories categories; last inventory write $written rows; $warbonds warbond entries',
            ),
          );
        },
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton(
            onPressed: busy || !ready ? null : () => run('identity', {}),
            child: Text(t('抓取身份', 'Fetch identity')),
          ),
          OutlinedButton(
            onPressed: busy || !ready ? null : () => run('status', {}),
            child: Text(t('刷新状态', 'Refresh status')),
          ),
        ],
      ),
    ],
  );

  Widget coinCard() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(t('币种', 'Currency')),
      const SizedBox(height: 6),
      SegmentedButton<int>(
        segments: [
          ButtonSegment(value: 0, label: Text(t('蓝币', 'Super credits'))),
          ButtonSegment(value: 1, label: Text(t('奖章', 'Medals'))),
          ButtonSegment(value: 2, label: Text(t('黄币', 'Requisition'))),
        ],
        selected: {coinMode},
        onSelectionChanged: busy
            ? null
            : (value) => setState(() => coinMode = value.first),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(child: numberField(t('次数', 'Runs'), coinCount)),
          const SizedBox(width: 12),
          Expanded(child: numberField(t('间隔（秒）', 'Gap (s)'), coinGap)),
        ],
      ),
      const SizedBox(height: 12),
      FilledButton.icon(
        onPressed: busy || !ready || !tokenCaptured
            ? null
            : () => run('coin', {
                'mode': coinMode,
                'count': intOf(coinCount, 0),
                'gap': intOf(coinGap, 0),
              }),
        icon: const Icon(Icons.play_arrow),
        label: Text(t('开始发送', 'Start')),
      ),
    ],
  );

  Widget settleCard() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(weapon == null ? t('未选择武器', 'No weapon selected') : label(weapon!)),
        subtitle: weapon == null ? null : Text('ID ${weapon!['id']}'),
        trailing: OutlinedButton(
          onPressed: busy ? null : pickWeapon,
          child: Text(t('选择', 'Choose')),
        ),
      ),
      Row(
        children: [
          Expanded(child: numberField(t('经验倍率', 'XP factor'), factor)),
          const SizedBox(width: 12),
          Expanded(child: numberField(t('绿样本', 'Green samples'), green)),
        ],
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(child: numberField(t('橙样本', 'Orange samples'), orange)),
          const SizedBox(width: 12),
          Expanded(child: numberField(t('粉样本', 'Pink samples'), pink)),
        ],
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(t('附带奖励徽章', 'Include reward badges')),
        value: rewardBadges,
        onChanged: busy ? null : (value) => setState(() => rewardBadges = value),
      ),
      FilledButton.icon(
        onPressed: busy || !ready || !tokenCaptured
            ? null
            : () => run('settle', {
                if (weapon != null) 'weapon': weapon!['id'],
                'factor': intOf(factor, 1),
                'reward_badges': rewardBadges,
                ...samples(),
              }),
        icon: const Icon(Icons.send),
        label: Text(t('发送结算', 'Send settlement')),
      ),
    ],
  );

  Widget weaponList() {
    final query = search.text.trim().toLowerCase();
    final rows = weapons
        .where(
          (row) => query.isEmpty ||
              label(row).toLowerCase().contains(query) ||
              '${row['id']}'.contains(query),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: search,
          enabled: !busy,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            labelText: t('搜索武器（含新武器）', 'Search weapons (new ones included)'),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 6),
        Text(t('共 ${rows.length} 件', '${rows.length} weapons')),
        const SizedBox(height: 6),
        SizedBox(
          height: 320,
          child: ListView.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final row = rows[index];
              return ListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(label(row)),
                subtitle: Text('ID ${row['id']} · ${row['kind']}'),
                trailing: TextButton(
                  onPressed: busy || !ready || !tokenCaptured
                      ? null
                      : () {
                          setState(() => weapon = row);
                          run('settle', {
                            'weapon': row['id'],
                            'factor': intOf(factor, 1),
                            'reward_badges': rewardBadges,
                            ...samples(),
                          });
                        },
                  child: Text(t('刷经验', 'Farm XP')),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget logCard() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              t('运行日志', 'Run log'),
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          TextButton.icon(
            onPressed: logBusy ? null : refreshLog,
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(t('刷新', 'Refresh')),
          ),
        ],
      ),
      Text(t('最近 ${logs.length} 条', '${logs.length} entries')),
      const SizedBox(height: 6),
      Container(
        height: 220,
        width: double.infinity,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: Theme.of(context).colorScheme.surface.withValues(alpha:.7),
          border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
        ),
        child: logs.isEmpty
            ? Center(child: Text(t('还没有日志', 'No entries yet')))
            : ListView.separated(
                separatorBuilder: (_, _) => const Divider(height:16),
                reverse: true,
                padding: const EdgeInsets.all(8),
                itemCount: logs.length,
                itemBuilder: (context, index) {
                  final row = logs[logs.length - 1 - index];
                  final ok = row['ok'] == true;
                  return Text(
                    '${row['time'] ?? ''}  ${row['action'] ?? ''}  ${row['message'] ?? ''}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: ok ? null : Theme.of(context).colorScheme.error,
                    ),
                  );
                },
              ),
      ),
    ],
  );

  Widget resultCard() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (message.isNotEmpty) Text(message),
      if (last?['result'] != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            const JsonEncoder.withIndent('  ').convert(last!['result']),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.only(bottom: 20),
    children: [
      widget.heading(
        t('特殊功能', 'Special'),
        t('会话、进度与武器经验，全部经本机代理转发。', 'Session, progression and weapon XP, all relayed by the local proxy.'),
        [],
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.repeat, size: 20),
                const SizedBox(width: 10),
                Text(
                  t('刷取次数', 'Repeat count'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final value in [1, 10, 100])
                  ChoiceChip(
                    label: Text('$value'),
                    selected: !unlimited && repeatCount == value,
                    onSelected: busy
                        ? null
                        : (_) => setState(() {
                            repeatCount = value;
                            unlimited = false;
                          }),
                  ),
                ChoiceChip(
                  label: Text(t('无限', 'Unlimited')),
                  selected: unlimited,
                  onSelected: busy
                      ? null
                      : (_) => setState(() => unlimited = true),
                ),
                if (busy)
                  OutlinedButton.icon(
                    onPressed: () => setState(() => stopRequested = true),
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                    label: Text(t('停止', 'Stop')),
                  ),
                Text(t('已执行 $sent 次', 'Ran $sent times')),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              t(
                '只在「发送进度」「隔空结算」「武器经验」三处生效；无限模式会一直循环，直到点停止。',
                'Applies to send progress, remote settlement and weapon XP; unlimited keeps looping until stopped.',
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      widget.surface(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children:[const Icon(Icons.info_outline,size:20), const SizedBox(width:10), Text(t('会话状态','Session status'),style:Theme.of(context).textTheme.titleMedium)]),
            const SizedBox(height:12),
            statusCard(),
          ],
        ),
      ),
      const SizedBox(height:14),
      widget.surface(
        Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(t('发送进度', 'Send progress'), style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            coinCard(),
            const Divider(height: 28),
            Text(t('隔空结算', 'Remote settlement'), style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            settleCard(),
            const Divider(height: 28),
            Text(t('武器经验', 'Weapon XP'), style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            if (loaded) weaponList() else const LinearProgressIndicator(),
            if(message.isNotEmpty||last?['result']!=null)...[
              const Divider(height:28),
              resultCard(),
            ],
          ],
        ),
      ),
      const SizedBox(height:14),
      widget.surface(
        Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          logCard(),
          ],
        ),
      ),
    ],
  );
}

class PlanetPicker extends StatefulWidget {
  const PlanetPicker({
    super.key,
    required this.planets,
    required this.en,
    this.live,
  });
  final List<Json> planets;
  final ValueListenable<List<Json>>? live;
  final bool en;
  @override
  State<PlanetPicker> createState() => _PlanetPickerState();
}

class _PlanetPickerState extends State<PlanetPicker> {
  String query = '';
  @override
  Widget build(BuildContext context) => widget.live == null
      ? picker(widget.planets)
      : ValueListenableBuilder(
          valueListenable: widget.live!,
          builder: (_, planets, _) => picker(planets),
        );

  Widget picker(List<Json> planets) {
    final rows = planets.where((p) => matches(p, query)).toList();
    return Dialog(
      child: SizedBox(
        width: 580,
        height: 620,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.en ? 'Choose a planet' : '选择星球',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              TextField(
                autofocus: true,
                onChanged: (v) => setState(() => query = v),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: widget.en ? 'Name / ID' : '名称 / ID',
                ),
              ),
              const SizedBox(height: 14),
              Expanded(
                child: ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, i) => ListTile(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    title: Text(recordName(rows[i], widget.en)),
                    subtitle: Text('#${rows[i]['id']}'),
                    onTap: () => Navigator.pop(context, rows[i]),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

const groups = {
  'events': ['特殊作战', 'Special operations'],
  'enemies': ['敌人变种', 'Enemy variants'],
  'world': ['环境与路线', 'Environment & routes'],
  'facilities': ['星球设施', 'Planet facilities'],
  'tactical': ['空间站支援', 'Space station support'],
  'tags': ['地图标记', 'Map markers'],
  'stratagems': ['临时战备', 'Temporary stratagems'],
  'equipment': ['临时装备', 'Temporary equipment'],
  'variants': ['特殊战备（实验性）', 'Special stratagems (experimental)'],
  'combat': ['战斗加成与限制', 'Combat bonuses & limits'],
  'supplies': ['弹药与补给', 'Ammo & supplies'],
  'intel': ['情报与侦察', 'Intel'],
  'unknown': ['作用待确认', 'Unconfirmed effects'],
};

const groupHelp = {
  'events': [
    '特殊事件和事件作战相关的效果。',
    'Effects related to special events and operations.',
  ],
  'enemies': [
    '选择酸液、燃烧等敌人变种。',
    'Choose enemy variants such as acid and incendiary strains.',
  ],
  'world': [
    '星球环境和通行路线相关的效果。',
    'Effects related to the planet environment and routes.',
  ],
  'facilities': [
    '星球设施和它们在地图上的显示。',
    'Planet facilities and how they appear on the map.',
  ],
  'tactical': [
    '空间站支援和相关战术行动。',
    'Space station support and related tactical actions.',
  ],
  'tags': ['用于显示或配合敌人变种的地图标记。', 'Map markers displayed with enemy variants.'],
  'stratagems': [
    '在星球上临时提供指定战备，游戏内有数量限制。',
    'Temporarily grants stratagems on the planet. The game limits their number.',
  ],
  'equipment': [
    '在星球上临时提供装备的效果。',
    'Effects that temporarily provide equipment on the planet.',
  ],
  'variants': [
    '特殊战备的候选效果，游戏内表现需要验证。',
    'Candidate special stratagem effects that need in-game verification.',
  ],
  'combat': ['改变战斗中的加成、限制或惩罚。', 'Changes combat bonuses, limits or penalties.'],
  'supplies': ['影响弹药和补给的效果。', 'Effects that affect ammunition and supplies.'],
  'intel': ['影响情报显示和侦察的效果。', 'Effects that affect intelligence and scouting.'],
  'unknown': [
    '已发现条目，具体作用还需要确认。',
    'Discovered entries whose effects need confirmation.',
  ],
};

class EffectLibrary extends StatefulWidget {
  const EffectLibrary({
    super.key,
    required this.effects,
    required this.en,
    required this.selected,
    required this.onToggle,
    this.header,
  });
  final List<Json> effects;
  final bool en;
  final Set<int> selected;
  final void Function(int)? onToggle;
  final Widget? header;
  @override
  State<EffectLibrary> createState() => _EffectLibraryState();
}

class _EffectLibraryState extends State<EffectLibrary> {
  String query = '', group = 'all';
  bool onlySelected = false;
  int? preset;
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  void resetFilters() {
    search.clear();
    setState(() {
      preset = null;
      query = '';
      onlySelected = false;
      group = 'all';
    });
  }

  @override
  Widget build(BuildContext context) {
    final presets = widget.en
        ? [
            'Terminids',
            'Automatons',
            'Illuminate',
            'General',
            'Heavy surges',
            'Global effects',
            'Temporary stratagems',
          ]
        : ['终结族变种', '机器人变种', '光能者变种', '通用变种', '重甲激增类', '全局效果', '临时战备'];
    final rows = widget.effects
        .where(
          (e) =>
              (matches(e, query) ||
                  (variantKeywords[e['id']]?.contains(
                        query.trim().toLowerCase(),
                      ) ??
                      false)) &&
              (preset == null ||
                  (preset == 5
                      ? e['effectType'] == 94
                      : preset == 6
                      ? e['effectType'] == 32
                      : variantGroups.any(
                          (g) => g.$2 == preset && g.$3.contains(e['id']),
                        ))) &&
              (group == 'all' || e['groupKey'] == group) &&
              (!onlySelected || widget.selected.contains(e['id'])),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.header != null) ...[
          widget.header!,
          const SizedBox(height: 20),
        ],
        TextField(
          controller: search,
          onChanged: (v) => setState(() => query = v),
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            filled: true,
            fillColor: Theme.of(
              context,
            ).colorScheme.surface.withValues(alpha: .82),
            suffixIcon: query.isEmpty
                ? null
                : IconButton(
                    tooltip: widget.en ? 'Clear search' : '清空搜索',
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () {
                      search.clear();
                      setState(() => query = '');
                    },
                  ),
            hintText: widget.en
                ? 'Search effect, Chinese name or ID'
                : '搜索效果名称、英文名或 ID',
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 48,
          child: HorizontalCategoryBar(
            children: [
              for (final key in ['all', ...groups.keys])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Tooltip(
                    message: key == 'all'
                        ? (widget.en ? 'Browse all effects.' : '显示全部类别的效果。')
                        : groupHelp[key]![widget.en ? 1 : 0],
                    child: ChoiceChip(
                      label: Text(
                        key == 'all'
                            ? (widget.en ? 'All' : '全部')
                            : groups[key]![widget.en ? 1 : 0],
                      ),
                      selected: group == key,
                      onSelected: (_) => setState(() {
                        group = key;
                        preset = null;
                      }),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Row(
          children: [
            Text(
              '${rows.length} ${widget.en ? 'effects' : '项效果'}',
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: PopupMenuButton<int>(
                tooltip: widget.en ? 'Quick filters' : '快捷筛选',
                initialValue: preset ?? -1,
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: -1,
                    child: Text(widget.en ? 'All effects' : '全部效果'),
                  ),
                  for (var i = 0; i < presets.length; i++)
                    PopupMenuItem(value: i, child: Text(presets[i])),
                ],
                onSelected: (i) {
                  resetFilters();
                  setState(() => preset = i < 0 ? null : i);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.filter_alt_outlined, size: 18),
                      Flexible(
                        child: Text(
                          preset == null
                              ? (widget.en ? 'Quick filters' : '快捷筛选')
                              : presets[preset!],
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
              ),
            ),
            if (widget.onToggle != null)
              FilterChip(
                label: Text(widget.en ? 'Selected only' : '仅显示已选'),
                selected: onlySelected,
                onSelected: (v) => setState(() => onlySelected = v),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: widget.effects.isEmpty
                      ? Text(widget.en ? 'No effects available' : '暂无可用效果')
                      : TextButton.icon(
                          icon: const Icon(Icons.filter_alt_off_outlined),
                          label: Text(
                            widget.en
                                ? 'No matches · Reset filters'
                                : '没有匹配的效果，重置筛选',
                          ),
                          onPressed: resetFilters,
                        ),
                )
              : ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, i) {
                    final row = rows[i];
                    final id = row['id'] as int;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Material(
                        color: widget.selected.contains(id)
                            ? Theme.of(context).colorScheme.secondaryContainer
                            : Theme.of(context).colorScheme.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(16),
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 7,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                          leading: widget.onToggle == null
                              ? const Icon(Icons.auto_awesome_outlined)
                              : Checkbox(
                                  value: widget.selected.contains(id),
                                  onChanged: (_) => widget.onToggle!(id),
                                ),
                          title: Text(
                            recordName(row, widget.en),
                            style: const TextStyle(fontWeight: FontWeight.w500),
                          ),
                          subtitle: Text(
                            '#$id  ·  ${groups[row['groupKey']]?[widget.en ? 1 : 0] ?? row['groupKey']}${row['experimental'] == true ? '  ·  ${widget.en ? 'Experimental' : '实验性'}' : ''}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.info_outline),
                            tooltip: widget.en ? 'View details' : '查看详情',
                            onPressed: () => showEffectDetails(row),
                          ),
                          onTap: widget.onToggle == null
                              ? () => showEffectDetails(row)
                              : () => widget.onToggle!(id),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> showEffectDetails(Json row) {
    final en = widget.en;
    final temporary = row['effectType'] == 32;
    final description =
        row['stratagemDetails']?[en ? 'en' : 'zh'] ??
        (en
            ? row['englishDescription']
            : row['description'] ?? row['reference_note']);
    final paragraphs = [
      '#${row['id']}',
      if (description is String && description.trim().isNotEmpty) description,
      if (temporary) ...[
        en
            ? 'How to use\nSelect this effect in a planet plan, then save the plan. The game can offer the stratagem as a temporary option when war status refreshes.'
            : '使用方法\n在星球方案的“效果”中勾选此项并保存。游戏刷新战况后，可用的战备会作为临时选项出现。',
        en
            ? 'The game limits how many temporary stratagems can be used at once. Extra selections may not appear.'
            : '游戏限制同时可用的临时战备数量。选得太多时，部分战备可能不会出现。',
      ],
      if (row['experimental'] == true)
        en
            ? 'In-game availability still needs verification.'
            : '此条目仍需验证在游戏中是否可用。',
    ];
    return showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(recordName(row, en)),
        content: SelectableText(paragraphs.join('\n\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(en ? 'Close' : '关闭'),
          ),
        ],
      ),
    );
  }
}

class PlanetEditor extends StatefulWidget {
  const PlanetEditor({
    super.key,
    required this.target,
    required this.effects,
    required this.planets,
    required this.en,
    this.templates = const [],
    this.frosted = false,
    this.frostOpacity = .76,
    this.onSave,
  });
  final Json target;
  final List<Json> effects, planets;
  final List<Json> templates;
  final bool en;
  final bool frosted;
  final double frostOpacity;
  final Future<void> Function(Json)? onSave;
  @override
  State<PlanetEditor> createState() => _PlanetEditorState();
}

class _PlanetEditorState extends State<PlanetEditor> {
  late Json draft;
  late Set<int> selected;
  int tab = 0;
  bool saving = false;
  bool confirming = false;

  bool get changed =>
      jsonEncode({...draft, 'effects': selected.toList()}) !=
      jsonEncode(widget.target);

  Future<void> requestClose() async {
    if (saving || confirming || !mounted) return;
    if (changed) {
      confirming = true;
      final discard = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(t('放弃未保存的修改？', 'Discard unsaved changes?')),
          content: Text(
            t(
              '关闭后，本次修改将丢失。',
              'Your edits will be lost if you close this plan.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(t('继续编辑', 'Keep editing')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(t('放弃修改', 'Discard')),
            ),
          ],
        ),
      );
      confirming = false;
      if (discard != true) return;
    }
    if (mounted && ModalRoute.isCurrentOf(context) == true) {
      Navigator.pop(context);
    }
  }

  String? saveError;
  String t(String zh, String en) => widget.en ? en : zh;
  @override
  void initState() {
    super.initState();
    draft = {...widget.target};
    selected = Set<int>.from(widget.target['effects']);
  }

  void toggle(int id) {
    if (!selected.contains(id) && selected.length >= 32) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(t('最多选择 32 个效果', 'Maximum 32 effects'))),
      );
      return;
    }
    setState(
      () => selected.contains(id) ? selected.remove(id) : selected.add(id),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.planets.where((p) => p['id'] == draft['planet']);
    return PopScope<Json>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) requestClose();
      },
      child: editor(p),
    );
  }

  Future<void> chooseTemplate() async {
    final result = await showDialog<Set<int>>(
      context: context,
      builder: (_) => PlanTemplates(
        english: widget.en,
        current: selected,
        templates: {
          for (final row in widget.templates)
            if (row['planet'] != draft['planet'] && row['effects'] is List)
              row['planet'] as int: Set<int>.from(row['effects']),
        },
        names: {
          for (final row in widget.planets)
            row['id'] as int: recordName(row, widget.en),
        },
        effects: {
          for (final row in widget.effects)
            row['id'] as int: recordName(row, widget.en),
        },
      ),
    );
    if (mounted && result != null) setState(() => selected = result);
  }

  Future<void> previewChanges() async {
    final previous = Set<int>.from(widget.target['effects']);
    final added = selected.difference(previous);
    final removed = previous.difference(selected);
    final names = {
      for (final row in widget.effects) row['id']: recordName(row, widget.en),
    };
    final fields = {
      'enabled': t('启用方案', 'Enabled'),
      'campaign': t('添加作战', 'Add operations'),
      'campaign_type': t('作战类型', 'Operation type'),
      'campaign_race': t('敌人', 'Enemy'),
      'owner': t('控制方', 'Owner'),
      'force_open': t('开放星球', 'Open planet'),
      'open_regions': t('开放区域', 'Open areas'),
      'initialize_regions': t('补齐区域', 'Add areas'),
      'campaign_count': t('可选作战数', 'Operation count'),
      'defense_source': t('进攻来源', 'Attack source'),
      'defense_level': t('防守等级', 'Defense level'),
      'defense_hours': t('防守时长', 'Defense hours'),
      'defense_count': t('防守数量', 'Defense count'),
    };
    String display(String key, dynamic value) {
      if (value == null) return t('默认', 'Default');
      if (value is bool) return value ? t('开', 'On') : t('关', 'Off');
      if (key == 'campaign_type') {
        return {
              0: t('普通', 'Standard'),
              1: t('侦察', 'Recon'),
              2: t('高优先级', 'High priority'),
              3: t('城市', 'City'),
              4: t('防守', 'Defense'),
            }[value] ??
            '$value';
      }
      if (key == 'campaign_race' || key == 'owner') {
        return {
              0: t('自动', 'Auto'),
              1: t('超级地球', 'Super Earth'),
              2: t('终结族', 'Terminids'),
              3: t('机器人', 'Automatons'),
              4: t('光能者', 'Illuminate'),
            }[value] ??
            '$value';
      }
      return '$value';
    }

    await showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(t('预览修改', 'Review changes')),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t('仅对比本次编辑前后的本地方案。', 'Local changes since opening the editor.'),
              ),
              const SizedBox(height: 12),
              if (!changed) Text(t('暂无修改', 'No changes')),
              if (variantGroups
                      .where((g) => g.$2 == 4 && g.$3.any(selected.contains))
                      .length >
                  1)
                Text(
                  t(
                    '选中了多种重甲激增标记，建议只保留一种。',
                    'Multiple heavy surge markers selected. Keep one.',
                  ),
                ),
              for (final g in variantGroups)
                if (g.$3.length == 2 &&
                    g.$3.any(selected.contains) &&
                    !g.$3.every(selected.contains))
                  Text(
                    t(
                      '「${g.$1}」只选了部分关联效果，请核对图标与实际效果。',
                      '${names[g.$3.first] ?? g.$1}: check the effect and icon pairing.',
                    ),
                  ),
              if (selected.intersection({1373, 1374, 1375}).length > 1)
                Text(
                  t(
                    '已选择多种风暴，建议在天气页保留一种。',
                    'Multiple storms selected. Choose one in Weather.',
                  ),
                ),
              for (final key in fields.keys)
                if (widget.target[key] != draft[key])
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Text(
                      '${fields[key]}   ${display(key, widget.target[key])} → ${display(key, draft[key])}',
                    ),
                  ),
              for (final group in [added, removed])
                for (final id in group)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      group == added
                          ? Icons.add_circle_outline
                          : Icons.remove_circle_outline,
                    ),
                    title: Text(
                      '${names[id] ?? t("未知效果", "Unknown effect")} · #$id',
                    ),
                  ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(t('返回编辑', 'Back to editor')),
          ),
        ],
      ),
    );
  }

  Widget editorTitle(Iterable<Json> planets) {
    final colors = Theme.of(context).colorScheme;
    final id = draft['planet'];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 12, 16),
      child: Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Icon(
                Icons.public_rounded,
                color: colors.onPrimaryContainer,
                size: 24,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  planets.isEmpty
                      ? t('星球方案', 'Planet plan')
                      : recordName(planets.first, widget.en),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 22,
                    height: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '#$id  ·  ${draft['enabled'] == true ? t('已启用', 'Enabled') : t('已暂停', 'Paused')}',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (changed)
            Text(
              t('未保存', 'Unsaved'),
              style: TextStyle(
                color: colors.primary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (widget.templates.any((row) => row['planet'] != draft['planet']))
            IconButton(
              onPressed: saving ? null : chooseTemplate,
              tooltip: t('套用方案模板', 'Use plan template'),
              icon: const Icon(Icons.copy_all_outlined),
            ),
          IconButton(
            onPressed: saving ? null : previewChanges,
            tooltip: t('预览修改', 'Review changes'),
            icon: const Icon(Icons.difference_outlined),
          ),
          IconButton(
            onPressed: saving ? null : requestClose,
            tooltip: t('关闭', 'Close'),
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }

  Widget editorNavigation() {
    final colors = Theme.of(context).colorScheme;
    final sections = [
      (Icons.auto_awesome_outlined, t('效果', 'Effects')),
      (Icons.tune_rounded, t('星球设置', 'Planet settings')),
      (Icons.cloud_outlined, t('天气', 'Weather')),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final showIcons =
            box.maxWidth >=
            (widget.en ? 510 : 390) * MediaQuery.textScalerOf(context).scale(1);
        return Material(
          color: colors.surface.withValues(alpha: .72),
          borderRadius: BorderRadius.circular(18),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Row(
              children: [
                for (var index = 0; index < sections.length; index++)
                  Expanded(
                    child: Semantics(
                      selected: tab == index,
                      child: TextButton(
                        onPressed: saving
                            ? null
                            : () {
                                if (tab == index) return;
                                FocusScope.of(context).unfocus();
                                setState(() => tab = index);
                              },
                        style: TextButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 10,
                          ),
                          backgroundColor: tab == index
                              ? colors.secondaryContainer
                              : Colors.transparent,
                          foregroundColor: tab == index
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            if (showIcons) ...[
                              Icon(sections[index].$1, size: 18),
                              const SizedBox(width: 8),
                            ],
                            Flexible(
                              child: Text(
                                sections[index].$2,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontWeight: tab == index
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget section(List<Widget> children) => Material(
    color: Theme.of(context).colorScheme.surface.withValues(alpha: .74),
    borderRadius: BorderRadius.circular(18),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );

  Widget editor(Iterable<Json> p) {
    return EditorDismissMotion(
      enabled: !saving,
      onDismissRequested: requestClose,
      builder: (context, dragHeader) => ClipRRect(
        borderRadius: BorderRadius.circular(ExpressiveTheme.panelRadius),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(
            sigmaX: widget.frosted ? 14 : 0,
            sigmaY: widget.frosted ? 14 : 0,
          ),
          child: Material(
            borderRadius: BorderRadius.circular(ExpressiveTheme.panelRadius),
            clipBehavior: Clip.antiAlias,
            color: Theme.of(context).colorScheme.surfaceContainerHigh
                .withValues(alpha: widget.frosted ? widget.frostOpacity : 1),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                dragHeader(editorTitle(p)),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: editorNavigation(),
                ),
                const SizedBox(height: 14),
                Expanded(
                  child: IgnorePointer(
                    ignoring: saving,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Offstage(
                            offstage: tab != 0,
                            child: ExcludeFocus(
                              excluding: tab != 0,
                              child: TickerMode(
                                enabled: tab == 0,
                                child: EffectLibrary(
                                  effects: widget.effects,
                                  en: widget.en,
                                  selected: selected,
                                  onToggle: toggle,
                                ),
                              ),
                            ),
                          ),
                          if (tab != 0)
                            MotionEntrance(
                              key: ValueKey('editor-tab-motion-$tab'),
                              child: tab == 1 ? operations() : weather(),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                const Divider(height: 1),
                if (widget.effects
                        .where(
                          (e) =>
                              e['effectType'] == 32 &&
                              selected.contains(e['id']),
                        )
                        .length >
                    1)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                    child: Text(
                      t(
                        '游戏内的临时配发战备有数量限制，超出时可能无法正常使用。',
                        'The game limits temporary stratagems. Extra selections may not work in-game.',
                      ),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                if (saveError != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 8,
                    ),
                    child: Text(
                      saveError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            SizedBox.square(
                              dimension: 24,
                              child: CircularProgressIndicator(
                                value: selected.length / 32,
                                strokeWidth: 3,
                                backgroundColor: Theme.of(
                                  context,
                                ).colorScheme.outlineVariant,
                                color: selected.length >= 32
                                    ? Theme.of(context).colorScheme.error
                                    : null,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Flexible(
                              child: Text(
                                '${selected.length} / 32  ${t('个效果', 'effects')}',
                                style: Theme.of(context).textTheme.labelLarge,
                              ),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        onPressed: saving ? null : requestClose,
                        child: Text(t('取消', 'Cancel')),
                      ),
                      const SizedBox(width: 12),
                      FilledButton.icon(
                        onPressed: saving
                            ? null
                            : () async {
                                if (operationMode == 4 &&
                                    (draft['defense_source'] as num? ?? -1) <
                                        0) {
                                  setState(
                                    () => saveError = t(
                                      '请选择发起进攻的星球。',
                                      'Choose the planet launching the attack.',
                                    ),
                                  );
                                  return;
                                }
                                draft['effects'] = selected.toList();
                                setState(() {
                                  saving = true;
                                  saveError = null;
                                });
                                try {
                                  await widget.onSave?.call(draft);
                                  if (context.mounted) {
                                    Navigator.pop(context, draft);
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    setState(() {
                                      saving = false;
                                      saveError = e.toString();
                                    });
                                  }
                                }
                              },
                        icon: saving
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.check, size: 18),
                        label: Text(
                          saving ? t('保存中', 'Saving') : t('保存方案', 'Save plan'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  int get operationMode {
    final type = (draft['campaign_type'] as num? ?? 0).toInt();
    if (draft['campaign'] == true || draft['force_open'] == true || type == 4) {
      return [0, 3, 4].contains(type) ? type : -2;
    }
    return draft['initialize_regions'] == true ||
            draft['open_regions'] == true ||
            (draft['owner'] as num? ?? 0) != 0 ||
            (draft['campaign_race'] as num? ?? 0) != 0
        ? -2
        : -1;
  }

  void selectOperationMode(int value) {
    setState(() {
      draft['campaign'] = value != -1;
      draft['force_open'] = value != -1;
      draft['campaign_type'] = value == -1 ? 0 : value;
      draft['initialize_regions'] = false;
      draft['open_regions'] = value == 3;
      draft['campaign_count'] ??= 20;
      final race = (draft['campaign_race'] as num? ?? 0).toInt();
      draft['campaign_race'] = value == -1 || race < 2 ? 0 : race;
      draft['owner'] = draft['campaign_race'];
      if (value == 4) {
        draft['owner'] = 1;
        final enemies = widget.planets.where(
          (p) => p['id'] != draft['planet'] && [2, 3, 4].contains(p['owner']),
        );
        draft['campaign_race'] = race >= 2
            ? race
            : enemies.isEmpty
            ? 2
            : enemies.first['owner'];
        selectDefenseSource();
      }
    });
  }

  void selectDefenseSource() {
    final candidates = widget.planets.where(
      (p) => p['id'] != draft['planet'] && p['owner'] == draft['campaign_race'],
    );
    if (!candidates.any((p) => p['id'] == draft['defense_source'])) {
      draft['defense_source'] = candidates.isEmpty
          ? -1
          : candidates.first['id'];
    }
  }

  Widget operations() {
    final mode = operationMode;
    final race = (draft['campaign_race'] as num? ?? 0).toInt();
    final source = widget.planets.where(
      (p) => p['id'] == draft['defense_source'],
    );
    final sourceName = source.isNotEmpty
        ? recordName(source.first, widget.en)
        : (draft['defense_source'] as num? ?? -1) >= 0
        ? '#${draft['defense_source']}'
        : t('选择星球', 'Choose a planet');
    return ListView(
      key: const PageStorageKey('planet-operations'),
      children: [
        section([
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.power_settings_new_rounded),
            title: Text(t('启用方案', 'Enable plan')),
            subtitle: Text(
              t(
                '开启后应用这颗星球的作战和效果设置。关闭后暂停应用，已保存的设置会保留。',
                'Applies this planet’s operations and effects. Turn off to pause the plan while keeping its saved settings.',
              ),
            ),
            value: draft['enabled'] == true,
            onChanged: (v) => setState(() => draft['enabled'] = v),
          ),
        ]),
        const SizedBox(height: 12),
        section([
          Text(
            t('作战类型', 'Operation type'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final item in [
                (-1, t('保持原样', 'Keep as is')),
                (0, t('普通作战', 'Standard operations')),
                (3, t('城市作战', 'City operations')),
                (4, t('防守作战（实验性）', 'Defense operations (experimental)')),
                if (mode == -2) (-2, t('保留已有设置', 'Keep saved settings')),
              ])
                ChoiceChip(
                  label: Text(item.$2),
                  selected: mode == item.$1,
                  onSelected: (selected) {
                    if (selected && item.$1 != -2) selectOperationMode(item.$1);
                  },
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 20),
            child: Text(switch (mode) {
              -1 => t(
                '不改变游戏原本的作战安排。',
                'Leaves the game’s original operations unchanged.',
              ),
              3 => t(
                '尝试添加城市作战，并自动准备所需区域。没有可用城市区域时改用普通作战。',
                'Tries to add city operations and prepares the required areas. Uses standard operations if no city areas are available.',
              ),
              4 => t(
                '守卫这颗星球。选择敌人及其出发星球，其余选项通常不用改。此功能仍在验证中。',
                'Defend this planet. Choose the enemy and its source planet; other options usually need no changes. This feature is still being verified.',
              ),
              -2 => t(
                '保留原方案的设置。需要调整时展开“更多设置”。',
                'Keeps your saved settings. Open More settings to adjust them.',
              ),
              _ => t(
                '尝试让这颗星球可以游玩，自动添加作战并准备可用区域。一般选择这一项即可。',
                'Tries to make the planet playable by adding operations and preparing available areas. This is the usual choice.',
              ),
            }, style: Theme.of(context).textTheme.bodySmall),
          ),
          if (mode != -1) ...[
            Text(
              t('敌人', 'Enemy'),
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final item in [
                  if (mode != 4 || race == 0) (0, t('自动选择', 'Automatic')),
                  if (race == 1) (1, t('沿用旧设置', 'Keep legacy setting')),
                  (2, t('终结族', 'Terminids')),
                  (3, t('机器人', 'Automatons')),
                  (4, t('光能者', 'Illuminate')),
                ])
                  ChoiceChip(
                    label: Text(item.$2),
                    selected: race == item.$1,
                    onSelected: (selected) {
                      if (!selected) return;
                      setState(() {
                        draft['campaign_race'] = item.$1;
                        if (item.$1 < 2) draft['initialize_regions'] = false;
                        if (mode == 4) {
                          draft['owner'] = 1;
                          selectDefenseSource();
                        } else if (draft['force_open'] == true) {
                          draft['owner'] = item.$1;
                        }
                      });
                    },
                  ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                race == 0
                    ? t(
                        '自动选择会沿用星球上的敌人；无法识别时使用终结族。',
                        'Automatic keeps the planet’s enemy, using Terminids if it cannot be identified.',
                      )
                    : t(
                        '设置这颗星球的作战中出现哪一方敌人。',
                        'Chooses the enemy faction for this planet’s operations.',
                      ),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
          if (mode == 4) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () async {
                final chosen = await showDialog<Json>(
                  context: context,
                  builder: (context) => PlanetPicker(
                    planets: widget.planets
                        .where((p) => p['id'] != draft['planet'])
                        .toList(),
                    en: widget.en,
                  ),
                );
                if (chosen != null && mounted) {
                  setState(() => draft['defense_source'] = chosen['id']);
                }
              },
              icon: const Icon(Icons.public),
              label: Text('${t('敌人从哪来', 'Enemy source planet')} · $sourceName'),
            ),
            Text(
              t(
                '敌人从这颗星球发起进攻。请选择由上方所选敌人控制的星球。',
                'The enemy attacks from this planet. Choose a planet controlled by the enemy selected above.',
              ),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ]),
        const SizedBox(height: 12),
        section([advancedOperations()]),
        const SizedBox(height: 24),
        Text(
          t(
            '点击“保存方案”后生效。如果地图没有变化，请退出星图再打开，等待战况刷新。',
            'Save the plan to apply it. If the map does not change, close and reopen it and wait for war status to refresh.',
          ),
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget advancedOperations() => ExpansionTile(
    key: const PageStorageKey('planet-advanced-settings'),
    title: Text(t('更多设置', 'More settings')),
    subtitle: Text(
      t(
        '一般不用改；没有作战时可在这里调整',
        'Usually unchanged; adjust here if operations are missing',
      ),
    ),
    tilePadding: EdgeInsets.zero,
    children: [
      SwitchListTile(
        title: Text(t('开放星球', 'Open planet')),
        subtitle: Text(
          t(
            '开启后，尝试让没有作战的星球可以游玩，并自动添加作战。选择普通或城市作战时已自动开启。',
            'Tries to make a planet with no operations playable and adds operations automatically. Already enabled for standard and city operations.',
          ),
        ),
        value: draft['force_open'] == true,
        onChanged: (v) => setState(() => draft['force_open'] = v),
      ),
      select(
        'owner',
        t('谁控制星球', 'Who controls the planet'),
        [
          t('保留原样', 'Unchanged'),
          t('超级地球', 'Super Earth'),
          t('终结族', 'Terminids'),
          t('机器人', 'Automatons'),
          t('光能者', 'Illuminate'),
        ],
        hint: t(
          '选择超级地球或敌人控制这颗星球。“保留原样”不修改控制方。',
          'Choose Super Earth or an enemy to control the planet. Unchanged keeps its current owner.',
        ),
      ),
      const SizedBox(height: 16),
      SwitchListTile(
        title: Text(t('添加作战', 'Add operations')),
        subtitle: Text(
          draft['force_open'] == true
              ? t(
                  '已随“开放星球”开启。要单独关闭，请先关闭“开放星球”。',
                  'Enabled by Open planet. Turn that off first to disable this separately.',
                )
              : draft['campaign_type'] == 4
              ? t('防守作战需要开启此项。', 'Required for defense operations.')
              : t(
                  '开启后，星球没有作战时尝试添加作战入口。关闭后不再添加。',
                  'Adds an operation entry if the planet has none. Turn off to stop adding it.',
                ),
        ),
        value: draft['campaign'] == true || draft['force_open'] == true,
        onChanged: draft['force_open'] == true || draft['campaign_type'] == 4
            ? null
            : (v) => setState(() {
                draft['campaign'] = v;
                if (!v) draft['initialize_regions'] = false;
              }),
      ),
      select(
        'campaign_type',
        t('特殊作战', 'Special operations'),
        [
          t('普通作战', 'Standard operations'),
          t('侦察作战', 'Recon operations'),
          t('高优先级作战', 'High-priority operations'),
          t('城市作战', 'City operations'),
          t('防守（实验性）', 'Defense (experimental)'),
        ],
        hint: t(
          '需要侦察或高优先级作战时再改。不确定时选普通作战。',
          'Change only if you want recon or high-priority operations. Otherwise choose standard operations.',
        ),
      ),
      if (draft['campaign'] == true || draft['force_open'] == true)
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: TextFormField(
            // Text fields have an internal scroll position. Keep it separate
            // from the ExpansionTile's boolean state in PageStorage.
            key: const PageStorageKey('planet-operation-count'),
            initialValue: '${draft['campaign_count'] ?? 20}',
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: t('可选作战数', 'Operation count'),
              helperText: t(
                '默认 20。决定地图上预留多少个作战位置。',
                'Default 20. Sets how many operation slots are reserved on the map.',
              ),
              helperMaxLines: 3,
            ),
            onChanged: (v) {
              final n = int.tryParse(v);
              if (n != null) draft['campaign_count'] = n;
            },
          ),
        ),
      const SizedBox(height: 16),
      SwitchListTile(
        title: Text(t('开放区域', 'Open areas')),
        subtitle: Text(
          t(
            '开启后，让地图上已有、且未被摧毁的区域可以选择。不会添加新区域。',
            'Makes existing, undestroyed areas selectable. Does not add new areas.',
          ),
        ),
        value: draft['open_regions'] == true,
        onChanged: (v) => setState(() => draft['open_regions'] = v),
      ),
      SwitchListTile(
        title: Text(t('补齐区域', 'Add missing areas')),
        subtitle: Text(
          t(
            '开启后，按游戏资料补回地图缺少的区域。需先开启“添加作战”，并手动选择一种敌人。',
            'Restores missing map areas from game data. Enable Add operations and choose a specific enemy first.',
          ),
        ),
        value: draft['initialize_regions'] == true,
        onChanged:
            (draft['campaign_race'] as num? ?? 0) >= 2 &&
                (draft['campaign'] == true || draft['force_open'] == true)
            ? (v) => setState(() => draft['initialize_regions'] = v)
            : null,
      ),
      if (draft['campaign_type'] == 4) ...[
        const Divider(height: 28),
        Text(
          t('防守设置', 'Defense settings'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 16),
        for (final field in [
          (
            'defense_level',
            t('防守强度', 'Defense strength'),
            20,
            t(
              '通过调整星球总生命值，改变完成防守所需的总进度。数值越大，需要的进度越多。',
              'Changes the planet’s total defense health. Higher values require more overall progress to finish the defense.',
            ),
          ),
          (
            'defense_hours',
            t('防守时长（小时）', 'Defense time (hours)'),
            48,
            t('这场星球防守持续多长时间。', 'How long the planet defense lasts.'),
          ),
          (
            'defense_count',
            t('防守作战数', 'Defense operation count'),
            38,
            t(
              '这场防守可提供的作战数量。',
              'Number of operations available during the defense.',
            ),
          ),
        ])
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: TextFormField(
              key: PageStorageKey('planet-${field.$1}'),
              initialValue: '${draft[field.$1] ?? field.$3}',
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: field.$2,
                helperText: field.$4,
                helperMaxLines: 3,
              ),
              onChanged: (v) {
                final n = int.tryParse(v);
                if (n != null) draft[field.$1] = n;
              },
            ),
          ),
      ],
      const SizedBox(height: 24),
    ],
  );
  Widget select(
    String key,
    String label,
    List<String> labels, {
    String? hint,
  }) => DropdownButtonFormField<int>(
    key: ValueKey('$key-${draft[key]}'),
    initialValue: (draft[key] as num? ?? 0).toInt(),
    decoration: InputDecoration(
      labelText: label,
      helperText: hint,
      helperMaxLines: 3,
    ),
    isExpanded: true,
    menuMaxHeight: 320,
    items: [
      for (int i = 0; i < labels.length; i++)
        DropdownMenuItem(
          value: i,
          child: Text(labels[i], overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (v) {
      if (v == null) return;
      if (key == 'campaign_type') {
        selectOperationMode(v);
      } else {
        setState(() => draft[key] = v);
      }
    },
  );
  Widget weather() {
    final colors = Theme.of(context).colorScheme;
    final current = selected.intersection({1373, 1374, 1375});
    final value = current.isEmpty ? 0 : current.first;
    return ListView(
      children: [
        section([
          Row(
            children: [
              Icon(Icons.thunderstorm_outlined, color: colors.primary),
              const SizedBox(width: 10),
              Text(
                t('异界风暴', 'Exostorm'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            t(
              '选择一种风暴等级，会同时影响天气和事件作战。选择“不指定”可移除风暴，保留其他效果。',
              'Choose one storm level for weather and event operations. Unspecified removes the storm and keeps other effects.',
            ),
          ),
        ]),
        const SizedBox(height: 14),
        for (final item in [
          (0, t('不指定', 'Unspecified')),
          (1373, t('一级异界风暴', 'Exostorm I')),
          (1374, t('二级异界风暴 · 实验性', 'Exostorm II · Experimental')),
          (1375, t('三级异界风暴 · 实验性', 'Exostorm III · Experimental')),
        ])
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Material(
              color: value == item.$1
                  ? colors.secondaryContainer
                  : colors.surface.withValues(alpha: .74),
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                selected: value == item.$1,
                selectedColor: colors.onSecondaryContainer,
                leading: Icon(switch (item.$1) {
                  0 => Icons.cloud_off_outlined,
                  1373 => Icons.cloud_outlined,
                  1374 => Icons.grain_rounded,
                  _ => Icons.thunderstorm_outlined,
                }),
                trailing: Icon(
                  value == item.$1
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_off,
                ),
                title: Text(item.$2),
                onTap: () {
                  final next = {...selected}..removeAll({1373, 1374, 1375});
                  if (item.$1 != 0) next.add(item.$1);
                  if (next.length > 32) {
                    toggle(item.$1);
                    return;
                  }
                  setState(() => selected = next);
                },
              ),
            ),
          ),
      ],
    );
  }
}

/// Desktop-friendly category strip: drag anywhere, wheel, or drag the thumb.
class HorizontalCategoryBar extends StatefulWidget {
  const HorizontalCategoryBar({super.key, required this.children});
  final List<Widget> children;
  @override
  State<HorizontalCategoryBar> createState() => _HorizontalCategoryBarState();
}

class _HorizontalCategoryBarState extends State<HorizontalCategoryBar> {
  final controller = ScrollController();
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !controller.hasClients) return;
    final delta = event.scrollDelta.dx != 0
        ? event.scrollDelta.dx
        : event.scrollDelta.dy;
    final next = (controller.offset + delta)
        .clamp(
          controller.position.minScrollExtent,
          controller.position.maxScrollExtent,
        )
        .toDouble();
    if (next == controller.offset) return;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => controller.jumpTo(next),
    );
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerSignal: wheel,
    child: ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(
        scrollbars: false,
        dragDevices: {
          PointerDeviceKind.mouse,
          PointerDeviceKind.touch,
          PointerDeviceKind.trackpad,
          PointerDeviceKind.stylus,
          PointerDeviceKind.invertedStylus,
        },
      ),
      child: Scrollbar(
        controller: controller,
        thumbVisibility: true,
        interactive: true,
        notificationPredicate: (event) => event.depth == 0,
        child: ListView(
          controller: controller,
          primary: false,
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.only(bottom: 10),
          children: widget.children,
        ),
      ),
    ),
  );
}
