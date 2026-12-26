import 'dart:io' show Platform;

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/theme/cupo_theme.dart';

/// Lightweight runtime device capability probe for distinguishing Android TV /
/// set-top boxes (including Chinese OEM Android 9 TVs such as Hisense that may
/// run at dense logical widths) from phones, tablets, and macOS/Windows desktops.
abstract final class CupoDeviceProfile {
  static const MethodChannel _channel = MethodChannel('com.cupo.x/device');

  static bool? _nativeIsAndroidTv;
  static bool _initialized = false;
  static int? _totalRamMb;
  static bool _isLowRamDevice = false;
  static String _primaryAbi = '';
  static int? _sdkInt;
  static String _deviceModel = '';

  static int? get totalRamMb => debugOverrideTotalRamMb ?? _totalRamMb;
  static bool get isLowRamDevice =>
      debugOverrideIsLowRamDevice ?? _isLowRamDevice;
  static String get primaryAbi => _primaryAbi;
  static int? get sdkInt => _sdkInt;
  static String get deviceModel => _deviceModel;

  @visibleForTesting
  static int? debugOverrideTotalRamMb;

  @visibleForTesting
  static bool? debugOverrideIsLowRamDevice;

  static bool get isAndroidTvNative =>
      debugOverrideIsTv ?? _nativeIsAndroidTv ?? false;

  static bool get isLowMemoryAndroid {
    if (kIsWeb || !Platform.isAndroid) return false;
    return isLowRamDevice || _isSmallRam(totalRamMb);
  }

  static bool get isConstrainedTvOrLowMem =>
      isAndroidTvNative ||
      isLowMemoryAndroid ||
      debugOverrideIsLowRamDevice == true ||
      _isSmallRam(debugOverrideTotalRamMb);

  static bool _isSmallRam(int? mb) => mb != null && mb > 0 && mb <= 2560;

  static const _mb = 1024 * 1024;

  static ({int maxCount, int maxBytes}) recommendedImageCacheLimits({
    required bool isConstrained,
  }) => isConstrained
      ? (maxCount: 80, maxBytes: 40 * _mb)
      : (maxCount: 1000, maxBytes: 100 * _mb);

  static ({
    int playerBufferBytes,
    int demuxerMaxBytes,
    int demuxerBackBytes,
    int cacheSecs,
    int streamBufferBytes,
  })
  recommendedMpvBufferProfile({
    required bool isConstrained,
    required bool isLiveMode,
  }) {
    if (!isConstrained) {
      return (
        playerBufferBytes: 64 * _mb,
        demuxerMaxBytes: 128 * _mb,
        demuxerBackBytes: 32 * _mb,
        cacheSecs: 60,
        streamBufferBytes: 2 * _mb,
      );
    }
    return (
      playerBufferBytes: (isLiveMode ? 16 : 24) * _mb,
      demuxerMaxBytes: (isLiveMode ? 16 : 32) * _mb,
      demuxerBackBytes: (isLiveMode ? 4 : 8) * _mb,
      cacheSecs: isLiveMode ? 10 : 25,
      streamBufferBytes: 512 * 1024,
    );
  }

  static ({
    int maxMemoryBytes,
    int chunkSize,
    int hotCacheMaxBytes,
    int hlsCacheMaxBytes,
    int maxConcurrency,
    int maxBufferedChunks,
    int multiMirrorConcurrency,
    int nonVipConcurrency,
    int quarkNonVipConcurrency,
    int quarkNonVipPeakConcurrency,
  })
  recommendedProxyMemoryProfile({
    required bool isDesktop,
    required bool isAndroid,
    required bool isAndroidTv,
    required bool isLowRamDevice,
    required int? totalRamMb,
  }) {
    const mb = 1024 * 1024;
    if (isDesktop) {
      return (
        maxMemoryBytes: 64 * mb,
        chunkSize: 4 * mb,
        hotCacheMaxBytes: 24 * mb,
        hlsCacheMaxBytes: 24 * mb,
        maxConcurrency: 8,
        maxBufferedChunks: 24,
        multiMirrorConcurrency: 16,
        nonVipConcurrency: 24,
        quarkNonVipConcurrency: 32,
        quarkNonVipPeakConcurrency: 16,
      );
    }
    final highRamAndroid =
        isAndroid && !isLowRamDevice && totalRamMb != null && totalRamMb > 3072;
    if (highRamAndroid && !isAndroidTv) {
      return (
        maxMemoryBytes: 64 * mb,
        chunkSize: 2 * mb,
        hotCacheMaxBytes: 16 * mb,
        hlsCacheMaxBytes: 16 * mb,
        maxConcurrency: 8,
        maxBufferedChunks: 24,
        multiMirrorConcurrency: 16,
        nonVipConcurrency: 16,
        quarkNonVipConcurrency: 24,
        quarkNonVipPeakConcurrency: 16,
      );
    }
    if (highRamAndroid && isAndroidTv) {
      return (
        maxMemoryBytes: 32 * mb,
        chunkSize: 2 * mb,
        hotCacheMaxBytes: 8 * mb,
        hlsCacheMaxBytes: 8 * mb,
        maxConcurrency: 8,
        maxBufferedChunks: 16,
        multiMirrorConcurrency: 16,
        nonVipConcurrency: 8,
        quarkNonVipConcurrency: 10,
        quarkNonVipPeakConcurrency: 8,
      );
    }
    if (isLowRamDevice ||
        (totalRamMb != null && totalRamMb <= 2560) ||
        isAndroidTv) {
      return (
        maxMemoryBytes: 20 * mb,
        chunkSize: 2 * mb,
        hotCacheMaxBytes: 4 * mb,
        hlsCacheMaxBytes: 6 * mb,
        maxConcurrency: 6,
        maxBufferedChunks: 12,
        multiMirrorConcurrency: 8,
        nonVipConcurrency: 8,
        quarkNonVipConcurrency: 10,
        quarkNonVipPeakConcurrency: 8,
      );
    }
    return (
      maxMemoryBytes: 32 * mb,
      chunkSize: 2 * mb,
      hotCacheMaxBytes: 16 * mb,
      hlsCacheMaxBytes: 16 * mb,
      maxConcurrency: 8,
      maxBufferedChunks: 24,
      multiMirrorConcurrency: 16,
      nonVipConcurrency: 16,
      quarkNonVipConcurrency: 24,
      quarkNonVipPeakConcurrency: 16,
    );
  }

  static Future<void> trimIdleContexts() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await const MethodChannel('com.cupo.x/js_runtime')
          .invokeMethod<void>('trimIdleContexts');
    } on Exception catch (e) {
      debugPrint('[WebView] trim failed: ${e.runtimeType}');
    }
  }

  @visibleForTesting
  static bool? debugOverrideIsTv;

  @visibleForTesting
  static bool? debugOverrideIsMobileTouch;

  @visibleForTesting
  static bool? debugOverrideManagePhoneOrientation;

  /// Query the native profile once. Older Android hosts only expose isAndroidTv.
  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    if (kIsWeb || !Platform.isAndroid) {
      _nativeIsAndroidTv = false;
      return;
    }
    try {
      final profile = await _channel.invokeMapMethod<String, dynamic>(
        'getDeviceProfile',
      );
      if (profile != null) {
        _nativeIsAndroidTv = profile['isTv'] as bool?;
        _totalRamMb = profile['totalRamMb'] as int?;
        _isLowRamDevice = profile['isLowRamDevice'] == true;
        _primaryAbi = profile['abi'] as String? ?? '';
        _sdkInt = profile['sdkInt'] as int?;
        _deviceModel = profile['model'] as String? ?? '';
      }
    } catch (e) {
      debugPrint('[DeviceProfile] profile unavailable: ${e.runtimeType}');
    }
    if (_nativeIsAndroidTv != null) return;
    try {
      _nativeIsAndroidTv = await _channel.invokeMethod<bool>('isAndroidTv');
    } on Exception catch (e) {
      debugPrint('[DeviceProfile] TV probe unavailable: ${e.runtimeType}');
    }
  }

  /// Returns `true` ONLY on Android TV / TV boxes (never on iOS, macOS, Windows,
  /// Linux, or Android phones).
  static bool isTvMode(BuildContext context) {
    final override = debugOverrideIsTv;
    if (override != null) return override;
    if (kIsWeb || !Platform.isAndroid) return false;
    if (_nativeIsAndroidTv != null) return _nativeIsAndroidTv!;
    final size = MediaQuery.sizeOf(context);
    return size.width >= CupoBreakpoints.wide && size.width > size.height;
  }

  /// Returns `true` ONLY on iOS / Android phones & tablets (never on macOS,
  /// Windows, Linux, web, or Android TV / TV boxes).
  static bool isMobileTouch(BuildContext context) {
    final override = debugOverrideIsMobileTouch;
    if (override != null) return override;
    if (isTvMode(context)) return false;
    if (kIsWeb) return false;
    return Platform.isIOS || Platform.isAndroid;
  }

  /// Only phones should change orientation and system UI during playback.
  static bool shouldManagePhoneOrientationForPlatform({
    required bool isTv,
    required bool isIos,
    required bool isAndroid,
    required Size viewportSize,
  }) {
    if (isTv || (!isIos && !isAndroid)) return false;
    if (viewportSize.shortestSide >= 600) return false;
    // Some Android boxes report a touchscreen and no TV features.
    if (isAndroid &&
        viewportSize.width >= CupoBreakpoints.wide &&
        viewportSize.width > viewportSize.height) {
      return false;
    }
    return true;
  }

  static bool canManagePhoneOrientation(
    BuildContext context, {
    Size? viewportSize,
  }) {
    final override = debugOverrideManagePhoneOrientation;
    if (override != null) return override;
    if (kIsWeb) return false;
    return shouldManagePhoneOrientationForPlatform(
      isTv: isTvMode(context),
      isIos: Platform.isIOS,
      isAndroid: Platform.isAndroid,
      viewportSize: viewportSize ?? MediaQuery.sizeOf(context),
    );
  }

  @visibleForTesting
  static void resetForTesting() {
    debugOverrideIsTv = null;
    debugOverrideTotalRamMb = null;
    debugOverrideIsLowRamDevice = null;
    _totalRamMb = null;
    _isLowRamDevice = false;
    _primaryAbi = '';
    _sdkInt = null;
    _deviceModel = '';
    debugOverrideIsMobileTouch = null;
    debugOverrideManagePhoneOrientation = null;
    _nativeIsAndroidTv = null;
    _initialized = false;
  }
}
