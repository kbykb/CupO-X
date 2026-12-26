import 'dart:convert';

class MediaChapter {
  const MediaChapter({required this.index, required this.title, required this.startMs});

  final int index;
  final String title;
  final int startMs;

  static List<MediaChapter> parseMpvChapterList(String? rawJson) {
    if (rawJson == null || rawJson.isEmpty) return const [];
    final Object? data;
    try {
      data = jsonDecode(rawJson);
    } on FormatException {
      return const [];
    }
    if (data is! List) return const [];
    final chapters = <MediaChapter>[];
    for (final (i, entry) in data.indexed) {
      if (entry is! Map) continue;
      final seconds = entry['time'];
      if (seconds is! num || seconds < 0 || !(seconds * 1000).isFinite) continue;
      final title = entry['title'];
      chapters.add(
        MediaChapter(
          index: i,
          title: title is String && title.trim().isNotEmpty ? title.trim() : '章节 ${i + 1}',
          startMs: (seconds * 1000).round(),
        ),
      );
    }
    chapters.sort(
      (a, b) => a.startMs == b.startMs
          ? a.index.compareTo(b.index)
          : a.startMs.compareTo(b.startMs),
    );
    return chapters;
  }
}

abstract final class SkipIntroOutroPlanner {
  static int? resolveAutoIntroSeekMs({
    required int introSec,
    required int pendingSeekMs,
    required int durationMs,
  }) {
    final introMs = introSec * 1000;
    return introSec > 0 && pendingSeekMs <= 2000 && durationMs > introMs + 15000
        ? introMs
        : null;
  }

  static bool shouldTriggerOutroCountdown({
    required int outroSec,
    required int positionMs,
    required int durationMs,
    required bool hasNextEpisode,
    required bool alreadyTriggeredForEpisode,
  }) =>
      hasNextEpisode &&
      !alreadyTriggeredForEpisode &&
      outroSec > 0 &&
      durationMs > outroSec * 1000 + 15000 &&
      positionMs >= durationMs - outroSec * 1000;
}

class NextEpisodePrefetchState<T> {
  static bool shouldStartPrefetch({
    required int positionMs,
    required int durationMs,
    required bool hasNextEpisode,
    required bool alreadyStartedForCurrent,
  }) =>
      !alreadyStartedForCurrent &&
      hasNextEpisode &&
      durationMs >= 30000 &&
      (durationMs - positionMs <= 150000 || positionMs * 100 >= durationMs * 85);

  int _generation = 0;
  (int, int, String)? _inFlightKey;
  (int, int, String)? _cachedKey;
  T? _cachedValue;

  int? beginPrefetch({
    required int routeIndex,
    required int episodeIndex,
    required String episodeUrl,
  }) {
    final key = (routeIndex, episodeIndex, episodeUrl);
    if (key == _cachedKey || key == _inFlightKey) return null;
    _inFlightKey = key;
    return ++_generation;
  }

  bool completePrefetch({
    required int generation,
    required int routeIndex,
    required int episodeIndex,
    required String episodeUrl,
    required T value,
  }) {
    final key = (routeIndex, episodeIndex, episodeUrl);
    if (_generation != generation || key != _inFlightKey) return false;
    _cachedKey = key;
    _cachedValue = value;
    _inFlightKey = null;
    return true;
  }

  void failPrefetch({required int generation}) {
    if (_generation == generation) _inFlightKey = null;
  }

  T? takeIfMatches({
    required int routeIndex,
    required int episodeIndex,
    required String episodeUrl,
  }) {
    if (_cachedKey != (routeIndex, episodeIndex, episodeUrl)) return null;
    final value = _cachedValue;
    _cachedValue = null;
    _cachedKey = null;
    return value;
  }

  void clear() {
    _generation++;
    _inFlightKey = null;
    _cachedKey = null;
    _cachedValue = null;
  }
}

class SeekRepeatAccelerator {
  int _repeats = 0;

  int nextStepSeconds({required bool isRepeat}) {
    _repeats = isRepeat ? _repeats + 1 : 0;
    return _repeats >= 10
        ? 30
        : _repeats >= 5
        ? 20
        : 10;
  }

  void reset() => _repeats = 0;
}

/// Shared native playback options for both VOD and live streams.
abstract final class MpvNativeConfig {
  static List<String> buildSeekCommand(Duration target, {required bool exact}) => [
    'seek',
    target.isNegative
        ? '0.000'
        : (target.inMicroseconds / Duration.microsecondsPerSecond).toStringAsFixed(3),
    exact ? 'absolute+exact' : 'absolute+keyframes',
  ];

  static String formatHwdecBadge(String? hwdecCurrent) =>
      switch (hwdecCurrent?.trim().toLowerCase()) {
        null || '' || 'no' || 'none' || 'auto' => '软解',
        _ => '硬解',
      };

  static const List<String> defaultProtocolWhitelist = [
    'file',
    'http',
    'https',
    'tcp',
    'tls',
    'crypto',
    'data',
    'udp',
    'rtp',
  ];
  static const String defaultStreamLavfOptions =
      'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5';
  // mpv needs brackets to keep the comma-separated protocols in one value.
  static const String defaultDemuxerLavfOptions =
      'seg_max_retry=5,strict=experimental,allowed_extensions=ALL,'
      'http_persistent=0,max_reload=5,'
      'protocol_whitelist=[file,http,https,tcp,tls,crypto,data,udp,rtp]';

  static String preferredHwdec({required bool hardwareDecode, required bool isAndroid}) {
    if (!hardwareDecode) return 'no';
    return isAndroid ? 'mediacodec,mediacodec-copy' : 'auto-safe';
  }

  static Map<String, String> buildProperties({
    required int cacheSecs,
    required int demuxerMaxBytes,
    required int demuxerBackBytes,
    required int streamBufferBytes,
    required bool hardwareDecode,
    bool isAndroid = false,
    required String aspectOverride,
    required String keepAspect,
    required String panscan,
    String audioChannels = 'auto-safe',
    double subtitleScale = 1.0,
    int subtitlePos = 93,
  }) => {
    'cache': 'yes',
    'cache-secs': cacheSecs.toString(),
    'demuxer-max-bytes': demuxerMaxBytes.toString(),
    'demuxer-max-back-bytes': demuxerBackBytes.toString(),
    'demuxer-readahead-secs': cacheSecs.toString(),
    'stream-buffer-size': streamBufferBytes.toString(),
    'network-timeout': '20',
    'load-unsafe-playlists': 'yes',
    'stream-lavf-o': defaultStreamLavfOptions,
    'demuxer-lavf-o': defaultDemuxerLavfOptions,
    'hwdec': preferredHwdec(hardwareDecode: hardwareDecode, isAndroid: isAndroid),
    'hr-seek': 'no',
    'video-aspect-override': aspectOverride,
    'keepaspect': keepAspect,
    'panscan': panscan,
    'sub-codepage': 'auto',
    'slang': 'zh,chi,zho,chs,zh-CN,zh-Hans,cht,zh-TW,zh-Hant,en,eng',
    'volume-max': '130',
    'audio-channels': audioChannels == 'stereo' ? 'stereo' : 'auto-safe',
    'sub-scale': subtitleScale.clamp(0.75, 1.5).toStringAsFixed(2),
    'sub-pos': subtitlePos.clamp(70, 100).toString(),
    if (isAndroid) ...{
      'scale': 'bilinear',
      'dscale': 'bilinear',
      'cscale': 'bilinear',
      'dither-depth': 'no',
      'framedrop': 'vo',
    },
  };

  static Future<void> applyProperties(
    Map<String, String> properties,
    Future<void> Function(String key, String value) setProperty, {
    bool Function()? shouldContinue,
    void Function(String key, Object error)? onError,
  }) async {
    for (final entry in properties.entries) {
      if (shouldContinue?.call() == false) return;
      try {
        await setProperty(entry.key, entry.value);
      } catch (error) {
        onError?.call(entry.key, error);
      }
    }
  }
}

/// Bounded state machine for one silent direct-link refresh per episode.
class DirectLinkRefreshGuard {
  static const int maxRefreshAttemptsPerEpisode = 1;
  int _attempts = 0;
  int get attempts => _attempts;

  static bool isAuthOrExpiryError(String err) {
    final value = err.toLowerCase();
    return RegExp(r'\b(?:401|403|410)\b').hasMatch(value) ||
        value.contains('unauthorized') ||
        value.contains('forbidden') ||
        value.contains('gone') ||
        value.contains('expired') ||
        value.contains('token invalid') ||
        value.contains('invalid token') ||
        value.contains('authentication');
  }

  static bool isFatalMidPlaybackError(String err) {
    final value = err.toLowerCase();
    return isAuthOrExpiryError(value) ||
        value.contains('http error 4') ||
        value.contains('http error 5') ||
        value.contains('server returned 4') ||
        value.contains('server returned 5') ||
        value.contains('end of file') ||
        value.contains('loading failed') ||
        value.contains('error loading') ||
        value.contains('could not open') ||
        value.contains('unable to open') ||
        value.contains('connection reset') ||
        value.contains('connection refused');
  }

  bool canRefresh({
    required String error,
    required bool isResolvableEpisode,
    required bool hasReceivedValidPlayback,
    required int positionMs,
    required bool isRefreshing,
  }) {
    if (isRefreshing ||
        !isResolvableEpisode ||
        _attempts >= maxRefreshAttemptsPerEpisode) {
      return false;
    }
    if (isAuthOrExpiryError(error)) return true;
    return (hasReceivedValidPlayback || positionMs > 2000) &&
        isFatalMidPlaybackError(error);
  }

  void markAttempt() => _attempts++;
  void reset() => _attempts = 0;
}

/// Tracks VOD routes already attempted and returns each eligible route once.
class VodRouteFailoverState {
  final Set<int> _triedRoutes = <int>{};
  void reset(int initialRouteIndex) {
    _triedRoutes
      ..clear()
      ..add(initialRouteIndex);
  }

  void markTried(int routeIndex) => _triedRoutes.add(routeIndex);
  int? nextUntriedRoute({
    required int totalRoutes,
    required int currentRouteIndex,
    bool Function(int index)? isEligible,
  }) {
    if (totalRoutes <= 1) return null;
    _triedRoutes.add(currentRouteIndex);
    for (var offset = 1; offset < totalRoutes; offset++) {
      final index = (currentRouteIndex + offset) % totalRoutes;
      if (!_triedRoutes.contains(index) && (isEligible?.call(index) ?? true)) {
        _triedRoutes.add(index);
        return index;
      }
    }
    return null;
  }
}

/// Pure classifier and playback-advance self-heal tracker for `media_kit`
/// (`libmpv`) `stream.error` logs.
///
/// `media_kit` forwards every `MPV_LOG_LEVEL_ERROR` message from `libmpv` /
/// FFmpeg directly into `Player.stream.error`. During `hwdec=auto-safe`
/// probing on Windows/macOS/Linux/Android/iOS (e.g. 10-bit HEVC, AV1, or
/// Dolby Vision 4K streams), `libmpv` routinely logs non-fatal hardware
/// decoder initialization errors such as `Failed to allocate AVHWDeviceContext.`
/// before transparently falling back to another hardware backend or software
/// decoding and playing the video normally.
class MpvErrorClassifier {
  const MpvErrorClassifier._();

  /// Minimum real forward playback advancement required before an active
  /// `stream.error` overlay auto-clears.
  static const Duration defaultSelfHealAdvanceThreshold = Duration(
    milliseconds: 600,
  );

  /// Maximum single-tick forward delta still treated as natural playback
  /// rather than a seek/resume jump.
  static const Duration defaultMaxNaturalStep = Duration(milliseconds: 2000);

  /// Minimum consecutive natural forward ticks required so a single jump or
  /// jitter can never falsely dismiss a real error.
  static const int defaultMinNaturalSteps = 2;

  static final RegExp _streamUrlPattern = RegExp(
    r'\b(?:https?|rtsp|rtmp|hls|file)://',
  );

  static final RegExp _mediaFileOpenPattern = RegExp(
    r"\b(?:failed\s+to|could\s+not|couldn't|unable\s+to|cannot|can't)\s+(?:to\s+)?open\b.*\.(?:mp4|mkv|m3u8|ts|mov|webm|flv|avi|mpd|wmv|m4v)\b",
  );

  static final RegExp _hwBackendPattern = RegExp(
    r'\b(?:nvdec|cuvid|libcuda|cuda|d3d11va|d3d11|dxva2|dxva|vaapi|va-api|libva|vdpau|videotoolbox|mediacodec|vulkan)\b',
  );

  static final RegExp _hwdecGenericPattern = RegExp(
    r'\b(?:hwdec|hardware\s+decod(?:ing|er))\b',
  );

  /// Fatal playback, network, container, and I/O errors that MUST NEVER be
  /// suppressed, even if a filename or path happens to contain a GPU token.
  static const List<String> _fatalErrorGuards = [
    'failed to recognize file format',
    'invalid data found when processing input',
    'no video or audio streams',
    'http error',
    'server returned 4',
    'server returned 5',
    'connection refused',
    'connection timed out',
    'connection reset',
    'network is unreachable',
    'could not resolve host',
    'temporary failure in name resolution',
    'name or service not known',
    'file not found',
    'no such file or directory',
    'loading failed',
    'error loading',
    'end of file',
    'protocol not found',
    'load-unsafe-playlists',
    'unsafe url from a playlist',
    'permission denied',
    '403 forbidden',
    '404 not found',
    'cannot open file',
    "can't open file",
    'could not open file',
    "couldn't open file",
    'failed to open file',
    'unable to open file',
  ];

  /// Exact high-confidence non-fatal FFmpeg / libmpv hardware decoder probing
  /// and fallback messages across all desktop and mobile platforms.
  static const List<String> _exactNonFatalHwdecPhrases = [
    'avhwdevicecontext',
    'avhwframescontext',
    'cannot load libcuda',
    'cannot load nvcuda',
    'cannot load cuvid',
    'cuda_check_error',
    'failed to initialize a hardware decoder',
    'could not create a hardware device',
    'failed to create a hardware device',
    'failed to create hardware device',
    'cannot create a hardware device',
    'cannot create hardware device',
    'unable to create a hardware device',
    'unable to create hardware device',
    'falling back to software decoding',
    'falling back to software',
    'device creation failed',
    'no device available for decoder',
    'failed setup for format d3d11',
    'failed setup for format dxva2',
    'failed setup for format cuda',
    'failed setup for format vaapi',
    'failed setup for format vdpau',
    'failed setup for format videotoolbox',
    'failed setup for format vulkan',
    'failed setup for format mediacodec',
  ];

  static const List<String> _hwBackendFailureIndicators = [
    'failed to',
    'failed',
    'cannot',
    "can't",
    'unable to',
    'could not',
    "couldn't",
    'falling back',
    'fallback',
    'unsupported',
    'not supported',
    'error creating',
    'error initializing',
    'device creation',
    'not available',
    'unavailable',
    'disabled',
    'allocate',
    'allocation',
    'no usable',
    'not found',
  ];

  static const List<String> _hwdecStatusIndicators = [
    'failed',
    'fallback',
    'falling back',
    'disabled',
    'not available',
    'unavailable',
    'unsupported',
    'not supported',
    'using',
    'cannot',
    'could not',
    'unable to',
    'error',
  ];

  static const List<String> _nonFatalSubtitlePhrases = [
    'could not find subtitle decoder',
    'could not initialize subtitle decoder',
    'failed to initialize subtitle decoder',
    'error loading subtitle',
    'failed to open subtitle',
    'subtitle decoder',
  ];

  /// Returns `true` when [rawError] is a known non-fatal hardware-decoding or
  /// subtitle-decoder probe/fallback log from `libmpv` / FFmpeg.
  ///
  /// Returns `false` for empty strings and all real fatal playback/network/
  /// format/container errors.
  static bool isNonFatalHardwareDecodeNoise(String rawError) {
    final text = rawError.trim().toLowerCase();
    if (text.isEmpty) return false;

    // Never swallow real stream/file/network/demux failures.
    if (_streamUrlPattern.hasMatch(text) ||
        _mediaFileOpenPattern.hasMatch(text)) {
      return false;
    }
    final isSubtitleLoadWarning = text.contains('error loading subtitle');
    for (final guard in _fatalErrorGuards) {
      if (isSubtitleLoadWarning && guard == 'error loading') continue;
      if (text.contains(guard)) return false;
    }

    for (final phrase in _nonFatalSubtitlePhrases) {
      if (text.contains(phrase)) return true;
    }

    // Direct matches for well-known FFmpeg/mpv hwdec probing & fallback logs.
    for (final phrase in _exactNonFatalHwdecPhrases) {
      if (text.contains(phrase)) return true;
    }

    // Platform-specific hardware decoder backend + failure/fallback context.
    if (_hwBackendPattern.hasMatch(text)) {
      for (final indicator in _hwBackendFailureIndicators) {
        if (text.contains(indicator)) return true;
      }
    }

    // Generic `hwdec` / `hardware decoding` status & fallback messages.
    if (_hwdecGenericPattern.hasMatch(text)) {
      for (final indicator in _hwdecStatusIndicators) {
        if (text.contains(indicator)) return true;
      }
    }

    return false;
  }

  /// Pure decision rule for playback-advance self-healing of an active
  /// `_player.stream.error` banner.
  ///
  /// Explicit load/resolve/auth errors (`isFromMpvStream == false`) and
  /// buffering states (`isBuffering == true`) are NEVER auto-cleared.
  static bool shouldAutoClearStreamError({
    required String errorMessage,
    required bool isFromMpvStream,
    required bool isPlaying,
    bool isBuffering = false,
    required Duration? errorAnchorPosition,
    required Duration currentPosition,
    Duration advanceThreshold = defaultSelfHealAdvanceThreshold,
  }) {
    if (errorMessage.trim().isEmpty) return false;
    if (!isFromMpvStream ||
        !isPlaying ||
        isBuffering ||
        errorAnchorPosition == null) {
      return false;
    }
    return (currentPosition - errorAnchorPosition) >= advanceThreshold;
  }
}

/// Tracks whether the currently displayed player error came from
/// `_player.stream.error` and auto-heals it once real, continuous playback
/// advances without seek jumps or buffering stalls.
class MpvStreamErrorSelfHealState {
  bool _isFromMpvStream = false;
  Duration? _anchorPosition;
  Duration? _lastObservedPosition;
  Duration _accumulatedAdvance = Duration.zero;
  int _naturalStepCount = 0;

  bool get isFromMpvStream => _isFromMpvStream;
  Duration? get anchorPosition => _anchorPosition;
  Duration get accumulatedAdvance => _accumulatedAdvance;
  int get naturalStepCount => _naturalStepCount;

  /// Marks the active error as originating from `_player.stream.error` at
  /// [currentPosition].
  void recordStreamError(Duration currentPosition) {
    _isFromMpvStream = true;
    _anchorPosition = currentPosition;
    _lastObservedPosition = currentPosition;
    _accumulatedAdvance = Duration.zero;
    _naturalStepCount = 0;
  }

  /// Re-anchors tracking after an explicit seek or resume jump so the jump
  /// itself is never mistaken for natural playback advancement.
  ///
  /// Pass `null` to wait for the next valid playback tick as the new anchor.
  void reanchor(Duration? nextPosition) {
    if (!_isFromMpvStream) return;
    _anchorPosition = nextPosition;
    _lastObservedPosition = nextPosition;
    _accumulatedAdvance = Duration.zero;
    _naturalStepCount = 0;
  }

  /// Clears stream-error tracking (call whenever `_errorMessage` is cleared or
  /// replaced by an explicit resolve/load/auth failure).
  void clear() {
    _isFromMpvStream = false;
    _anchorPosition = null;
    _lastObservedPosition = null;
    _accumulatedAdvance = Duration.zero;
    _naturalStepCount = 0;
  }

  /// Evaluates a new playback [position] tick.
  ///
  /// Returns `true` only when real, continuous, non-buffering playback has
  /// naturally progressed across at least [minNaturalSteps] ticks for a total
  /// of at least [advanceThreshold] (while rejecting backward seeks and
  /// single-tick forward jumps larger than [maxNaturalStep]).
  bool onPlaybackPosition({
    required String errorMessage,
    required bool isPlaying,
    bool isBuffering = false,
    required Duration position,
    Duration advanceThreshold =
        MpvErrorClassifier.defaultSelfHealAdvanceThreshold,
    Duration maxNaturalStep = MpvErrorClassifier.defaultMaxNaturalStep,
    int minNaturalSteps = MpvErrorClassifier.defaultMinNaturalSteps,
  }) {
    if (errorMessage.trim().isEmpty || !_isFromMpvStream) {
      return false;
    }
    if (!isPlaying || isBuffering) return false;

    if (_anchorPosition == null || _lastObservedPosition == null) {
      _anchorPosition = position;
      _lastObservedPosition = position;
      _accumulatedAdvance = Duration.zero;
      _naturalStepCount = 0;
      return false;
    }

    final stepDelta = position - _lastObservedPosition!;

    // Stalled at the same timestamp -> never accumulate.
    if (stepDelta == Duration.zero) {
      return false;
    }

    // Backward seek / stream reset -> re-anchor and reset accumulated progress.
    if (stepDelta < Duration.zero) {
      _anchorPosition = position;
      _lastObservedPosition = position;
      _accumulatedAdvance = Duration.zero;
      _naturalStepCount = 0;
      return false;
    }

    // Large forward jump (e.g. seek / resume jump) -> treat as seek re-anchor
    // rather than genuine playback progress.
    if (stepDelta > maxNaturalStep) {
      _anchorPosition = position;
      _lastObservedPosition = position;
      _accumulatedAdvance = Duration.zero;
      _naturalStepCount = 0;
      return false;
    }

    _lastObservedPosition = position;
    _accumulatedAdvance += stepDelta;
    _naturalStepCount += 1;

    if (_naturalStepCount >= minNaturalSteps &&
        _accumulatedAdvance >= advanceThreshold &&
        MpvErrorClassifier.shouldAutoClearStreamError(
          errorMessage: errorMessage,
          isFromMpvStream: _isFromMpvStream,
          isPlaying: isPlaying,
          isBuffering: isBuffering,
          errorAnchorPosition: _anchorPosition,
          currentPosition: position,
          advanceThreshold: advanceThreshold,
        )) {
      clear();
      return true;
    }
    return false;
  }
}

abstract final class ProxyTelemetryBadge {
  static String formatTopLabel({
    required bool isResolving,
    required bool isBuffering,
    required double bufferingPercent,
    required bool isProxyAccelerated,
    required int activeWorkers,
    required int effectiveWorkers,
    required int maxWorkers,
    required int proxyBufferedBytes,
    required int proxyMaxMemoryBytes,
    required double speedBps,
    required int bufferedAheadSeconds,
    required bool isLiveMode,
  }) {
    if (isResolving) return '解析中';
    final speed = speedBps >= 1024
        ? (speedBps >= 1024 * 1024
            ? '${(speedBps / (1024 * 1024)).toStringAsFixed(1)} MB/s'
            : '${(speedBps / 1024).toStringAsFixed(0)} KB/s')
        : '';
    final saturated = !isBuffering && isProxyAccelerated &&
        effectiveWorkers >= 4 && activeWorkers <= 1 &&
        (bufferedAheadSeconds >= 8 || (proxyMaxMemoryBytes > 0 &&
            proxyBufferedBytes * 100 >= proxyMaxMemoryBytes * 70));
    if (saturated) {
      return bufferedAheadSeconds >= 3
          ? '已缓冲 +${bufferedAheadSeconds}s'
          : '缓冲已满';
    }
    final active = maxWorkers > 0 ? activeWorkers.clamp(0, maxWorkers) : activeWorkers;
    final effective = effectiveWorkers > 0 ? effectiveWorkers : maxWorkers;
    final worker = maxWorkers > 0
        ? '${active > 0 ? active : effective}/$maxWorkers路加速'
        : '并发加速';
    if (isBuffering) {
      if (speed.isNotEmpty) return isProxyAccelerated ? '缓冲中 · $worker · $speed' : '缓冲中 · $speed';
      return bufferingPercent > 0 && bufferingPercent < 99.5
          ? '缓冲中 ${bufferingPercent.round()}%'
          : '缓冲中...';
    }
    if (isProxyAccelerated && (activeWorkers > 0 || speed.isNotEmpty)) {
      return speed.isNotEmpty ? '$worker · $speed' : worker;
    }
    if (!isLiveMode && bufferedAheadSeconds >= 3) return '已缓冲 +${bufferedAheadSeconds}s';
    return '';
  }
}
