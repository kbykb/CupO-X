import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'core/cloud/local_stream_proxy.dart';
import 'core/cloud/pan_resolver.dart';
import 'core/metadata/media_meta_service.dart';
import 'core/sources/default_subscription_bootstrap.dart';
import 'core/sources/source_manager.dart';
import 'core/storage/storage_service.dart';
import 'core/utils/crash_blackbox.dart';
import 'core/utils/device_profile.dart';
import 'core/utils/http_client.dart';
import 'ui/shell/cupo_shell.dart';
import 'ui/theme/cupo_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  await CupoDeviceProfile.init();
  final constrained = CupoDeviceProfile.isConstrainedTvOrLowMem;
  await CrashBlackBox.instance.init();
  CrashBlackBox.instance.installFlutterHooks();
  CrashBlackBox.instance.recordBreadcrumb('BOOT', 'ready constrained=$constrained');
  if (constrained) {
    final limits = CupoDeviceProfile.recommendedImageCacheLimits(
      isConstrained: constrained,
    );
    PaintingBinding.instance.imageCache
      ..maximumSize = limits.maxCount
      ..maximumSizeBytes = limits.maxBytes;
  }

  // Configure obsidian system chrome on mobile & desktop window on macOS/Windows.
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: CupoColors.canvas,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );

  final storage = StorageService();
  await storage.init();

  final httpClient = HttpClient();
  final mediaMetaService = MediaMetaService(
    storage: storage,
    httpClient: httpClient,
  );
  final proxyProfile = CupoDeviceProfile.recommendedProxyMemoryProfile(
    isDesktop: !kIsWeb &&
        (Platform.isMacOS || Platform.isWindows || Platform.isLinux),
    isAndroid: !kIsWeb && Platform.isAndroid,
    isAndroidTv: CupoDeviceProfile.isAndroidTvNative,
    isLowRamDevice: CupoDeviceProfile.isLowRamDevice,
    totalRamMb: CupoDeviceProfile.totalRamMb,
  );
  final streamProxy = LocalStreamProxy(
    dohResolver: httpClient.dohResolver,
    maxMemoryBytes: proxyProfile.maxMemoryBytes,
    chunkSize: null,
    hotCacheMaxBytes: proxyProfile.hotCacheMaxBytes,
    hlsCacheMaxBytes: proxyProfile.hlsCacheMaxBytes,
    maxConcurrency: null,
    maxBufferedChunks: null,
    multiMirrorConcurrency: proxyProfile.multiMirrorConcurrency,
    nonVipConcurrency: proxyProfile.nonVipConcurrency,
    quarkNonVipConcurrency: proxyProfile.quarkNonVipConcurrency,
    quarkNonVipPeakConcurrency: proxyProfile.quarkNonVipPeakConcurrency,
  );
  final panResolver = PanResolver(
    storage: storage,
    httpClient: httpClient,
    streamProxy: streamProxy,
  );
  final sourceManager = SourceManager(
    storage: storage,
    httpClient: httpClient,
    panResolver: panResolver,
    mediaMetaService: mediaMetaService,
  );

  await sourceManager.init();

  const bootstrap = DefaultSubscriptionBootstrap();
  if (bootstrap.isEnabled) {
    await bootstrap.applyOfflineFallbackIfNeeded(sourceManager);
  }

  unawaited(sourceManager.loadHome());
  unawaited(sourceManager.updateService.cleanupStaleApks());
  unawaited(sourceManager.updateService.checkForUpdate(silent: true));

  if (bootstrap.isEnabled) {
    unawaited(bootstrap.refreshRemoteSilently(sourceManager));
  }

  runApp(CupoXApp(sourceManager: sourceManager));
  if (storage.lanHistorySyncEnabled) {
    unawaited(sourceManager.lanHistorySync.start());
  }

  if (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _configureDesktopWindow(retryOnNull: true);
    });
  }
}

void _configureDesktopWindow({bool retryOnNull = false}) {
  try {
    final win = WindowManager.instance.getCurrent();
    if (win == null) {
      if (retryOnNull) {
        Future<void>.delayed(
          const Duration(milliseconds: 150),
          () => _configureDesktopWindow(retryOnNull: false),
        );
      }
      return;
    }
    win.title = 'CupO-X';
    win.minimumSize = const Size(960, 620).toNative();
    win.setSize(const Size(1280, 780).toNative(), false);
    win.setTitleBarColors(
      CupoColors.canvas.toNative(),
      CupoColors.textPrimary.toNative(),
    );
    win.center();
  } catch (_) {
    // Gracefully skip if window handle is not yet attached.
  }
}

class CupoXApp extends StatelessWidget {
  const CupoXApp({
    super.key,
    required this.sourceManager,
  });

  final SourceManager sourceManager;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CupO-X',
      debugShowCheckedModeBanner: false,
      theme: CupoTheme.build(),
      home: CupoShell(sourceManager: sourceManager),
    );
  }
}
