import 'dart:async';
import 'dart:io' show File, FileSystemException, Platform;

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/cast/dlna_cast_service.dart';
import '../../core/cloud/local_stream_proxy.dart';
import '../../core/cloud/pan_resolver.dart';
import '../../core/models/live_models.dart';
import '../../core/models/playback_models.dart' hide SubtitleTrack;
import '../../core/models/playback_models.dart' as playback_models show SubtitleTrack;
import '../../core/models/vod_item.dart';
import '../../core/player/dovi_p5_shader.dart';
import '../../core/player/live_channel_navigator.dart';
import '../../core/player/mpv_error_classifier.dart';
import '../../core/player/player_device_controls.dart';
import '../../core/player/subtitle_support.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/player/stream_throttle_guard.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/doh_resolver.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/dlna_cast_widgets.dart';
import '../widgets/episode_picker_widgets.dart';
import '../widgets/player_touch_gesture_layer.dart';
import '../widgets/tv_focusable.dart';

/// Native `media_kit` (`libmpv`) 4K hardware-accelerated cinema player
/// supporting both VOD (with Quark/UC 4K direct resolution, history resume,
/// episode drawer, audio/subtitle tracks) and Live TV (with multi-line and
/// channel switching).
class PlayerPage extends StatefulWidget {
  const PlayerPage.vod({
    super.key,
    required this.sourceManager,
    required VodItem this.vod,
    this.initialRouteIndex = 0,
    this.initialEpisodeIndex = 0,
    this.initialPositionMs = 0,
    this.onOpenCloudSettings,
    @visibleForTesting this.testDisableNativePlayer = false,
    @visibleForTesting this.testDisableAutoRouteFailover = false,
  })  : liveGroups = const [],
        initialLiveGroupIndex = 0,
        initialLiveChannelIndex = 0,
        initialLiveLineIndex = 0,
        liveSourceUrl = '',
        testOnLiveOpen = null;

  const PlayerPage.live({
    super.key,
    required this.sourceManager,
    required this.liveGroups,
    this.initialLiveGroupIndex = 0,
    this.initialLiveChannelIndex = 0,
    this.initialLiveLineIndex = 0,
    this.liveSourceUrl = '',
    @visibleForTesting this.testDisableNativePlayer = false,
    @visibleForTesting this.testDisableAutoRouteFailover = false,
    @visibleForTesting this.testOnLiveOpen,
  })  : vod = null,
        initialRouteIndex = 0,
        initialEpisodeIndex = 0,
        initialPositionMs = 0,
        onOpenCloudSettings = null;

  final SourceManager sourceManager;
  final VodItem? vod;
  final int initialRouteIndex;
  final int initialEpisodeIndex;
  final int initialPositionMs;
  final VoidCallback? onOpenCloudSettings;
  final bool testDisableNativePlayer;
  final bool testDisableAutoRouteFailover;
  final Future<void> Function(String url)? testOnLiveOpen;

  final List<LiveGroup> liveGroups;
  final int initialLiveGroupIndex;
  final int initialLiveChannelIndex;
  final int initialLiveLineIndex;
  final String liveSourceUrl;

  bool get isLiveMode => vod == null;

  static int _orientationEpoch = 0;
  static Timer? _orientationReleaseTimer;

  @visibleForTesting
  static void resetOrientationStateForTesting() {
    _orientationReleaseTimer?.cancel();
    _orientationReleaseTimer = null;
    _orientationEpoch++;
  }

  @visibleForTesting
  static void debugPlayback(
    State<PlayerPage> state, {
    Duration? position,
    Duration? duration,
    Duration? buffered,
    bool? completed,
    Player? player,
  }) {
    final session = state as _PlayerPageState;
    if (player != null) session._player = player;
    if (duration != null) {
      session._onDuration(duration);
    }
    if (buffered != null) session._onBuffer(buffered);
    if (position != null) session._onPosition(position);
    if (completed != null) session._onCompletionChanged(completed);
  }

  @visibleForTesting
  static void debugProxyBuffering(State<PlayerPage> state, double speedBps) {
    final session = state as _PlayerPageState;
    session._isBuffering = true;
    session._isProxyAccelerated = true;
    session._proxySpeedBps = speedBps;
    session._publishBufferStatus();
  }

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  static const List<double> _speedOptions = [0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  bool _isDisposing = false;
  Player? _player;
  late final _mpvBuffers = CupoDeviceProfile.recommendedMpvBufferProfile(
    isConstrained: CupoDeviceProfile.isConstrainedTvOrLowMem,
    isLiveMode: widget.isLiveMode,
  );
  VideoController? _videoController;
  final GlobalKey<VideoState> _videoKey = GlobalKey<VideoState>();
  final FocusNode _keyboardFocusNode = FocusNode(debugLabel: 'PlayerRoot');
  final _osdPrimaryFocusNode = FocusNode(debugLabel: 'PlayerOsdPlayPause');
  final FocusNode _osdAspectFocusNode = FocusNode(debugLabel: 'PlayerOsdAspect');
  final FocusScopeNode _errorScopeNode =
      FocusScopeNode(debugLabel: 'PlayerErrorScope');
  final FocusNode _errorPrimaryFocusNode =
      FocusNode(debugLabel: 'PlayerErrorPrimary');

  final List<StreamSubscription<dynamic>> _subs = [];
  Future<void>? _mpvTuningFuture;
  Timer? _osdTimer;
  Timer? _progressSaveTimer;
  Timer? _hudHintTimer;
  Timer? _statsTimer;
  Timer? _liveConnectWatchdog;
  final LiveZapDebouncer _liveZapDebouncer = LiveZapDebouncer();

  // VOD state
  late int _routeIndex;
  late int _episodeIndex;
  int _pendingSeekMs = 0;
  int _introSkipSec = 0;
  int _outroSkipSec = 0;
  bool _appliedIntroSkipForEpisode = false;
  bool _triggeredOutroForEpisode = false;
  bool _wasCompleted = false;
  int _nextEpisodeCountdownSec = 0;
  Timer? _nextEpisodeCountdownTimer;
  final _chapters = ValueNotifier<List<MediaChapter>>(const []);
  String? _hwdecBadge;
  var _chapterQuery = (token: -1, retry: false);
  var _hwdecQuery = (token: -1, retry: false);
  final _nextEpisodePrefetch = NextEpisodePrefetchState<PlayableStream>();
  bool _prefetchedNextForCurrentEpisode = false;
  final _seekAccelerator = SeekRepeatAccelerator();
  int? _heldSeekMs;
  final _deviceControls = const PlayerDeviceControls();
  final _dlna = DlnaCastService();
  DlnaDevice? _castDevice;
  CastDeliveryMode _castMode = CastDeliveryMode.direct;
  Timer? _castPoll;
  bool _castBusy = false;
  bool _castPlaying = false;
  bool _pollingCast = false;
  bool _localMediaChanged = false;
  String _castMessage = '';
  bool get _useAudioFocus =>
      !widget.testDisableNativePlayer && !kIsWeb && Platform.isAndroid;
  bool _isScreenLocked = false;
  bool _showLockOverlayButton = false;
  Timer? _lockOverlayTimer;
  double? _speedBeforeLongPress;
  late final _liveDigitBuffer = LiveDigitInputBuffer(
    onChanged: () => setState(() {}),
    onCommit: _selectLiveNumber,
  );
  List<StreamVariant> _variants = const [];
  List<playback_models.SubtitleTrack> _externalSubtitles = const [];
  final List<String> _externalSubtitleProxyTokens = [];
  final Map<String, String> _externalSubtitleProxyUrls = {};
  final Set<String> _attachedExternalSubUrlsForOpen = {};
  final Set<String> _externalSubtitleTitlesForOpen = {};
  bool _supportsPgsDecoder = true;
  SubtitleRenderMode _subtitleRenderMode = SubtitleRenderMode.flutterOverlay;
  String? _activeSubtitleTrackId;
  bool _userDisabledSubtitles = false;
  String? _userPreferredSubtitleKey;
  int _openMediaToken = 0;
  int _autoSelectedSubOpenToken = -1;
  int _autoSelectedAudioOpenToken = -1;
  bool _hasExternalTracksEvaluatedForOpen = false;
  int _selectedVariantIndex = 0;
  String? _activeProxyToken;
  bool _isProxyAccelerated = false;
  bool _hasReceivedValidPlayback = false;
  bool _retriedDirectWithoutProxy = false;
  int _autoFallbackStep = 0;
  final DirectLinkRefreshGuard _directLinkRefreshGuard = DirectLinkRefreshGuard();
  final VodRouteFailoverState _vodRouteFailover = VodRouteFailoverState();
  bool _isRefreshingDirectLink = false;
  double _subtitleScale = 1.0;
  double _subtitleBottomMargin = 36.0;
  String _audioChannelMode = 'auto-safe';
  String _preferredAudioLang = '';
  String _preferredSubtitleLang = '';
  double _subtitleDelaySec = 0.0;
  double _audioDelaySec = 0.0;

  // Live state
  late int _liveGroupIndex;
  late int _liveChannelIndex;
  late int _liveLineIndex;
  bool _isLiveDrawerOpen = false;
  bool _isModalSheetOpen = false;
  bool _wasErrorVisible = false;
  final Set<int> _liveTriedLines = {};

  // Playback telemetry
  final _playing = ValueNotifier(false);
  bool get _isPlaying => _playing.value;
  final _timeline = ValueNotifier((
    position: Duration.zero,
    duration: Duration.zero,
    buffered: Duration.zero,
    preview: null as double?,
  ));
  final _bufferStatus = ValueNotifier((false, ''));
  final _telemetry = ValueNotifier((false, ''));
  (String, int, int, int, int)? _lastSaved;

  bool _isBuffering = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  double _bufferingPercent = 0.0;
  double _proxySpeedBps = 0.0;
  int _proxyActiveWorkers = 0;
  int _proxyEffectiveWorkers = 0;
  int _proxyMaxWorkers = 0;
  int _proxyBufferedBytes = 0;
  final AccountThrottleAutoSwitchGuard _throttleGuard =
      AccountThrottleAutoSwitchGuard();
  bool _hasAutoSwitchedThrottledStream = false;
  double _volume = 100.0;
  double _lastNonZeroVolume = 100.0;
  double _speed = 1.0;
  String _aspectMode = 'fit';
  bool _isDesktopFullscreen = false;
  bool _enteredDesktopFullscreen = false;
  bool _isDraggingSlider = false;
  double _dragSliderMs = 0;

  // Resolve & UI state
  int _loadSeq = 0;
  bool _isResolving = true;
  String _resolvingHint = '正在解析播放地址...';
  String _qualityLabel = '';
  String _errorMessage = '';
  final MpvStreamErrorSelfHealState _streamErrorSelfHeal =
      MpvStreamErrorSelfHealState();
  bool _needsCloudAuth = false;
  bool _osdVisible = true;
  bool get _showOsd => _osdVisible && !_isScreenLocked;
  set _showOsd(bool visible) {
    _osdVisible = visible;
    if (visible) {
      _publishProgress();
      _publishBufferStatus();
    }
  }

  bool _osdChildFocused = false;
  String _centerHudHint = '';

  // Dolby Vision dual-engine (Apple native AVPlayerLayer EDR + cross-platform GPU shader)
  static const MethodChannel _nativeEdrChannel = MethodChannel(
    'com.cupox.player/native_edr_channel',
  );
  static const String _nativeEdrViewType = 'com.cupox.player/native_edr_view';

  DoviEnginePreference _doviPref = DoviEnginePreference.auto;
  ActiveDoviEngine _activeDoviEngine = ActiveDoviEngine.none;
  bool _isNativeEdrActive = false;
  bool _nativeEdrFailed = false;
  String? _doviContainer;
  int? _doviContainerProfile;
  String? _activeStreamUrl;
  Map<String, String> _activeStreamHeaders = const {};
  String? _activeUpstreamStreamUrl;
  Map<String, String> _activeUpstreamStreamHeaders = const {};
  String? _mpvColorMatrix;
  String? _mpvColorLevels;
  String? _mpvPrimaries;
  String? _mpvGamma;
  String? _mpvPixelFormat;
  String? _mpvHwPixelFormat;
  String? _appliedDoviShaderKey;
  File? _tempDoviShaderFile;
  Timer? _nativeEdrTimeoutTimer;
  Future<void> _doviSyncQueue = Future<void>.value();

  bool get _isApple => !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  bool get _isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  bool _orientationInitialized = false;
  bool _managesPhoneOrientation = false;
  bool _enteredFromPortrait = false;
  bool _isLandscapeLocked = false;
  bool _didSetPreferredOrientations = false;
  bool _didEnterImmersive = false;

  void _initEpisode() {
    _routeIndex = widget.initialRouteIndex;
    _vodRouteFailover.reset(_routeIndex);
    _episodeIndex = widget.initialEpisodeIndex;
    _pendingSeekMs = widget.initialPositionMs;
    final key = widget.vod?.vodKey;
    if (key == null) return;
    final settings = widget.sourceManager.storage.getVodSkipSettings(key);
    _introSkipSec = settings.introSec;
    _outroSkipSec = settings.outroSec;
  }

  @override
  void didUpdateWidget(PlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.vod?.vodKey == widget.vod?.vodKey) return;
    _nextEpisodePrefetch.clear();
    _initEpisode();
    _position = _duration = Duration.zero;
    _loadCurrentMedia();
  }

  @override
  void initState() {
    super.initState();
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'enter mode=${widget.isLiveMode ? "live" : "vod"}');
    final storage = widget.sourceManager.storage;
    _initEpisode();
    _speed = storage.defaultSpeed;
    _aspectMode = storage.aspectRatioMode;
    if (storage.isInitialized) {
      _subtitleScale = storage.subtitleScale;
      _subtitleBottomMargin = storage.subtitleBottomMargin;
      _audioChannelMode = storage.audioChannelMode;
      _preferredAudioLang = storage.preferredAudioLang;
      _preferredSubtitleLang = storage.preferredSubtitleLang;
    }
    _liveGroupIndex = widget.initialLiveGroupIndex;
    _liveChannelIndex = widget.initialLiveChannelIndex;
    _liveLineIndex = widget.initialLiveLineIndex;

    if (CupoDeviceProfile.isConstrainedTvOrLowMem) {
      PaintingBinding.instance.imageCache.clear();
      unawaited(CupoDeviceProfile.trimIdleContexts());
    }
    if (!widget.testDisableNativePlayer) {
      final player = Player(
        configuration: PlayerConfiguration(
          bufferSize: _mpvBuffers.playerBufferBytes,
        ),
      );
      _player = player;
      _videoController = VideoController(
        player,
        configuration: VideoControllerConfiguration(
          enableHardwareAcceleration: storage.hardwareDecode,
          hwdec: MpvNativeConfig.preferredHwdec(
            hardwareDecode: storage.hardwareDecode,
            isAndroid: !kIsWeb && Platform.isAndroid,
          ),
        ),
      );
      _mpvTuningFuture = _configureNativeMpv(
        hardwareDecode: storage.hardwareDecode,
      );

      if (_useAudioFocus) {
        _deviceControls.setAudioFocusLostHandler(({required isTransient}) {
          if (!_isPlaying) return;
          unawaited(player.pause());
          _showHudHint('音频焦点被占用，已暂停');
        });
      }
      _bindPlayerStreams();
      if (_isApple) {
        _nativeEdrChannel.setMethodCallHandler(_handleNativeEdrMethodCall);
      }
    }
    _syncDesktopFullscreenState();

    if (!widget.isLiveMode) {
      _progressSaveTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => _persistWatchProgress(periodic: true),
      );
    }

    _loadCurrentMedia();
    _scheduleOsdAutoHide();
  }

  Future<void> _configureNativeMpv({required bool hardwareDecode}) async {
    if (_isDisposing || !mounted) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final spec = _aspectSpec;
    final properties = MpvNativeConfig.buildProperties(
      cacheSecs: _mpvBuffers.cacheSecs,
      demuxerMaxBytes: _mpvBuffers.demuxerMaxBytes,
      demuxerBackBytes: _mpvBuffers.demuxerBackBytes,
      streamBufferBytes: _mpvBuffers.streamBufferBytes,
      hardwareDecode: hardwareDecode,
      isAndroid: !kIsWeb && Platform.isAndroid,
      aspectOverride: spec.mpvAspectOverride,
      keepAspect: spec.mpvKeepAspect,
      panscan: spec.mpvPanscan,
      audioChannels: _audioChannelMode,
      subtitleScale: _subtitleScale,
      subtitlePos: SubtitleSupport.subtitleBottomMarginToMpvSubPos(_subtitleBottomMargin),
    );
    await MpvNativeConfig.applyProperties(
      properties,
      platform.setProperty,
      shouldContinue: () => !_isDisposing && mounted,
      onError: (key, error) =>
          debugPrint('[PlayerPage] mpv $key failed: ${error.runtimeType}'),
    );
    try {
      final raw = await platform.getProperty('decoder-list');
      final supported = SubtitleSupport.hasPgsDecoderInList(raw.toString());
      if (_isDisposing || !mounted) return;
      if (supported != _supportsPgsDecoder) {
        _supportsPgsDecoder = supported;
        final existingSubs = _player?.state.tracks.subtitle;
        if (existingSubs != null && existingSubs.isNotEmpty) {
          _handleSubtitleTracksUpdated(existingSubs, forceReevaluate: true);
        }
      }
    } catch (error) {
      debugPrint('[PlayerPage] decoder-list unavailable: ${error.runtimeType}');
    }
  }

  Future<void> _setMpvProperty(
    NativePlayer platform,
    String key,
    String value,
  ) async {
    if (_isDisposing || !mounted) return;
    try {
      await platform.setProperty(key, value);
    } catch (e) {
      debugPrint('[PlayerPage] mpv $key failed: ${e.runtimeType}');
    }
  }

  void _startProxyTelemetry() {
    if (_activeProxyToken?.isNotEmpty != true) return;
    _statsTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pollProxyTelemetry(),
    );
  }

  void _pollProxyTelemetry() {
    if (!mounted) return;
    final token = _activeProxyToken;
    if (token == null || token.isEmpty) return;
    final stats = widget.sourceManager.panResolver.getProxyStats(token);
    var metadataChanged = false;
    if (stats.doviProfile != null && stats.doviProfile != _doviContainerProfile) {
      _doviContainerProfile = stats.doviProfile;
      metadataChanged = true;
    }
    if (stats.container != null && stats.container != _doviContainer) {
      _doviContainer = stats.container;
      metadataChanged = true;
    }
    if (metadataChanged) {
      _scheduleDoviSync();
    }
    final nextSpeed = stats.bytesPerSecond;
    final nextActive = stats.activeWorkers;
    final nextEffective = stats.effectiveConcurrency;
    final nextMax = stats.maxConcurrency;
    final workersChanged = nextActive != _proxyActiveWorkers ||
        nextEffective != _proxyEffectiveWorkers ||
        nextMax != _proxyMaxWorkers ||
        stats.bufferedBytes != _proxyBufferedBytes;
    final shouldRefreshUi = _isBuffering || _showOsd;
    _proxyActiveWorkers = nextActive;
    _proxyEffectiveWorkers = nextEffective;
    _proxyMaxWorkers = nextMax;
    _proxyBufferedBytes = stats.bufferedBytes;
    if ((shouldRefreshUi &&
            ((nextSpeed - _proxySpeedBps).abs() >= 1024 || workersChanged)) ||
        (nextSpeed == 0 && _proxySpeedBps != 0)) {
      _proxySpeedBps = nextSpeed;
      _publishBufferStatus();
    }

    // Account-level UID global bucket hard-throttle guard:
    // Uses a 12s sliding cumulative window (triggering at >= 6s cumulative
    // throttling, including `speed == 0` full stalls) so intermittent
    // buffer -> play 1s -> buffer loops still smoothly auto-switch to the
    // highest available cloud-transcoded rate-limit-free variant.
    _checkAccountThrottleAutoSwitch(
      speedBps: nextSpeed,
      activeWorkers: nextActive,
    );
  }

  void _checkAccountThrottleAutoSwitch({
    required double speedBps,
    required int activeWorkers,
  }) {
    if (widget.isLiveMode ||
        _isResolving ||
        !_isProxyAccelerated ||
        _hasAutoSwitchedThrottledStream ||
        _variants.length <= 1) {
      _throttleGuard.reset();
      return;
    }
    if (!AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
      isPlaying: _isPlaying,
      isDraggingSlider: _isDraggingSlider,
      hasError: _errorMessage.isNotEmpty,
      isResolving: _isResolving,
    )) {
      return;
    }
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
            ? _variants[_selectedVariantIndex]
            : null;
    if (currentVariant == null ||
        AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant)) {
      _throttleGuard.reset();
      return;
    }
    final Duration? bufferedAhead = _duration.inMilliseconds > 0
        ? (_bufferedPosition > _position
            ? _bufferedPosition - _position
            : Duration.zero)
        : null;
    final triggered = _throttleGuard.recordSample(
      isBuffering: _isBuffering,
      speedBps: speedBps,
      activeWorkers: activeWorkers,
      bufferedAhead: bufferedAhead,
    );
    if (!triggered) return;

    final fallbackIdx =
        AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
      _variants,
      currentIndex: _selectedVariantIndex,
    );
    if (fallbackIdx == null) {
      _throttleGuard.reset();
      return;
    }
    _hasAutoSwitchedThrottledStream = true;
    _throttleGuard.reset();
    final target = _variants[fallbackIdx];
    _showHudHint('检测到账号原画限速，已自动切换至免限速 ${target.label}');
    unawaited(
      _openVariantAt(
        fallbackIdx,
        preservePosition: true,
        isAutoFallback: true,
      ),
    );
  }

  Future<void> _releaseActiveProxy({bool notify = true}) async {
    _statsTimer?.cancel();
    _statsTimer = null;
    final token = _activeProxyToken;
    _activeProxyToken = null;
    _isProxyAccelerated = false;
    _proxySpeedBps = 0;
    _proxyActiveWorkers = 0;
    _proxyEffectiveWorkers = 0;
    _proxyMaxWorkers = 0;
    _proxyBufferedBytes = 0;
    _throttleGuard.reset();
    if (notify) _publishBufferStatus();
    _doviContainer = null;
    _doviContainerProfile = null;
    if (token != null && token.isNotEmpty) {
      await widget.sourceManager.panResolver.releaseProxyStream(token);
    }
  }

  Future<void> _releaseExternalSubtitleProxies() async {
    final tokens = List<String>.of(_externalSubtitleProxyTokens);
    _externalSubtitleProxyTokens.clear();
    _externalSubtitleProxyUrls.clear();
    _attachedExternalSubUrlsForOpen.clear();
    _externalSubtitleTitlesForOpen.clear();
    for (final token in tokens) {
      await widget.sourceManager.panResolver.unregisterSubtitleProxy(token);
    }
  }

  SubtitleViewConfiguration _buildSubtitleViewConfiguration() {
    return SubtitleViewConfiguration(
      visible: _subtitleRenderMode == SubtitleRenderMode.flutterOverlay,
      style: TextStyle(
        color: Colors.white,
        fontSize: 24 * _subtitleScale,
        fontWeight: FontWeight.w600,
        shadows: const [
          Shadow(color: Colors.black, blurRadius: 8),
        ],
      ),
      padding: EdgeInsets.only(bottom: _subtitleBottomMargin),
    );
  }

  bool _isExternalSubtitleTrack(SubtitleTrack track) {
    if (track.uri) return true;
    final title = (track.title ?? '').trim().toLowerCase();
    return title.isNotEmpty && _externalSubtitleTitlesForOpen.contains(title);
  }

  SubtitleTrackDescriptor _describeSubtitleTrack(SubtitleTrack track) {
    final isExternal = _isExternalSubtitleTrack(track);
    var sourceUrl = track.uri ? track.id : '';
    if (sourceUrl.isEmpty && isExternal) {
      final titleLower = (track.title ?? '').trim().toLowerCase();
      for (final ext in _externalSubtitles) {
        if (ext.title.trim().toLowerCase() == titleLower) {
          sourceUrl = ext.url;
          break;
        }
      }
    }
    return SubtitleTrackDescriptor(
      id: track.id,
      title: track.title ?? '',
      language: track.language ?? '',
      codec: track.codec ?? '',
      decoder: track.decoder ?? '',
      isDefault: track.isDefault ?? false,
      isImage: track.image ?? false,
      isExternal: isExternal,
      sourceUrl: sourceUrl,
    );
  }

  String _subtitlePreferenceKey(SubtitleTrack track) {
    final title = (track.title ?? '').trim().toLowerCase();
    final lang = (track.language ?? '').trim().toLowerCase();
    final codec = (track.codec ?? '').trim().toLowerCase();
    return '$title|$lang|$codec|${_isExternalSubtitleTrack(track)}';
  }

  Future<void> _applySubtitleRenderMode(
    SubtitleRenderDecision decision, {
    bool showUnsupportedPgsHint = false,
  }) async {
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await _setMpvProperty(platform, 'sub-visibility', decision.mpvSubVisibility);
      await _setMpvProperty(platform, 'sub-ass', decision.mpvSubAss);
    }
    if (_isDisposing || !mounted) return;
    _subtitleRenderMode = decision.mode;
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    setState(() {});
    if (showUnsupportedPgsHint && decision.isUnsupportedPgs) {
      _showHudHint('当前平台内核暂不支持 PGS 蓝光位图字幕，请切换文本或外挂字幕');
    }
  }

  Future<void> _syncSubtitleRenderModeForTrack(
    SubtitleTrack track, {
    bool showUnsupportedPgsHint = false,
  }) async {
    final isOff = track.id == 'no' || track.id == 'auto';
    if (isOff) {
      await _applySubtitleRenderMode(
        SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
      );
      return;
    }
    final descriptor = _describeSubtitleTrack(track);
    final isPgs = SubtitleSupport.isPgsSubtitle(
      codec: descriptor.codec,
      title: descriptor.title,
      sourceUrl: descriptor.sourceUrl,
    );
    final isBitmap = SubtitleSupport.isBitmapSubtitle(
      codec: descriptor.codec,
      decoder: descriptor.decoder,
      isImage: descriptor.isImage,
      title: descriptor.title,
      sourceUrl: descriptor.sourceUrl,
    );
    final decision = SubtitleSupport.decideRenderMode(
      isOff: false,
      isBitmap: isBitmap,
      isPgs: isPgs,
      supportsPgsDecoder: _supportsPgsDecoder,
    );
    await _applySubtitleRenderMode(
      decision,
      showUnsupportedPgsHint: showUnsupportedPgsHint,
    );
  }

  Future<void> _applySelectedSubtitleTrack(
    SubtitleTrack track, {
    required bool userInitiated,
  }) async {
    if (_isDisposing || !mounted) return;
    _activeSubtitleTrackId = track.id;
    await _player?.setSubtitleTrack(track);
    if (_isDisposing || !mounted) return;
    await _syncSubtitleRenderModeForTrack(
      track,
      showUnsupportedPgsHint: userInitiated,
    );
  }

  void _selectSubtitleTrackByUser(SubtitleTrack track) {
    _userDisabledSubtitles = false;
    _userPreferredSubtitleKey = _subtitlePreferenceKey(track);
    _autoSelectedSubOpenToken = _openMediaToken;
    final lang = SubtitleSupport.canonicalLanguageTag(language: track.language, title: track.title);
    if (lang.isNotEmpty && widget.sourceManager.storage.isInitialized) {
      unawaited(widget.sourceManager.storage.setPreferredSubtitleLang(lang));
      _preferredSubtitleLang = lang;
    }
    unawaited(_applySelectedSubtitleTrack(track, userInitiated: true));
  }

  void _disableSubtitlesByUser() {
    _userDisabledSubtitles = true;
    _userPreferredSubtitleKey = null;
    _activeSubtitleTrackId = null;
    _autoSelectedSubOpenToken = _openMediaToken;
    _player?.setSubtitleTrack(SubtitleTrack.no());
    unawaited(
      _applySubtitleRenderMode(
        SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
      ),
    );
  }

  Future<void> _attachManualExternalSubtitle(String raw) async {
    final parsed = SubtitleSupport.parseManualSubtitleInput(raw);
    if (!parsed.isValid) {
      _showHudHint(parsed.error);
      return;
    }
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;
    final openToken = _openMediaToken;
    final resolver = widget.sourceManager.panResolver;
    final title = parsed.title;
    final uri = parsed.uri;
    var path = parsed.path;
    String? token;
    try {
      if (uri == null || uri.scheme == 'file') {
        if (uri != null) path = uri.toFilePath();
        if (!File(path).existsSync()) {
          _showHudHint('本地字幕文件不存在');
          return;
        }
      } else {
        final proxied = await resolver.registerSubtitleProxy(
          upstreamUrl: path,
          fileName: title,
        );
        path = proxied.toString();
        token = LocalStreamProxy.subtitleTokenFromUrl(path);
        if (!mounted || _isDisposing || openToken != _openMediaToken) {
          await resolver.unregisterSubtitleProxy(token);
          return;
        }
      }
      final lang = SubtitleSupport.inferLanguageFromFileName(title);
      await platform.command([
        'sub-add', path, 'select', title, lang.isEmpty ? 'auto' : lang,
      ]);
    } catch (e) {
      if (token != null) await resolver.unregisterSubtitleProxy(token);
      debugPrint('[PlayerPage] manual subtitle failed: ${e.runtimeType}');
      if (mounted && !_isDisposing && openToken == _openMediaToken) {
        _showHudHint('外挂字幕加载失败');
      }
      return;
    }
    if (!mounted || _isDisposing || openToken != _openMediaToken) {
      if (token != null) await resolver.unregisterSubtitleProxy(token);
      return;
    }
    if (token != null) _externalSubtitleProxyTokens.add(token);
    _externalSubtitleTitlesForOpen.add(title.toLowerCase());
    _userDisabledSubtitles = false;
    _autoSelectedSubOpenToken = _openMediaToken;
    _hasExternalTracksEvaluatedForOpen = true;
    _showHudHint('已挂载外挂字幕');
  }

  void _handleSubtitleTracksUpdated(
    List<SubtitleTrack> rawTracks, {
    bool forceReevaluate = false,
  }) {
    if (_isDisposing || !mounted || _isNativeEdrActive) return;
    final realTracks =
        rawTracks.where((t) => t.id != 'auto' && t.id != 'no').toList();

    if (_userDisabledSubtitles) {
      if (_activeSubtitleTrackId != null ||
          _subtitleRenderMode != SubtitleRenderMode.off) {
        _activeSubtitleTrackId = null;
        _player?.setSubtitleTrack(SubtitleTrack.no());
        unawaited(
          _applySubtitleRenderMode(
            SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
          ),
        );
      }
      return;
    }

    if (realTracks.isEmpty) {
      if (_subtitleRenderMode != SubtitleRenderMode.off) {
        unawaited(
          _applySubtitleRenderMode(
            SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
          ),
        );
      }
      return;
    }

    final preferredKey = _userPreferredSubtitleKey;
    if (preferredKey != null && _autoSelectedSubOpenToken != _openMediaToken) {
      for (final t in realTracks) {
        if (_subtitlePreferenceKey(t) == preferredKey) {
          _autoSelectedSubOpenToken = _openMediaToken;
          unawaited(_applySelectedSubtitleTrack(t, userInitiated: false));
          return;
        }
      }
    }

    final hasExternalNow = realTracks.any(_isExternalSubtitleTrack);
    final shouldAutoPick = _autoSelectedSubOpenToken != _openMediaToken ||
        (preferredKey == null &&
            hasExternalNow &&
            !_hasExternalTracksEvaluatedForOpen) ||
        (forceReevaluate && preferredKey == null);

    if (shouldAutoPick) {
      _autoSelectedSubOpenToken = _openMediaToken;
      if (hasExternalNow) _hasExternalTracksEvaluatedForOpen = true;
      final descriptors = realTracks.map(_describeSubtitleTrack).toList();
      final bestIndex = SubtitleSupport.pickPreferredSubtitleIndex(
        descriptors,
        supportsPgsDecoder: _supportsPgsDecoder,
        preferredLanguage: _preferredSubtitleLang,
      );
      if (bestIndex >= 0 && bestIndex < realTracks.length) {
        unawaited(
          _applySelectedSubtitleTrack(
            realTracks[bestIndex],
            userInitiated: false,
          ),
        );
      }
      return;
    }

    final activeId = _activeSubtitleTrackId ?? _player?.state.track.subtitle.id;
    if (activeId != null && activeId != 'no' && activeId != 'auto') {
      for (final t in realTracks) {
        if (t.id == activeId) {
          unawaited(_syncSubtitleRenderModeForTrack(t));
          break;
        }
      }
    }
  }

  void _resetSubtitleStateForOpen() {
    _openMediaToken++;
    _attachedExternalSubUrlsForOpen.clear();
    _externalSubtitleTitlesForOpen.clear();
    _activeSubtitleTrackId = null;
    _hasExternalTracksEvaluatedForOpen = false;
    _subtitleDelaySec = 0.0;
    _audioDelaySec = 0.0;
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      unawaited(_setMpvProperty(platform, 'sub-visibility', 'no'));
      unawaited(_setMpvProperty(platform, 'sub-ass', 'no'));
      unawaited(_setMpvProperty(platform, 'sub-delay', _subtitleDelaySec.toString()));
      unawaited(_setMpvProperty(platform, 'audio-delay', _audioDelaySec.toString()));
    }
  }

  void _publishProgress() {
    if (!_showOsd || widget.isLiveMode) return;
    _timeline.value = (
      position: _position,
      duration: _duration,
      buffered: _bufferedPosition,
      preview: _isDraggingSlider ? _dragSliderMs : null,
    );
    _publishTelemetry();
  }

  void _publishTelemetry() {
    if (_showOsd) _telemetry.value = (_isBuffering, _topTelemetryLabel);
  }

  void _publishBufferStatus() {
    _bufferStatus.value =
        (_isBuffering, _isBuffering ? _bufferingStatusLabel : '');
    _publishTelemetry();
  }

  void _onBuffer(Duration buffered) {
    _bufferedPosition = buffered;
    _publishProgress();
  }

  Future<void> _prefetchNextEpisode() async {
    final route = _routeIndex;
    final index = _episodeIndex + 1;
    final source = _currentSource!;
    final ep = source.episodes[index];
    final generation = _nextEpisodePrefetch.beginPrefetch(
      routeIndex: route,
      episodeIndex: index,
      episodeUrl: ep.url,
    );
    if (generation == null) return;
    try {
      final stream = await widget.sourceManager.resolveEpisodeStream(
        ep,
        siteKey: widget.vod?.siteKey,
        playFlag: source.name,
      );
      _nextEpisodePrefetch.completePrefetch(
        generation: generation,
        routeIndex: route,
        episodeIndex: index,
        episodeUrl: ep.url,
        value: stream,
      );
    } on StateError {
      // CatVod reports an invalidated source or unavailable JS runtime this way.
      _nextEpisodePrefetch.failPrefetch(generation: generation);
    } on Exception {
      _nextEpisodePrefetch.failPrefetch(generation: generation);
    }
  }

  void _onCompletionChanged(bool completed) {
    // EDR includes the completion flag in every state notification.
    if (_isResolving || _wasCompleted == completed) return;
    _wasCompleted = completed;
    if (completed) _startNextEpisodeCountdown();
  }

  void _startNextEpisodeCountdown() {
    if (_nextEpisodeCountdownSec > 0 ||
        !_hasNextEpisode ||
        _isResolving ||
        _isDraggingSlider ||
        _errorMessage.isNotEmpty) {
      return;
    }
    if (!_isModalSheetOpen) _keyboardFocusNode.requestFocus();
    setState(() => _nextEpisodeCountdownSec = 5);
    _nextEpisodeCountdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_isDisposing || !mounted) {
        timer.cancel();
        return;
      }
      setState(() => _nextEpisodeCountdownSec--);
      if (_nextEpisodeCountdownSec == 0) {
        timer.cancel();
        _playEpisode(_episodeIndex + 1);
      }
    });
  }

  void _cancelNextEpisodeCountdown() {
    if (_nextEpisodeCountdownSec == 0) return;
    _nextEpisodeCountdownTimer?.cancel();
    setState(() => _nextEpisodeCountdownSec = 0);
  }

  void _applyInitialPosition(int durationMs) {
    if (widget.isLiveMode || (_appliedIntroSkipForEpisode && _pendingSeekMs == 0)) return;
    final pending = _pendingSeekMs;
    _pendingSeekMs = 0;
    final intro = _appliedIntroSkipForEpisode
        ? null
        : SkipIntroOutroPlanner.resolveAutoIntroSeekMs(
            introSec: _introSkipSec,
            pendingSeekMs: pending,
            durationMs: durationMs,
          );
    // Consume the decision even on resume so a later duration update cannot rewind.
    _appliedIntroSkipForEpisode = true;
    if (intro != null) {
      unawaited(_seekToPosition(Duration(milliseconds: intro), exact: true));
      _showHudHint('已跳过片头 ${formatPlaybackTime(intro)}');
    } else if (!_isNativeEdrActive && pending > 2000 && pending < durationMs - 3000) {
      unawaited(_seekToPosition(Duration(milliseconds: pending), exact: true));
      _showHudHint('已续播至 ${formatPlaybackTime(pending)}');
    }
  }

  Future<void> _readMediaProperty({required bool chapters}) async {
    if (_isDisposing || !mounted || _isNativeEdrActive) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer || platform.disposed) return;
    final token = _openMediaToken;
    final query = chapters ? _chapterQuery : _hwdecQuery;
    final firstRead = query.token != token;
    if (!firstRead && !query.retry) return;

    // Mark in flight before awaiting. Only an inconclusive first read gets a retry.
    void markQuery({required bool retry}) {
      if (chapters) {
        _chapterQuery = (token: token, retry: retry);
      } else {
        _hwdecQuery = (token: token, retry: retry);
      }
    }

    markQuery(retry: false);
    final name = chapters ? 'chapter-list' : 'hwdec-current';
    String? raw;
    try {
      raw = await platform.getProperty(name);
    } on AssertionError catch (error) {
      if (!_isDisposing && mounted) debugPrint('[PlayerPage] $name: ${error.runtimeType}');
    } on Exception catch (error) {
      debugPrint('[PlayerPage] $name: ${error.runtimeType}');
    }
    if (_isDisposing || !mounted || platform.disposed || token != _openMediaToken ||
        _isNativeEdrActive || (!widget.isLiveMode && _isResolving)) {
      return;
    }
    if (chapters) {
      final parsed = MediaChapter.parseMpvChapterList(raw);
      if (parsed.isEmpty && firstRead) markQuery(retry: true);
      if (parsed.isNotEmpty) _chapters.value = parsed;
    } else {
      final backend = raw?.trim().toLowerCase() ?? '';
      if (firstRead && (backend.isEmpty || backend == 'auto')) markQuery(retry: true);
      if (raw == null) return;
      final badge = MpvNativeConfig.formatHwdecBadge(backend);
      if (_hwdecBadge != badge) setState(() => _hwdecBadge = badge);
    }
  }

  void _onDuration(Duration duration) {
    _duration = duration;
    _publishProgress();
    if (duration.inMilliseconds <= 0) return;
    _hasReceivedValidPlayback = true;
    if (!widget.isLiveMode && !_isResolving) {
      _applyInitialPosition(duration.inMilliseconds);
      if (_chapterQuery.token != _openMediaToken) {
        unawaited(_readMediaProperty(chapters: true));
      }
    }
  }

  void _onPosition(Duration pos) {
    _position = pos;
    if (!widget.isLiveMode && !_isResolving && _hasNextEpisode) {
      final ms = pos.inMilliseconds;
      final duration = _duration.inMilliseconds;
      if (NextEpisodePrefetchState.shouldStartPrefetch(
        positionMs: ms,
        durationMs: duration,
        hasNextEpisode: true,
        alreadyStartedForCurrent: _prefetchedNextForCurrentEpisode,
      )) {
        _prefetchedNextForCurrentEpisode = true;
        unawaited(_prefetchNextEpisode());
      }
      if (SkipIntroOutroPlanner.shouldTriggerOutroCountdown(
        outroSec: _outroSkipSec,
        positionMs: ms,
        durationMs: duration,
        hasNextEpisode: true,
        alreadyTriggeredForEpisode: _triggeredOutroForEpisode,
      )) {
        _triggeredOutroForEpisode = true;
        _startNextEpisodeCountdown();
      }
    }
    if (pos.inMilliseconds > 500) {
      if (_hwdecQuery.retry && _hwdecQuery.token == _openMediaToken) {
        unawaited(_readMediaProperty(chapters: false));
      }
      if (_chapterQuery.retry && _chapterQuery.token == _openMediaToken && !widget.isLiveMode) {
        unawaited(_readMediaProperty(chapters: true));
      }
      _hasReceivedValidPlayback = true;
      _liveConnectWatchdog?.cancel();
    }
    final shouldAutoClearError = _streamErrorSelfHeal.onPlaybackPosition(
      errorMessage: _errorMessage,
      isPlaying: _isPlaying,
      isBuffering: _isBuffering,
      position: pos,
    );
    if (shouldAutoClearError) {
      debugPrint(
        '[PlayerPage] Auto-cleared mpv stream error after playback '
        'advanced to ${pos.inMilliseconds}ms: $_errorMessage',
      );
      setState(() => _errorMessage = '');
    }
    _publishProgress();
  }

  void _bindPlayerStreams() {
    final player = _player;
    if (player == null) return;
    _subs.add(
      player.stream.tracks.listen((tracks) {
        if (_isDisposing || !mounted) return;
        _handleSubtitleTracksUpdated(tracks.subtitle);
        if (_preferredAudioLang.isNotEmpty && _autoSelectedAudioOpenToken != _openMediaToken) {
          final audio = tracks.audio.where((t) => t.id != 'auto' && t.id != 'no').toList();
          final index = SubtitleSupport.pickPreferredAudioIndex(
            audio.map((t) => (id: t.id, title: t.title ?? '', language: t.language ?? '')).toList(),
            preferredLanguage: _preferredAudioLang,
          );
          if (index >= 0 && index < audio.length) {
            _autoSelectedAudioOpenToken = _openMediaToken;
            unawaited(player.setAudioTrack(audio[index]));
          }
        }
      }),
    );
    _subs.add(
      player.stream.track.listen((track) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        final sub = track.subtitle;
        if (sub.id == 'no') {
          _activeSubtitleTrackId = null;
          unawaited(_syncSubtitleRenderModeForTrack(sub));
          return;
        }
        if (sub.id == 'auto') return;
        final matched = player.state.tracks.subtitle.firstWhere(
          (t) => t.id == sub.id,
          orElse: () => sub,
        );
        _activeSubtitleTrackId = matched.id;
        unawaited(_syncSubtitleRenderModeForTrack(matched));
      }),
    );
    _subs.add(
      player.stream.playing.listen((playing) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (_useAudioFocus && playing && !_isPlaying) {
          unawaited(_deviceControls.requestAudioFocus());
        }
        _playing.value = playing;
      }),
    );
    _subs.add(
      player.stream.buffering.listen((buffering) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _isBuffering = buffering;
        _publishBufferStatus();
      }),
    );
    _subs.add(
      player.stream.buffer.listen((buf) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _onBuffer(buf);
      }),
    );
    _subs.add(
      player.stream.bufferingPercentage.listen((pct) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if ((pct - _bufferingPercent).abs() >= 2 || pct >= 99) {
          _bufferingPercent = pct;
          _publishBufferStatus();
        }
      }),
    );
    _subs.add(
      player.stream.position.listen((pos) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (!widget.isLiveMode && _isResolving) return;
        _onPosition(pos);
      }),
    );
    _subs.add(
      player.stream.duration.listen((dur) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (!widget.isLiveMode && _isResolving) return;
        _onDuration(dur);
      }),
    );
    _subs.add(
      player.stream.volume.listen((vol) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        setState(() => _volume = vol);
      }),
    );
    _subs.add(
      player.stream.completed.listen((completed) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive || widget.isLiveMode) return;
        _onCompletionChanged(completed);
      }),
    );
    _subs.add(
      player.stream.videoParams.listen((vp) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted) return;
        if ((vp.w ?? 0) > 0 && (vp.h ?? 0) > 0) {
          unawaited(_readMediaProperty(chapters: false));
          if (!widget.isLiveMode && _chapterQuery.retry && _chapterQuery.token == _openMediaToken) {
            unawaited(_readMediaProperty(chapters: true));
          }
          if (widget.isLiveMode) {
            _hasReceivedValidPlayback = true;
            _liveConnectWatchdog?.cancel();
          }
        }
        _mpvColorMatrix = vp.colormatrix;
        _mpvColorLevels = vp.colorlevels;
        _mpvPrimaries = vp.primaries;
        _mpvGamma = vp.gamma;
        _mpvPixelFormat = vp.pixelformat;
        _mpvHwPixelFormat = vp.hwPixelformat;
        _scheduleDoviSync();
      }),
    );
    _subs.add(
      player.stream.error.listen((err) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || err.trim().isEmpty) return;
        if (MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
          debugPrint('[PlayerPage] Ignored non-fatal mpv hwdec log: $err');
          return;
        }
        if (_tryAutoFallbackOnError(err)) {
          return;
        }
        setState(() {
          _errorMessage = '播放异常：$err';
          _streamErrorSelfHeal.recordStreamError(_position);
          _showOsd = true;
        });
      }),
    );
  }

  void _scheduleDoviSync() {
    if (_isDisposing || !mounted) return;
    _doviSyncQueue = _doviSyncQueue.then((_) => _syncDoviCorrection()).catchError(
      (Object e) => debugPrint('[PlayerPage] Dolby sync failed: ${e.runtimeType}'),
    );
  }

  DoviDetectionInput _buildDoviDetectionInput() {
    final ep = _currentEpisode;
    final variant = (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
        ? _variants[_selectedVariantIndex]
        : null;
    return DoviDetectionInput(
      title: widget.vod?.title ?? '',
      episodeName: ep?.name ?? '',
      fileName: ep?.panFileName ?? '',
      qualityLabel: variant?.label ?? _qualityLabel,
      streamUrl: _activeStreamUrl ?? variant?.url ?? '',
      container: _doviContainer,
      containerDoviProfile: _doviContainerProfile,
      colormatrix: _mpvColorMatrix,
      colorlevels: _mpvColorLevels,
      primaries: _mpvPrimaries,
      gamma: _mpvGamma,
      pixelformat: _mpvPixelFormat,
      hwPixelformat: _mpvHwPixelFormat,
      nativeEdrFailed: _nativeEdrFailed,
    );
  }

  Future<void> _handleNativeEdrMethodCall(MethodCall call) async {
    if (_isDisposing || !mounted || call.method != 'onState') return;
    final args = call.arguments;
    if (args is! Map) return;
    if (!_isNativeEdrActive || _isResolving || _castDevice != null) return;

    final failed = args['failed'] == true;
    final completed = args['completed'] == true;
    final playing = args['isPlaying'] == true;
    final buffering = args['isBuffering'] == true;
    final posMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final durMs = (args['durationMs'] as num?)?.toInt() ?? 0;

    if (failed) {
      await _fallbackFromNativeEdrToMpv(
        reason: '原生 EDR 不兼容当前流，已无缝切换至 GPU 校色',
      );
      return;
    }

    if (durMs > 0 || posMs > 500) {
      _hasReceivedValidPlayback = true;
      _nativeEdrTimeoutTimer?.cancel();
    }

    _playing.value = playing;
    _isBuffering = buffering;
    if (durMs > 0) {
      _duration = Duration(milliseconds: durMs);
      _applyInitialPosition(durMs);
    }
    if (posMs >= 0) _onPosition(Duration(milliseconds: posMs));
    _publishBufferStatus();

    _onCompletionChanged(completed);
  }

  Future<void> _disposeNativeEdrPlayer() async {
    _nativeEdrTimeoutTimer?.cancel();
    _nativeEdrTimeoutTimer = null;
    if (!_isApple || widget.testDisableNativePlayer) return;
    try {
      await _nativeEdrChannel.invokeMethod<void>('dispose');
    } catch (e) {
      debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
    }
    if (!_isDisposing && mounted && _isNativeEdrActive) {
      setState(() => _isNativeEdrActive = false);
    } else {
      _isNativeEdrActive = false;
    }
  }

  String _resolveNativeEdrStreamUrl() {
    final token = _activeProxyToken;
    if (token != null && token.isNotEmpty) {
      final mp4Url = widget.sourceManager.panResolver.buildMp4ProxyUrl(token);
      if (mp4Url != null && mp4Url.isNotEmpty) {
        return mp4Url;
      }
    }
    return _activeStreamUrl ?? '';
  }

  Future<void> _openInNativeAppleEdr({required int positionMs}) async {
    if (_isDisposing || !mounted || !_isApple) return;
    final streamUrl = _resolveNativeEdrStreamUrl();
    if (streamUrl.isEmpty) return;

    try {
      await _player?.pause();
    } catch (e) {
      debugPrint('[PlayerPage] pause failed: ${e.runtimeType}');
    }
    if (_isDisposing || !mounted) return;

    _hasReceivedValidPlayback = false;
    _nativeEdrTimeoutTimer?.cancel();
    setState(() {
      _isNativeEdrActive = true;
      _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr;
      _isBuffering = true;
      _publishBufferStatus();
    });

    final token = _activeProxyToken;
    final headers = (token != null && token.isNotEmpty)
        ? const <String, String>{}
        : _activeStreamHeaders;

    try {
      await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
        'mode': _aspectSpec.appleVideoGravity,
      });
      if (_isDisposing || !mounted) return;
      await _nativeEdrChannel.invokeMethod<void>('open', {
        'url': streamUrl,
        'headers': headers,
        'positionMs': positionMs,
        'speed': _speed,
        'volume': _volume.clamp(0.0, 100.0),
        'autoplay': true,
      });
      if (_isDisposing || !mounted) return;
      _nativeEdrTimeoutTimer = Timer(const Duration(seconds: 10), () {
        if (mounted && _castDevice == null && _isNativeEdrActive && !_hasReceivedValidPlayback) {
          unawaited(
            _fallbackFromNativeEdrToMpv(
              reason: '原生 EDR 缓冲超时，已切换至 GPU 校色',
            ),
          );
        }
      });
    } catch (e) {
      debugPrint('[PlayerPage] EDR open failed: ${e.runtimeType}');
      await _fallbackFromNativeEdrToMpv(
        reason: '原生 EDR 启动失败，已切换至 GPU 校色',
      );
    }
  }

  Future<void> _resumeMpvFromNativeEdr() async {
    if (_isDisposing || !mounted) return;
    final resumeMs = _position.inMilliseconds;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted) return;
    _pendingSeekMs = resumeMs > 1500 ? resumeMs : 0;
    final url = _activeStreamUrl;
    if (url != null && url.isNotEmpty) {
      _streamErrorSelfHeal.clear();
      _resetSubtitleStateForOpen();
      final openToken = _openMediaToken;
      await _mpvTuningFuture;
      if (_isDisposing || !mounted) return;
      await _player?.open(
        Media(
          url,
          httpHeaders:
              _activeStreamHeaders.isNotEmpty ? _activeStreamHeaders : null,
        ),
      );
      if (_isDisposing || !mounted) return;
      await _attachExternalSubtitlesForCurrentOpen(openToken);
      if (_isDisposing || !mounted) return;
      await _player?.setRate(_speed);
      if (_isDisposing || !mounted) return;
      await _player?.setVolume(_volume);
      if (_isDisposing || !mounted) return;
      await _applyAspectToUnderlyingEngines(_aspectSpec);
      if (_isDisposing || !mounted) return;
      _syncVideoViewAspectParameters(_aspectSpec);
    }
  }

  Future<void> _fallbackFromNativeEdrToMpv({required String reason}) async {
    if (_isDisposing || !mounted) return;
    _nativeEdrFailed = true;
    await _resumeMpvFromNativeEdr();
    if (_isDisposing || !mounted) return;
    _showHudHint(reason);
    _scheduleDoviSync();
  }

  Future<void> _syncDoviCorrection() async {
    if (_isDisposing || !mounted) return;
    if (widget.isLiveMode || _castDevice != null) return;

    final seq = _loadSeq;
    final requireProfile5 = !kIsWeb && Platform.isAndroid &&
        _doviPref == DoviEnginePreference.auto;
    final targetEngine = requireProfile5 && _doviContainerProfile != 5
        ? ActiveDoviEngine.none
        : DoviP5Shader.selectEngine(
            _buildDoviDetectionInput(),
            isApple: _isApple,
            preference: _doviPref,
          );

    if (targetEngine == ActiveDoviEngine.nativeAppleEdr) {
      if (!_isNativeEdrActive && (_activeStreamUrl?.isNotEmpty ?? false)) {
        final resumeMs = _position.inMilliseconds > 1500
            ? _position.inMilliseconds
            : _pendingSeekMs;
        await _openInNativeAppleEdr(positionMs: resumeMs);
      } else if (mounted && _activeDoviEngine != ActiveDoviEngine.nativeAppleEdr) {
        setState(() => _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr);
      }
      return;
    }

    if (_isNativeEdrActive) {
      await _resumeMpvFromNativeEdr();
      if (_isDisposing || !mounted) return;
    }

    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final shouldEnableShader = targetEngine == ActiveDoviEngine.mpvGpuShader;
    final matrixKey = DoviP5Shader.normalizeColorMatrix(_mpvColorMatrix);
    final levelsKey = DoviP5Shader.normalizeColorLevels(_mpvColorLevels);
    final nextKey = shouldEnableShader ? '$matrixKey/$levelsKey' : 'off';

    if (nextKey != _appliedDoviShaderKey) {
      _appliedDoviShaderKey = nextKey;
      final storage = widget.sourceManager.storage;

      if (shouldEnableShader) {
        final file = await DoviP5Shader.writeTempShaderFile(
          colormatrix: _mpvColorMatrix,
          colorlevels: _mpvColorLevels,
        );
        if (_isDisposing || !mounted || seq != _loadSeq) {
          _deleteShader(file);
          return;
        }
        final prevFile = _tempDoviShaderFile;
        _tempDoviShaderFile = file;
        if (prevFile != null && prevFile.path != file.path) {
          _deleteShader(prevFile);
        }

        if (!kIsWeb && Platform.isAndroid && storage.hardwareDecode) {
          await _setMpvProperty(platform, 'hwdec', 'mediacodec-copy');
          if (_isDisposing || !mounted || seq != _loadSeq) return;
        }
        await _setMpvProperty(platform, 'glsl-shaders', file.path);
        if (_isDisposing || !mounted) return;
      } else {
        await _setMpvProperty(platform, 'glsl-shaders', '');
        if (_isDisposing || !mounted) return;
        if (!kIsWeb && Platform.isAndroid) {
          await _setMpvProperty(
            platform,
            'hwdec',
            MpvNativeConfig.preferredHwdec(
              hardwareDecode: storage.hardwareDecode,
              isAndroid: true,
            ),
          );
          if (_isDisposing || !mounted) return;
        }
      }
    }

    if (!_isDisposing && mounted && seq == _loadSeq) {
      setState(() => _activeDoviEngine = targetEngine);
    }
  }

  void _cycleDoviMode() {
    final DoviEnginePreference next;
    if (_isApple) {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.nativeEdr,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    } else {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    }
    setState(() => _doviPref = next);
    _scheduleDoviSync();

    final input = _buildDoviDetectionInput();
    final hint = switch (next) {
      DoviEnginePreference.auto => '杜比引擎：自动探测',
      DoviEnginePreference.nativeEdr => (_isApple && !input.supportsAppleNativeEdr)
          ? 'MKV 容器暂不支持苹果原生 EDR，已切回 GPU 校色'
          : '杜比引擎：苹果原生 1600nit EDR',
      DoviEnginePreference.gpuShader => '杜比引擎：GPU 着色器校色',
      DoviEnginePreference.off => '杜比引擎：已关闭',
    };
    _showHudHint(hint);
    _wakeOsd();
  }

  String get _doviPillLabel {
    if (_isApple) {
      return switch (_doviPref) {
        DoviEnginePreference.nativeEdr =>
          _activeDoviEngine == ActiveDoviEngine.nativeAppleEdr
              ? '杜比·原生EDR'
              : '杜比·GPU校色',
        DoviEnginePreference.gpuShader => '杜比·GPU校色',
        DoviEnginePreference.off => '杜比·关',
        DoviEnginePreference.auto => switch (_activeDoviEngine) {
            ActiveDoviEngine.nativeAppleEdr => '杜比·自动(EDR)',
            ActiveDoviEngine.mpvGpuShader => '杜比·自动(GPU)',
            ActiveDoviEngine.none => '杜比引擎',
          },
      };
    }
    return switch (_doviPref) {
      DoviEnginePreference.gpuShader => '杜比校色·开',
      DoviEnginePreference.nativeEdr => '杜比校色·开',
      DoviEnginePreference.off => '杜比校色·关',
      DoviEnginePreference.auto =>
        _activeDoviEngine == ActiveDoviEngine.mpvGpuShader
            ? '杜比校色·自动(开)'
            : '杜比校色',
    };
  }

  Future<void> _togglePlayOrPause() async {
    if (_isDisposing || !mounted) return;
    if (_localMediaChanged) return _openLocalAfterCast();
    _liveConnectWatchdog?.cancel();
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>(_isPlaying ? 'pause' : 'play');
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.playOrPause();
  }

  Future<void> _seekToPosition(Duration target, {bool exact = false}) async {
    if (_isDisposing || !mounted) return;
    if (_castDevice != null) return _seekCast(target);
    if (_localMediaChanged) {
      _position = target;
      _publishProgress();
      return;
    }
    _cancelNextEpisodeCountdown();
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>(
          'seekTo',
          {'positionMs': target.inMilliseconds},
        );
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    _streamErrorSelfHeal.reanchor(target);
    final platform = _player?.platform;
    if (exact && platform is NativePlayer) {
      if (platform.disposed) return;
      final token = _openMediaToken;
      try {
        await platform.command(MpvNativeConfig.buildSeekCommand(target, exact: true));
        return;
      } on AssertionError catch (error) {
        if (platform.disposed) return;
        debugPrint('[PlayerPage] exact seek: ${error.runtimeType}');
      } on Exception catch (error) {
        debugPrint('[PlayerPage] exact seek: ${error.runtimeType}');
      }
      if (_isDisposing || !mounted || platform.disposed || token != _openMediaToken) {
        return;
      }
    }
    try {
      await _player?.seek(target);
    } on AssertionError {
      if (!_isDisposing && mounted && !(platform is NativePlayer && platform.disposed)) {
        rethrow;
      }
    }
  }

  Future<void> _setPlaybackRate(double rate) async {
    if (_isDisposing || !mounted) return;
    setState(() => _speed = rate);
    await _applyPlaybackRate(rate);
  }

  Future<void> _applyPlaybackRate(double rate) async {
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setSpeed', {'speed': rate});
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.setRate(rate);
  }

  Future<void> _setPlaybackVolume(double v) async {
    if (_isDisposing || !mounted) return;
    final clamped = _isNativeEdrActive
        ? v.clamp(0.0, 100.0)
        : SubtitleSupport.clampPlaybackVolume(v);
    setState(() => _volume = clamped);
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVolume', {'volume': clamped});
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.setVolume(clamped);
  }

  void _setTrackProperty(String name, String value) {
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      unawaited(_setMpvProperty(platform, name, value));
    }
  }

  void _setAudioChannelMode(String mode) {
    _audioChannelMode = mode;
    _setTrackProperty('audio-channels', mode);
    final storage = widget.sourceManager.storage;
    if (storage.isInitialized) unawaited(storage.setAudioChannelMode(mode));
  }

  void _setAudioDelay(double seconds) {
    _audioDelaySec = SubtitleSupport.clampAudioDelay(seconds);
    _setTrackProperty('audio-delay', _audioDelaySec.toStringAsFixed(1));
  }

  void _setSubtitleDelay(double seconds) {
    _subtitleDelaySec = SubtitleSupport.clampSubtitleDelay(seconds);
    _setTrackProperty('sub-delay', _subtitleDelaySec.toStringAsFixed(1));
  }

  void _setSubtitleScale(double scale) {
    _subtitleScale = SubtitleSupport.clampSubtitleScale(scale);
    _setTrackProperty('sub-scale', _subtitleScale.toStringAsFixed(2));
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    final storage = widget.sourceManager.storage;
    if (storage.isInitialized) unawaited(storage.setSubtitleScale(_subtitleScale));
  }

  void _setSubtitleBottomMargin(double margin) {
    _subtitleBottomMargin = SubtitleSupport.clampSubtitleBottomMargin(margin);
    final pos = SubtitleSupport.subtitleBottomMarginToMpvSubPos(_subtitleBottomMargin);
    _setTrackProperty('sub-pos', pos.toString());
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    final storage = widget.sourceManager.storage;
    if (storage.isInitialized) {
      unawaited(storage.setSubtitleBottomMargin(_subtitleBottomMargin));
    }
  }

  /// Automatic resilience on startup / format errors:
  /// - Live TV mode: seamlessly fails over across untried backup lines of the
  ///   current channel (with strict visited-set anti-loop guard).
  /// - VOD mode:
  ///   1. If currently routed through [LocalStreamProxy], silently retry the same
  ///      variant directly (`upstreamUrl` + `upstreamHeaders`) once.
  ///   2. If direct playback also fails and a fallback quality variant exists
  ///      (e.g. `4K 流畅` / `2K` / `超清` HLS), switch automatically with a light HUD hint.
  bool _tryAutoFallbackOnError(String err, {bool fromOpenCatch = false}) {
    if (!fromOpenCatch &&
        MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
      return false;
    }
    if (widget.isLiveMode) {
      // Ignore asynchronous duplicate mpv errors while actively switching
      // live lines or channels so a stale error never kills the new line.
      if (_isResolving && !fromOpenCatch) return true;
      final ch = _currentLiveChannel;
      if (ch == null || ch.urls.length <= 1) return false;
      final currentIdx = _liveLineIndex.clamp(0, ch.urls.length - 1);
      _liveTriedLines.add(currentIdx);
      final nextIdx = LiveChannelNavigator.nextFailoverLineIndex(
        totalLines: ch.urls.length,
        currentLineIndex: currentIdx,
        triedLineIndices: _liveTriedLines,
      );
      if (nextIdx == null) return false;
      _liveConnectWatchdog?.cancel();
      _streamErrorSelfHeal.clear();
      setState(() {
        _liveLineIndex = nextIdx;
        _errorMessage = '';
      });
      _showHudHint('线路 ${currentIdx + 1} 失败，自动切换备用源 ${nextIdx + 1}...');
      unawaited(_loadCurrentLiveChannel(isAutoFailover: true));
      return true;
    }
    if (_isResolving) return true;
    if (_variants.isEmpty) return false;
    final refreshPosition = _position.inMilliseconds;
    // On 429 or a startup 403 try the transcoded stream first. A mid-stream
    // 403 may just need a fresh URL at the current quality.
    final preferRefresh = refreshPosition > 2000 &&
        _directLinkRefreshGuard.attempts == 0 &&
        _isResolvableVodEpisode(_currentEpisode) &&
        DirectLinkRefreshGuard.isAuthOrExpiryError(err);
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
            ? _variants[_selectedVariantIndex]
            : null;
    if (AccountThrottleAutoSwitchGuard.isRateLimitError(err) &&
        !preferRefresh &&
        currentVariant != null &&
        !AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant) &&
        _autoFallbackStep < 2) {
      final transcodedIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
        _variants,
        currentIndex: _selectedVariantIndex,
      );
      if (transcodedIdx != null) {
        _autoFallbackStep = 2;
        _hasAutoSwitchedThrottledStream = true;
        _throttleGuard.reset();
        final target = _variants[transcodedIdx];
        _showHudHint('原画通道触发网盘限流，已自动切换至免限速 ${target.label}');
        unawaited(
          _openVariantAt(
            transcodedIdx,
            preservePosition: _position.inMilliseconds > 2000,
            forceBypassProxy: false,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    if (_directLinkRefreshGuard.canRefresh(
      error: err,
      isResolvableEpisode: _isResolvableVodEpisode(_currentEpisode),
      hasReceivedValidPlayback: _hasReceivedValidPlayback,
      positionMs: refreshPosition,
      isRefreshing: _isRefreshingDirectLink,
    )) {
      _directLinkRefreshGuard.markAttempt();
      unawaited(_refreshExpiredDirectLinkAndResume(refreshPosition));
      return true;
    }
    if (!fromOpenCatch &&
        !DirectLinkRefreshGuard.isFatalMidPlaybackError(err) &&
        !err.toLowerCase().contains('failed to recognize file format')) {
      return false;
    }

    // Stage 1: bypass LocalStreamProxy only on confirmed fatal open/format errors
    // (never silently) so cloud streams stay multi-connection accelerated.
    if (_isProxyAccelerated &&
        !_retriedDirectWithoutProxy &&
        _autoFallbackStep == 0) {
      _retriedDirectWithoutProxy = true;
      _autoFallbackStep = 1;
      _showHudHint('代理兼容重试（单路直连）...');
      unawaited(
        _openVariantAt(
          _selectedVariantIndex,
          preservePosition: false,
          forceBypassProxy: true,
          isAutoFallback: true,
        ),
      );
      return true;
    }

    // Stage 2: switch to next available transcoded/alternate quality variant.
    if (_autoFallbackStep < 2) {
      final nextIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
                _variants,
                currentIndex: _selectedVariantIndex,
              ) ??
              (_selectedVariantIndex + 1 < _variants.length
                  ? _selectedVariantIndex + 1
                  : null);
      if (nextIdx != null && nextIdx < _variants.length) {
        _autoFallbackStep = 2;
        final nextVariant = _variants[nextIdx];
        final keepProxyForTranscoded = nextVariant.useLocalProxy &&
            (LocalStreamProxy.isPlaylistUrl(nextVariant.url) ||
                nextVariant.isTranscoded);
        _showHudHint('原画格式兼容异常，已自动切换流畅线路');
        unawaited(
          _openVariantAt(
            nextIdx,
            preservePosition: false,
            forceBypassProxy: !keepProxyForTranscoded,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    return _tryAutoSwitchNextVodRoute();
  }

  bool _isResolvableVodEpisode(PlayEpisode? ep) =>
      ep != null && (ep.isPanLink || ep.siteKey.isNotEmpty || (widget.vod?.siteKey.isNotEmpty ?? false));

  Future<void> _refreshExpiredDirectLinkAndResume(int resumePosMs) async {
    final ep = _currentEpisode;
    if (ep == null) {
      setState(() => _isResolving = false);
      return;
    }
    final seq = ++_loadSeq;
    final targetPosMs = resumePosMs > 2000 ? resumePosMs : _pendingSeekMs;
    final preferredLabel = _qualityLabel;
    _isRefreshingDirectLink = true;
    _cancelNextEpisodeCountdown();
    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _pendingSeekMs = targetPosMs;
    });
    _showHudHint('直链已失效，正在无感刷新续播...');
    try {
      await _releaseActiveProxy();
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      await _releaseExternalSubtitleProxies();
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final stream = await widget.sourceManager.refreshEpisodeStream(
        ep,
        siteKey: widget.vod?.siteKey,
        playFlag: _currentSource?.name,
      );
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final variants = stream.variants.isNotEmpty ? stream.variants : [
        StreamVariant(label: stream.qualityLabel.isNotEmpty ? stream.qualityLabel : '直链', url: stream.url, headers: stream.headers, useLocalProxy: stream.useLocalProxy, mirrorUrls: stream.mirrorUrls, isVip: stream.isVip),
      ];
      _externalSubtitles = stream.subtitles;
      final preferred = variants.indexWhere((v) => v.label == preferredLabel);
      setState(() {
        _variants = variants;
        _selectedVariantIndex = preferred >= 0 ? preferred : 0;
        _retriedDirectWithoutProxy = false;
        _autoFallbackStep = 0;
      });
      await _openVariantAt(_selectedVariantIndex, seq: seq, preservePosition: false, isAutoFallback: true);
    } on PanAuthRequiredException catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      setState(() {
        _isResolving = false;
        _needsCloudAuth = true;
        _errorMessage = e.message;
        _showOsd = true;
      });
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      if (_tryAutoSwitchNextVodRoute(keepPosMs: targetPosMs)) return;
      setState(() {
        _isResolving = false;
        _errorMessage = PanResolver.formatErrorMessage(e, providerName: '视频源');
        _showOsd = true;
      });
    } finally {
      if (seq == _loadSeq) _isRefreshingDirectLink = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_orientationInitialized) return;
    _orientationInitialized = true;
    _initMobileOrientationAndImmersive();
  }

  void _initMobileOrientationAndImmersive() {
    final size = MediaQuery.maybeSizeOf(context);
    if (size == null) return;
    _managesPhoneOrientation = CupoDeviceProfile.canManagePhoneOrientation(
      context,
      viewportSize: size,
    );
    if (!_managesPhoneOrientation) return;

    PlayerPage._orientationReleaseTimer?.cancel();
    PlayerPage._orientationEpoch++;
    _enteredFromPortrait = size.height > size.width;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _didEnterImmersive = true;
    if (_enteredFromPortrait) _setPhoneOrientation(landscape: true);
  }

  void _setPhoneOrientation({required bool landscape}) {
    _isLandscapeLocked = landscape;
    _didSetPreferredOrientations = true;
    SystemChrome.setPreferredOrientations(
      landscape
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
  }

  // With no lock, a phone that entered in landscape still follows the sensor.
  bool get _phoneIsLandscape => _didSetPreferredOrientations
      ? _isLandscapeLocked
      : MediaQuery.orientationOf(context) == Orientation.landscape;

  void _togglePhoneOrientation() {
    _setPhoneOrientation(landscape: !_phoneIsLandscape);
    _showHudHint(_isLandscapeLocked ? '已切换横屏' : '已切换竖屏');
    _wakeOsd();
  }

  void _restoreMobileOrientation() {
    if (!_managesPhoneOrientation) return;
    if (_didEnterImmersive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (!_didSetPreferredOrientations) return;

    PlayerPage._orientationReleaseTimer?.cancel();
    final epoch = ++PlayerPage._orientationEpoch;
    if (!_enteredFromPortrait) {
      SystemChrome.setPreferredOrientations(const []);
      return;
    }

    // Rotate back first, then let the system resume its own rotation policy.
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    PlayerPage._orientationReleaseTimer = Timer(
      const Duration(milliseconds: 350),
      () {
        if (PlayerPage._orientationEpoch != epoch) return;
        PlayerPage._orientationReleaseTimer = null;
        SystemChrome.setPreferredOrientations(const []);
      },
    );
  }

  void _syncDesktopFullscreenState() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win != null) {
        _isDesktopFullscreen = win.isFullScreen;
      }
    } catch (_) {
      // Ignore if running in headless test environment.
    }
  }

  void _toggleDesktopFullscreen() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win == null) return;
      final next = !win.isFullScreen;
      win.isFullScreen = next;
      if (next) _enteredDesktopFullscreen = true;
      setState(() => _isDesktopFullscreen = next);
    } catch (_) {
      // Ignore window manager errors.
    }
  }

  @override
  void dispose() {
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'dispose');
    _isDisposing = true;
    _castPoll?.cancel();
    _dlna.dispose();
    if (_castDevice != null && _castMode.requiresForeground) {
      unawaited(_castProxy.stopLanRelay());
      unawaited(_deviceControls.setKeepScreenOn(false));
    }
    _nextEpisodePrefetch.clear();
    _nextEpisodeCountdownTimer?.cancel();
    _lockOverlayTimer?.cancel();
    _liveDigitBuffer.dispose();
    if (_useAudioFocus) {
      _deviceControls.setAudioFocusLostHandler(null);
      unawaited(_deviceControls.abandonAudioFocus());
    }
    ++_loadSeq;
    _statsTimer?.cancel();
    _statsTimer = null;
    _osdTimer?.cancel();
    _progressSaveTimer?.cancel();
    _hudHintTimer?.cancel();
    _liveConnectWatchdog?.cancel();
    _liveZapDebouncer.cancel();
    _nativeEdrTimeoutTimer?.cancel();
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    unawaited(_persistWatchProgress());
    unawaited(_releaseActiveProxy(notify: false));
    unawaited(_releaseExternalSubtitleProxies());
    if (_isApple && !widget.testDisableNativePlayer) {
      _nativeEdrChannel.setMethodCallHandler(null);
      unawaited(_disposeNativeEdrPlayer());
    }
    final player = _player;
    _player = null;
    _videoController = null;
    _chapters.dispose();
    _timeline.dispose();
    _bufferStatus.dispose();
    _telemetry.dispose();
    _playing.dispose();
    _errorPrimaryFocusNode.dispose();
    _errorScopeNode.dispose();
    _osdPrimaryFocusNode.dispose();
    _osdAspectFocusNode.dispose();
    _keyboardFocusNode.dispose();
    _restoreMobileOrientation();
    if (_isDesktop && _enteredDesktopFullscreen) {
      try {
        final win = WindowManager.instance.getCurrent();
        if (win != null && win.isFullScreen) {
          win.isFullScreen = false;
        }
      } catch (_) {
        // Ignore on exit.
      }
    }
    super.dispose();
    // Let Video finish detaching its surface before touching the native handle.
    if (player != null) {
      unawaited(Future<void>.microtask(() => _releasePlayer(player)));
    }
  }

  Future<void> _releasePlayer(Player player) async {
    try {
      await _mpvTuningFuture;
    } catch (e) {
      debugPrint('[PlayerPage] tuning shutdown: ${e.runtimeType}');
    }
    try {
      await _doviSyncQueue;
    } catch (e) {
      debugPrint('[PlayerPage] Dolby shutdown: ${e.runtimeType}');
    }
    try {
      await player.stop();
    } catch (e) {
      debugPrint('[PlayerPage] stop failed: ${e.runtimeType}');
    }
    try {
      await player.dispose();
    } catch (e) {
      debugPrint('[PlayerPage] dispose failed: ${e.runtimeType}');
    }
    final shader = _tempDoviShaderFile;
    if (shader != null) _deleteShader(shader);
  }

  void _deleteShader(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (e) {
      debugPrint('[PlayerPage] shader cleanup failed: ${e.runtimeType}');
    }
  }

  // ---------------------------------------------------------------------------
  // Media Loading & Progress Persistence
  // ---------------------------------------------------------------------------

  PlaySource? get _currentSource {
    final vod = widget.vod;
    if (vod == null || vod.playSources.isEmpty) return null;
    final safeIdx = _routeIndex.clamp(0, vod.playSources.length - 1);
    return vod.playSources[safeIdx];
  }

  PlayEpisode? get _currentEpisode {
    final src = _currentSource;
    if (src == null || src.episodes.isEmpty) return null;
    final safeIdx = _episodeIndex.clamp(0, src.episodes.length - 1);
    return src.episodes[safeIdx];
  }

  bool get _hasNextEpisode {
    final src = _currentSource;
    if (src == null) return false;
    return _episodeIndex + 1 < src.episodes.length;
  }

  LiveChannel? get _currentLiveChannel {
    if (widget.liveGroups.isEmpty) return null;
    final gIdx = _liveGroupIndex.clamp(0, widget.liveGroups.length - 1);
    final group = widget.liveGroups[gIdx];
    if (group.channels.isEmpty) return null;
    final cIdx = _liveChannelIndex.clamp(0, group.channels.length - 1);
    return group.channels[cIdx];
  }

  String get _displayTitle {
    if (widget.isLiveMode) {
      return _currentLiveChannel?.name ?? '电视直播';
    }
    final vodTitle = TitleCleaner.cleanTitle(widget.vod?.title ?? '');
    final epName = _currentEpisode?.name ?? '';
    return epName.isNotEmpty ? '$vodTitle · $epName' : vodTitle;
  }

  LocalStreamProxy get _castProxy =>
      widget.sourceManager.panResolver.streamProxy;

  Future<void> _pickCastDevice() async {
    if (_isResolving || _isModalSheetOpen || _castDevice != null) return;
    _isModalSheetOpen = true;
    _osdTimer?.cancel();
    final device = await showModalBottomSheet<DlnaDevice>(
      context: context,
      backgroundColor: CupoColors.surface,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const DlnaDevicePickerSheet(),
    );
    _isModalSheetOpen = false;
    if (!mounted) return;
    if (device == null || _isResolving) {
      _wakeOsd();
      return;
    }
    _cancelNextEpisodeCountdown();
    _liveConnectWatchdog?.cancel();
    _nativeEdrTimeoutTimer?.cancel();
    _statsTimer?.cancel();
    _keyboardFocusNode.requestFocus();
    final channel = _currentLiveChannel;
    if (channel != null && channel.urls.isNotEmpty) {
      final line = _liveLineIndex.clamp(0, channel.urls.length - 1);
      await _castStream(
        device,
        StreamVariant(
          label: _qualityLabel,
          url: channel.urls[line],
          headers: channel.headersForLine(line),
        ),
      );
    } else if (_variants.isNotEmpty) {
      final variant = _variants[_selectedVariantIndex];
      await _castStream(
        device,
        variant.copyWith(
          url: _activeUpstreamStreamUrl ?? variant.url,
          headers: _activeUpstreamStreamHeaders,
        ),
      );
    }
  }

  Future<void> _castStream(DlnaDevice device, StreamVariant variant) async {
    final first = _castDevice == null;
    final seq = first ? ++_loadSeq : _loadSeq;
    final wasPlaying = _isPlaying;
    final mode = DlnaCastService.classifyDeliveryMode(
      streamUrl: variant.url,
      headers: variant.headers,
      useLocalProxy: variant.useLocalProxy,
    );
    final resume = _pendingSeekMs > 0
        ? Duration(milliseconds: _pendingSeekMs)
        : _position;
    _castPoll?.cancel();
    setState(() {
      _castDevice = device;
      _castMode = mode;
      _castBusy = true;
      _castMessage = '正在连接电视…';
      _showOsd = false;
      _isResolving = false;
    });
    bool current() => mounted && seq == _loadSeq && _castDevice == device;
    try {
      if (first) {
        if (_isNativeEdrActive) {
          await _nativeEdrChannel.invokeMethod<void>('pause');
        } else {
          await _player?.pause();
        }
      }
      if (!current()) return;
      var url = variant.url;
      if (mode.requiresForeground) {
        final host = await DlnaCastService.detectLocalLanIpv4ForTarget(
          device.host,
        );
        if (!current()) return;
        if (host == '127.0.0.1') throw const FormatException('没有可用的局域网地址');
        final relay = await _castProxy.startLanRelay(
          lanHost: host,
          existingStreamToken: _activeProxyToken,
          upstreamUrl: url,
          headers: variant.headers,
          fileName: _currentEpisode?.panFileName,
          mirrorUrls: variant.mirrorUrls,
          isVip: variant.isVip,
        );
        url = relay.url.toString();
      } else {
        await _castProxy.stopLanRelay();
      }
      if (!current()) return;
      await _deviceControls.setKeepScreenOn(mode.requiresForeground);
      if (!current()) return;
      final mimeType = LocalStreamProxy.isHlsPlaylistUrl(url)
          ? 'application/vnd.apple.mpegurl'
          : Uri.parse(url).path.toLowerCase().endsWith('.mkv')
          ? 'video/x-matroska'
          : 'video/mp4';
      await _dlna.setAvTransportUri(
        device,
        url,
        title: _displayTitle,
        mimeType: mimeType,
      );
      if (!current()) return;
      await _dlna.play(device);
      if (!current()) return;
      _castPlaying = true;
      _pendingSeekMs = 0;
      _castMessage = '';
      if (!widget.isLiveMode && resume > const Duration(seconds: 5)) {
        await _seekCast(resume);
      }
      if (!current()) return;
      setState(() => _castBusy = false);
      _castPoll = Timer.periodic(
        const Duration(seconds: 2),
        (timer) => _pollCast(device, timer),
      );
    } on Exception {
      if (!current()) return;
      await _endCast(sendStop: false, resumeLocal: first && wasPlaying);
      if (mounted) _showHudHint('投屏失败，请检查局域网或更换清晰度');
    }
  }

  Future<void> _pollCast(DlnaDevice device, Timer timer) async {
    if (_pollingCast || _isResolving) return;
    _pollingCast = true;
    try {
      final info = await _dlna.getTransportInfo(device);
      if (!timer.isActive) return;
      setState(() {
        _castPlaying = info.state == 'PLAYING' || info.state == 'TRANSITIONING';
        _castMessage = info.state == 'STOPPED' ? '电视已停止播放' : '';
      });
      if (widget.isLiveMode) return;
      final progress = await _dlna.getPositionInfo(device);
      if (!timer.isActive || progress.relTime == 'NOT_IMPLEMENTED') return;
      setState(() {
        _position = progress.position;
        if (progress.duration > Duration.zero) _duration = progress.duration;
      });
    } on Exception {
      if (timer.isActive) setState(() => _castMessage = '暂时无法同步电视状态');
    } finally {
      _pollingCast = false;
    }
  }

  Future<void> _castCommand(Future<void> Function(DlnaDevice) action) async {
    final device = _castDevice;
    if (device == null) return;
    try {
      await action(device);
    } on Exception {
      if (mounted && device == _castDevice) {
        setState(() => _castMessage = '电视未响应，请重试或更换线路');
      }
    }
  }

  Future<void> _seekCast(Duration target) => _castCommand((device) async {
    final seq = _loadSeq;
    await _dlna.seek(device, target);
    if (mounted && seq == _loadSeq) setState(() => _position = target);
  });

  Future<void> _endCast({
    bool resumeLocal = false,
    bool sendStop = true,
    bool exiting = false,
  }) async {
    if (_castDevice == null) return;
    _castPoll?.cancel();
    ++_loadSeq;
    setState(() => _castBusy = true);
    if (sendStop) await _castCommand(_dlna.stop);
    if (!mounted) return;
    await _castProxy.stopLanRelay();
    await _deviceControls.setKeepScreenOn(false);
    if (!mounted) return;
    if (exiting) {
      _castDevice = null;
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _castDevice = null;
      _castBusy = false;
      _isResolving = false;
      _playing.value = false;
      _showOsd = true;
    });
    if (_localMediaChanged) {
      if (resumeLocal) await _openLocalAfterCast();
      return;
    }
    _startProxyTelemetry();
    if (!widget.isLiveMode && sendStop) {
      await _seekToPosition(_position, exact: true);
    }
    if (!mounted) return;
    if (resumeLocal && !_isPlaying) {
      if (_isNativeEdrActive) {
        await _nativeEdrChannel.invokeMethod<void>('play');
      } else {
        await _player?.play();
      }
    }
    if (mounted) _scheduleOsdAutoHide();
  }

  Future<void> _openLocalAfterCast() async {
    _localMediaChanged = false;
    if (widget.isLiveMode) {
      await _loadCurrentLiveChannel();
    } else if (_variants.isNotEmpty) {
      _pendingSeekMs = _position.inMilliseconds;
      await _openVariantAt(_selectedVariantIndex, preservePosition: false);
    } else {
      await _loadCurrentMedia();
    }
  }

  void _handleBackButtonPressed() {
    if (_castDevice != null && _castMode.requiresForeground) {
      unawaited(_confirmRelayExit());
      return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _confirmRelayExit() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    final exit = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('结束局域网中转？'),
        content: const Text('退出本页将中断电视播放。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保持中转继续'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('结束投屏并退出'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (exit == true) {
      await _endCast(exiting: true);
    }
    _isModalSheetOpen = false;
  }

  Widget _buildCastRemote(DlnaDevice device) {
    final busy = _castBusy || _isResolving;
    return ColoredBox(
      color: CupoColors.canvas,
      child: Column(
        children: [
          _buildTopBar(),
          if (busy) const LinearProgressIndicator(),
          Expanded(
            child: AbsorbPointer(
              absorbing: busy,
              child: DlnaCastRemoteView(
                device: device,
                mode: _castMode,
                title: _displayTitle,
                quality: _qualityLabel,
                isLive: widget.isLiveMode,
                playing: _castPlaying,
                position: _position,
                duration: _duration,
                message: _isResolving
                    ? _resolvingHint
                    : _errorMessage.isNotEmpty
                    ? '解析失败，请切换线路或剧集'
                    : _castMessage,
                onSeek: _seekCast,
                onToggle: () => _castCommand((d) async {
                  final play = !_castPlaying;
                  await (play ? _dlna.play(d) : _dlna.pause(d));
                  if (mounted && d == _castDevice) {
                    setState(() => _castPlaying = play);
                  }
                }),
                onVolume: (delta) => _castCommand((d) async {
                  final volume = await _dlna.getVolume(d);
                  if (volume != null && mounted && d == _castDevice) {
                    await _dlna.setVolume(d, volume + delta);
                  }
                }),
                onEpisodes: _showEpisodeOrChannelDrawer,
                onQuality: widget.isLiveMode
                    ? _showLiveChannelDrawer
                    : _canSwitchQualityOrRoute
                    ? _showQualityAndRouteSheet
                    : null,
                onResumeLocal: () => _endCast(resumeLocal: true),
                onStop: _endCast,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _loadCurrentMedia() async {
    if (_isDisposing || !mounted) return;
    _cancelNextEpisodeCountdown();
    if (widget.isLiveMode) {
      await _loadCurrentLiveChannel();
      return;
    }

    if (_castDevice != null) {
      _castPoll?.cancel();
      _localMediaChanged = true;
    }
    _heldSeekMs = null;
    _appliedIntroSkipForEpisode = false;
    _triggeredOutroForEpisode = false;
    _wasCompleted = false;
    _prefetchedNextForCurrentEpisode = false;
    _chapters.value = const [];
    _hwdecBadge = null;
    final seq = ++_loadSeq;
    _directLinkRefreshGuard.reset();
    _isRefreshingDirectLink = false;
    final ep = _currentEpisode;
    final cached = ep == null
        ? null
        : _nextEpisodePrefetch.takeIfMatches(
            routeIndex: _routeIndex,
            episodeIndex: _episodeIndex,
            episodeUrl: ep.url,
          );
    if (cached == null) _nextEpisodePrefetch.clear();
    if (ep == null) {
      if (_tryAutoSwitchNextVodRoute()) return;
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '当前线路暂无可播放剧集';
      });
      return;
    }

    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _needsCloudAuth = false;
      _variants = const [];
      _selectedVariantIndex = 0;
      _hasReceivedValidPlayback = false;
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _resolvingHint = ep.panProvider == 'baidu'
          ? '正在解析百度网盘 (会员原画 / 1080P 免限速)...'
          : (ep.isPanLink ? '正在解析 4K 原画直链...' : '正在加载视频流...');
      _qualityLabel = ep.panProvider == 'baidu'
          ? '自动'
          : (ep.isPanLink ? '4K 原画' : '直链');
    });

    await _releaseActiveProxy();
    await _releaseExternalSubtitleProxies();
    _externalSubtitles = const [];
    _userDisabledSubtitles = false;
    _userPreferredSubtitleKey = null;
    _activeSubtitleTrackId = null;
    if (_isDisposing || !mounted || seq != _loadSeq) return;

    try {
      final stream = cached ?? await widget.sourceManager.resolveEpisodeStream(
        ep,
        siteKey: widget.vod?.siteKey,
        playFlag: _currentSource?.name,
      );
      if (_isDisposing || !mounted || seq != _loadSeq) return;

      final variants = stream.variants.isNotEmpty
          ? stream.variants
          : [
              StreamVariant(
                label: stream.qualityLabel.isNotEmpty
                    ? stream.qualityLabel
                    : '直链',
                url: stream.url,
                headers: stream.headers,
                useLocalProxy: stream.useLocalProxy,
                mirrorUrls: stream.mirrorUrls,
                isVip: stream.isVip,
              ),
            ];
      _hasAutoSwitchedThrottledStream = false;
      _externalSubtitles = stream.subtitles;
      _throttleGuard.reset();

      setState(() {
        _variants = variants;
        _selectedVariantIndex = 0;
      });

      await _openVariantAt(
        0,
        seq: seq,
        preservePosition: false,
      );
    } on PanAuthRequiredException catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _needsCloudAuth = true;
        _errorMessage = e.message;
        _showOsd = true;
      });
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      if (_tryAutoSwitchNextVodRoute()) return;
      final providerLabel = switch (ep.panProvider) {
        'quark' => '夸克网盘',
        'uc' => 'UC 网盘',
        'baidu' => '百度网盘',
        _ => '视频源',
      };
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = PanResolver.formatErrorMessage(
          e,
          providerName: providerLabel,
        );
        _showOsd = true;
      });
    }
  }

  Future<void> _openVariantAt(
    int index, {
    int? seq,
    bool preservePosition = true,
    bool forceBypassProxy = false,
    bool isAutoFallback = false,
  }) async {
    if (_isDisposing || !mounted) return;
    if (index < 0 || index >= _variants.length) return;
    _cancelNextEpisodeCountdown();
    _chapters.value = const [];
    _hwdecBadge = null;
    final activeSeq = seq ?? ++_loadSeq;
    _statsTimer?.cancel();
    final variant = _variants[index];
    _castPoll?.cancel();
    _localMediaChanged = _castDevice != null;

    if (!isAutoFallback) {
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
    }
    _hasReceivedValidPlayback = false;
    _nativeEdrFailed = false;
    _doviContainer = null;
    _doviContainerProfile = null;
    _mpvColorMatrix = null;
    _mpvColorLevels = null;
    _mpvPrimaries = null;
    _mpvGamma = null;
    _mpvPixelFormat = null;
    _mpvHwPixelFormat = null;
    _appliedDoviShaderKey = null;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    if (preservePosition && _position.inMilliseconds > 2000) {
      _pendingSeekMs = _position.inMilliseconds;
    }

    final shouldUseProxy = variant.useLocalProxy && !forceBypassProxy;
    final proxy = widget.sourceManager.panResolver.streamProxy;

    _streamErrorSelfHeal.clear();
    setState(() {
      _selectedVariantIndex = index;
      _isResolving = true;
      _errorMessage = '';
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _activeDoviEngine = ActiveDoviEngine.none;
      _resolvingHint = shouldUseProxy
          ? (LocalStreamProxy.isHlsPlaylistUrl(variant.url)
              ? '正在启动 ${proxy.hlsPrefetchCount} 路并发 HLS 预取缓冲 (${variant.label})...'
              : (variant.isVip == false
                  ? '正在启动 ${proxy.effectiveNonVipConcurrencyFor(variant.url)} 路非会员并发加速 (${variant.label})...'
                  : (variant.mirrorUrls.length > 1
                      ? '正在启动 ${proxy.multiMirrorConcurrency} 路多节点极速缓冲 (${variant.label})...'
                      : '正在启动 ${proxy.maxConcurrency} 路并发缓冲 (${variant.label})...')))
          : (isAutoFallback
              ? '正在自动兼容重连 (${variant.label})...'
              : '正在切换至 ${variant.label}...');
      _qualityLabel = variant.label;
    });

    await _releaseActiveProxy();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final ep = _currentEpisode;
    final epFileName = (ep != null && ep.panFileName.isNotEmpty)
        ? ep.panFileName
        : ep?.name;

    if (_castDevice case final device?) {
      _activeUpstreamStreamUrl = variant.url;
      _activeUpstreamStreamHeaders = variant.headers;
      await _castStream(device, variant);
      return;
    }

    final resolver = widget.sourceManager.panResolver;
    final prepared = await resolver.prepareStreamForPlayback(
      url: variant.url,
      headers: variant.headers,
      qualityLabel: variant.label,
      useLocalProxy: shouldUseProxy,
      fileName: epFileName,
      mirrorUrls: variant.mirrorUrls,
      isVip: variant.isVip,
    );

    if (_isDisposing || !mounted || activeSeq != _loadSeq) {
      await resolver.releaseProxyStream(prepared.proxyToken);
      return;
    }

    _activeProxyToken = prepared.proxyToken;
    _startProxyTelemetry();
    _isProxyAccelerated = prepared.isProxied;
    _activeStreamUrl = prepared.url;
    _activeStreamHeaders = prepared.headers;
    _activeUpstreamStreamUrl = variant.url;
    _activeUpstreamStreamHeaders = variant.headers;

    if (_isApple && prepared.isProxied && prepared.proxyToken != null) {
      final probeStats = await widget.sourceManager.panResolver
          .probeProxyStats(prepared.proxyToken)
          .timeout(
            const Duration(seconds: 4),
            onTimeout: () => ProxyStreamStats.empty,
          );
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _doviContainer = probeStats.container;
      _doviContainerProfile = probeStats.doviProfile;
    }

    setState(() {
      _isResolving = false;
      _publishBufferStatus();
      _qualityLabel =
          prepared.qualityLabel.isNotEmpty ? prepared.qualityLabel : '直链';
    });

    final initialEngine = DoviP5Shader.selectEngine(
      _buildDoviDetectionInput(),
      isApple: _isApple,
      preference: _doviPref,
    );
    if (initialEngine == ActiveDoviEngine.nativeAppleEdr) {
      await _openInNativeAppleEdr(positionMs: _pendingSeekMs);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      if (preservePosition) {
        _showHudHint('已切换至 ${variant.label}');
      }
      _persistWatchProgress();
      _scheduleOsdAutoHide();
      return;
    }

    await _mpvTuningFuture;
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final player = _player;
    if (player != null) {
      _resetSubtitleStateForOpen();
      final openToken = _openMediaToken;
      try {
        await player.open(
          Media(
            prepared.url,
            httpHeaders: prepared.headers.isNotEmpty ? prepared.headers : null,
          ),
        );
      } catch (e) {
        if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
        if (_tryAutoFallbackOnError(e.toString(), fromOpenCatch: true)) return;
        setState(() {
          _isResolving = false;
          _errorMessage = PanResolver.formatErrorMessage(e, providerName: '视频源');
          _showOsd = true;
        });
        return;
      }
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      await _attachExternalSubtitlesForCurrentOpen(openToken);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _scheduleDoviSync();
      await player.setRate(_speed);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
    }
    if (preservePosition) {
      _showHudHint('已切换至 ${variant.label}');
    }
    _persistWatchProgress();
    _scheduleOsdAutoHide();
  }

  static bool _shouldForwardStreamHeadersToSubtitle(Uri subUri, Uri? streamUri) {
    final subHost = subUri.host.toLowerCase();
    final streamHost = streamUri?.host.toLowerCase() ?? '';
    if (subHost.isEmpty) return false;
    if (streamHost.isNotEmpty && subHost == streamHost) return true;
    if (DohResolver.isDomesticCloudDriveHost(subHost) &&
        streamHost.isNotEmpty &&
        DohResolver.isDomesticCloudDriveHost(streamHost)) {
      bool isQuark(String h) => h.contains('quark.cn') || h.contains('quark.sm.cn');
      bool isUc(String h) => h.contains('uc.cn') || h.contains('ucweb.com');
      bool isBaidu(String h) =>
          h.contains('baidu.com') || h.contains('baidupcs.com');
      return (isQuark(subHost) && isQuark(streamHost)) ||
          (isUc(subHost) && isUc(streamHost)) ||
          (isBaidu(subHost) && isBaidu(streamHost));
    }
    return false;
  }

  static String _preferredSubtitleFileName(
    playback_models.SubtitleTrack subtitle,
    Uri uri,
  ) {
    if (SubtitleSupport.isSubtitleFileName(subtitle.title)) {
      return subtitle.title.trim();
    }
    return uri.pathSegments.isNotEmpty ? uri.pathSegments.last : 'subtitle.srt';
  }

  static String _subtitleStem(String fileName) {
    final trimmed = fileName.trim().toLowerCase();
    final dot = trimmed.lastIndexOf('.');
    return dot > 0 ? trimmed.substring(0, dot) : trimmed;
  }

  static Map<String, String> _mergeExternalSubtitleHeaders(
    playback_models.SubtitleTrack subtitle,
    Uri subUri,
    Uri? streamUri,
    Map<String, String> streamHeaders,
  ) {
    final merged = <String, String>{...subtitle.headers};
    if (_shouldForwardStreamHeadersToSubtitle(subUri, streamUri) &&
        streamHeaders.isNotEmpty) {
      final existingLowerKeys =
          merged.keys.map((k) => k.toLowerCase()).toSet();
      for (final entry in streamHeaders.entries) {
        if (!existingLowerKeys.contains(entry.key.toLowerCase())) {
          merged[entry.key] = entry.value;
        }
      }
    }
    return merged;
  }

  Future<void> _attachExternalSubtitlesForCurrentOpen(int openToken) async {
    if (_externalSubtitles.isEmpty || _isDisposing || !mounted) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final streamUri =
        Uri.tryParse(_activeUpstreamStreamUrl ?? _activeStreamUrl ?? '');
    final streamHeaders = _activeUpstreamStreamHeaders.isNotEmpty
        ? _activeUpstreamStreamHeaders
        : _activeStreamHeaders;

    // Pair VobSub `.idx` tracks with their sibling `.sub` data files so both
    // share one `/sub/<token>/` directory when `mpv` loads `<base>.idx` and
    // fetches `<base>.sub` by relative path.
    final subTracksByStem = <String, ({playback_models.SubtitleTrack track, Uri uri})>{};
    final idxCandidates = <({playback_models.SubtitleTrack track, Uri uri, String stem})>[];
    for (final subtitle in _externalSubtitles) {
      final subUrl = subtitle.url.trim();
      final uri = Uri.tryParse(subUrl);
      if (subUrl.isEmpty ||
          uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }
      final fileName = _preferredSubtitleFileName(subtitle, uri);
      final lowerName = fileName.toLowerCase();
      if (lowerName.endsWith('.sub')) {
        subTracksByStem.putIfAbsent(
          _subtitleStem(fileName),
          () => (track: subtitle, uri: uri),
        );
      } else if (lowerName.endsWith('.idx')) {
        idxCandidates.add(
          (track: subtitle, uri: uri, stem: _subtitleStem(fileName)),
        );
      }
    }

    final companionByIdxUrl =
        <String, ({playback_models.SubtitleTrack track, Uri uri})>{};
    final pairedSubUrls = <String>{};
    for (final idx in idxCandidates) {
      final exact = subTracksByStem[idx.stem];
      if (exact != null) {
        companionByIdxUrl[idx.track.url.trim()] = exact;
        pairedSubUrls.add(exact.track.url.trim());
      } else if (idxCandidates.length == 1 && subTracksByStem.length == 1) {
        final onlySub = subTracksByStem.values.first;
        companionByIdxUrl[idx.track.url.trim()] = onlySub;
        pairedSubUrls.add(onlySub.track.url.trim());
      }
    }

    for (final subtitle in _externalSubtitles) {
      if (_isDisposing || !mounted || openToken != _openMediaToken) return;
      final subUrl = subtitle.url.trim();
      if (subUrl.isEmpty ||
          pairedSubUrls.contains(subUrl) ||
          !_attachedExternalSubUrlsForOpen.add(subUrl)) {
        continue;
      }
      final uri = Uri.tryParse(subUrl);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }

      var proxiedUrl = _externalSubtitleProxyUrls[subUrl];
      if (proxiedUrl == null) {
        final mergedHeaders = _mergeExternalSubtitleHeaders(
          subtitle,
          uri,
          streamUri,
          streamHeaders,
        );
        final preferredFileName = _preferredSubtitleFileName(subtitle, uri);
        final companion = companionByIdxUrl[subUrl];
        final companionHeaders = companion != null
            ? _mergeExternalSubtitleHeaders(
                companion.track,
                companion.uri,
                streamUri,
                streamHeaders,
              )
            : const <String, String>{};
        try {
          final proxiedUri =
              await widget.sourceManager.panResolver.registerSubtitleProxy(
            upstreamUrl: subUrl,
            headers: mergedHeaders,
            fileName: preferredFileName,
            companionSubUrl: companion?.track.url.trim(),
            companionSubHeaders: companionHeaders,
          );
          proxiedUrl = proxiedUri.toString();
          _externalSubtitleProxyUrls[subUrl] = proxiedUrl;
          final token = LocalStreamProxy.subtitleTokenFromUrl(proxiedUrl);
          if (token != null) _externalSubtitleProxyTokens.add(token);
        } catch (e) {
          debugPrint('[PlayerPage] registerSubtitleProxy failed: $e');
          continue;
        }
      }

      if (_isDisposing || !mounted || openToken != _openMediaToken) return;
      final title = subtitle.title.trim().isNotEmpty
          ? subtitle.title.trim()
          : '外挂字幕';
      final lang = subtitle.language.trim().isNotEmpty
          ? subtitle.language.trim()
          : SubtitleSupport.inferLanguageFromFileName(title);
      _externalSubtitleTitlesForOpen.add(title.toLowerCase());
      try {
        await platform.command([
          'sub-add',
          proxiedUrl,
          'auto',
          title,
          lang.isNotEmpty ? lang : 'auto',
        ]);
      } catch (e) {
        debugPrint('[PlayerPage] sub-add failed for $title: $e');
      }
    }
  }

  void _switchVodRoute(int nextRouteIndex, {bool isAutoFailover = false, int? overrideKeepPosMs}) {
    final vod = widget.vod;
    if (vod == null ||
        nextRouteIndex < 0 ||
        nextRouteIndex >= vod.playSources.length ||
        nextRouteIndex == _routeIndex) {
      return;
    }
    if (!isAutoFailover) {
      _vodRouteFailover.reset(nextRouteIndex);
      _directLinkRefreshGuard.reset();
      _persistWatchProgress();
    }
    _nextEpisodePrefetch.clear();
    final nextSource = vod.playSources[nextRouteIndex];
    final nextEpIdx = nextSource.episodes.isEmpty
        ? 0
        : _episodeIndex.clamp(0, nextSource.episodes.length - 1);
    final keepPos = overrideKeepPosMs ?? (_position.inMilliseconds > 2000 ? _position.inMilliseconds : _pendingSeekMs);
    setState(() {
      _routeIndex = nextRouteIndex;
      _episodeIndex = nextEpIdx;
      _pendingSeekMs = keepPos;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _showHudHint(isAutoFailover ? '当前线路失败，已自动切换至 ${nextSource.name}' : '切换线路：${nextSource.name}');
    _loadCurrentMedia();
  }

  bool _tryAutoSwitchNextVodRoute({int? keepPosMs}) {
    if (widget.isLiveMode || widget.testDisableAutoRouteFailover) return false;
    final vod = widget.vod;
    if (vod == null || vod.playSources.length < 2) return false;
    final next = _vodRouteFailover.nextUntriedRoute(
      totalRoutes: vod.playSources.length,
      currentRouteIndex: _routeIndex,
      isEligible: (i) => vod.playSources[i].episodes.isNotEmpty,
    );
    if (next == null) return false;
    _switchVodRoute(next, isAutoFailover: true, overrideKeepPosMs: keepPosMs);
    return true;
  }

  Future<void> _loadCurrentLiveChannel({bool isAutoFailover = false}) async {
    if (_isDisposing || !mounted) return;
    final seq = ++_loadSeq;
    _liveConnectWatchdog?.cancel();
    _openMediaToken++;
    _hwdecBadge = null;
    final ch = _currentLiveChannel;
    if (ch == null || ch.urls.isEmpty) {
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '该频道暂无可用直播线路';
      });
      return;
    }

    if (!isAutoFailover) {
      _liveTriedLines.clear();
    }
    _hasReceivedValidPlayback = false;

    final lineIdx = _liveLineIndex.clamp(0, ch.urls.length - 1);
    _liveTriedLines.add(lineIdx);
    final url = ch.urls[lineIdx];
    final lineHeaders = ch.headersForLine(lineIdx);
    final currentGroup = widget.liveGroups.isNotEmpty
        ? widget.liveGroups[_liveGroupIndex.clamp(0, widget.liveGroups.length - 1)]
        : null;
    if (currentGroup != null && widget.sourceManager.storage.isInitialized) {
      unawaited(
        widget.sourceManager.storage.setLastLiveChannel(
          sourceUrl: widget.liveSourceUrl,
          groupName: currentGroup.name,
          channelName: ch.name,
        ),
      );
    }
    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _resolvingHint = '正在连接 ${ch.name}（线路 ${lineIdx + 1}）...';
      _qualityLabel = '直播 · 线路${lineIdx + 1}';
    });

    await _releaseActiveProxy();
    if (!mounted || seq != _loadSeq) return;
    _localMediaChanged = _castDevice != null;
    if (_castDevice case final device?) {
      await _castStream(device, StreamVariant(label: _qualityLabel, url: url, headers: lineHeaders));
      return;
    }
    try {
      await _mpvTuningFuture;
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final testOpen = widget.testOnLiveOpen;
      if (widget.testDisableNativePlayer && testOpen != null) {
        await testOpen(url);
      } else {
        await _player?.open(
          Media(
            url,
            httpHeaders: lineHeaders.isNotEmpty ? lineHeaders : null,
          ),
        );
      }
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      setState(() => _isResolving = false);
      _publishBufferStatus();
      _scheduleOsdAutoHide();

      // Multi-line startup timeout watchdog: if a dead backup URL hangs without
      // producing video/position within 12s, automatically fail over to the next
      // untried line so the user never stares at an endless spinner.
      if (ch.urls.length > 1) {
        _liveConnectWatchdog = Timer(const Duration(seconds: 12), () {
          if (_isDisposing || !mounted || seq != _loadSeq || _hasReceivedValidPlayback) return;
          if (_errorMessage.isNotEmpty) return;
          _tryAutoFallbackOnError('连接超时');
        });
      }
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      if (_tryAutoFallbackOnError(e.toString(), fromOpenCatch: true)) {
        return;
      }
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '直播流连接失败：$e';
        _showOsd = true;
      });
    }
  }

  void _switchNextLiveLineFromError() {
    final ch = _currentLiveChannel;
    if (ch == null || ch.urls.length <= 1) {
      unawaited(_loadCurrentLiveChannel());
      return;
    }
    final nextIdx = (_liveLineIndex + 1) % ch.urls.length;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveLineIndex = nextIdx;
      _errorMessage = '';
    });
    _showHudHint('切换线路 ${nextIdx + 1}');
    unawaited(_loadCurrentLiveChannel());
  }

  void _switchNextLiveChannelNow() {
    _liveZapDebouncer.cancel();
    final next = LiveChannelNavigator.step(
      widget.liveGroups,
      groupIndex: _liveGroupIndex,
      channelIndex: _liveChannelIndex,
      delta: 1,
    );
    if (next == null) return;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveGroupIndex = next.groupIndex;
      _liveChannelIndex = next.channelIndex;
      _liveLineIndex = 0;
      _errorMessage = '';
    });
    _showHudHint(next.hudLabel);
    unawaited(_loadCurrentLiveChannel());
  }

  void _playEpisode(int index, {int seekMs = 0}) {
    final src = _currentSource;
    if (src == null || index < 0 || index >= src.episodes.length) return;
    _persistWatchProgress();
    _vodRouteFailover.reset(_routeIndex);
    setState(() {
      _episodeIndex = index;
      _pendingSeekMs = seekMs;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _loadCurrentMedia();
  }

  Future<void> _persistWatchProgress({bool periodic = false}) async {
    final vod = widget.vod;
    final ep = _currentEpisode;
    if (vod == null || ep == null) return;
    // Never overwrite valid resume progress with 0 while resolving, errored,
    // before duration is loaded, or before the initial resume seek has executed.
    if (_isResolving ||
        _errorMessage.isNotEmpty ||
        _duration.inMilliseconds <= 0 ||
        _pendingSeekMs > 0) {
      return;
    }
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    final progress = (vod.vodKey, _routeIndex, _episodeIndex, posMs, durMs);
    if (periodic && !_isPlaying && progress == _lastSaved) return;
    await widget.sourceManager.storage.upsertWatchHistory(
      WatchHistoryItem(
        vodKey: vod.vodKey,
        siteKey: vod.siteKey,
        siteName: vod.siteName,
        vodId: vod.id,
        title: TitleCleaner.cleanTitle(vod.title),
        posterUrl: vod.posterUrl,
        episodeName: ep.name,
        episodeIndex: _episodeIndex,
        routeIndex: _routeIndex,
        positionMs: posMs,
        durationMs: durMs,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    _lastSaved = progress;
  }

  // ---------------------------------------------------------------------------
  // OSD, Gestures & Keyboard Shortcuts
  // ---------------------------------------------------------------------------

  void _wakeOsd() {
    if (_isScreenLocked || _castDevice != null) return;
    if (!_showOsd) {
      setState(() => _showOsd = true);
    }
    _scheduleOsdAutoHide();
  }

  void _toggleOsd({bool focusOsdOnOpen = false}) {
    final nextVisible = !_showOsd;
    setState(() => _showOsd = nextVisible);
    if (nextVisible) {
      _scheduleOsdAutoHide();
      if (focusOsdOnOpen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_showOsd) return;
          if (_osdAspectFocusNode.canRequestFocus) {
            _osdAspectFocusNode.requestFocus();
          }
        });
      }
    } else {
      _osdTimer?.cancel();
      if (mounted && _keyboardFocusNode.canRequestFocus) {
        _keyboardFocusNode.requestFocus();
      }
    }
  }

  void _focusVodOsd() {
    if (_showOsd) {
      _osdPrimaryFocusNode.requestFocus();
      _scheduleOsdAutoHide();
      return;
    }
    _wakeOsd();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _showOsd && !_isModalSheetOpen) {
        _osdPrimaryFocusNode.requestFocus();
      }
    });
  }

  void _hideOsdAndRestoreFocus() {
    _osdTimer?.cancel();
    setState(() {
      _showOsd = false;
      _osdChildFocused = false;
    });
    if (mounted && _keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _scheduleOsdAutoHide() {
    _osdTimer?.cancel();
    final delay = _osdChildFocused
        ? const Duration(seconds: 6)
        : const Duration(milliseconds: 3500);
    _osdTimer = Timer(delay, () {
      if (!mounted) return;
      if (_isPlaying && !_isDraggingSlider && _errorMessage.isEmpty) {
        setState(() => _showOsd = false);
        if (_keyboardFocusNode.canRequestFocus && !_isLiveDrawerOpen) {
          _keyboardFocusNode.requestFocus();
        }
      }
    });
  }

  void _showHudHint(String text) {
    _hudHintTimer?.cancel();
    setState(() => _centerHudHint = text);
    _hudHintTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _centerHudHint = '');
    });
  }

  void _seekRelative(int deltaSeconds) {
    if (widget.isLiveMode || _duration.inMilliseconds <= 0) return;
    final nextMs = ((_heldSeekMs ?? _position.inMilliseconds) + deltaSeconds * 1000)
        .clamp(0, _duration.inMilliseconds);
    if (_heldSeekMs != null) _heldSeekMs = nextMs;
    unawaited(_seekToPosition(Duration(milliseconds: nextMs)));
    _showHudHint(deltaSeconds > 0 ? '+${deltaSeconds}s' : '${deltaSeconds}s');
    _wakeOsd();
  }

  void _adjustVolume(double delta) {
    unawaited(_setPlaybackVolume(_volume + delta));
    if (_volume > 0) _lastNonZeroVolume = _volume;
    _showHudHint('音量 ${_volume.round()}%');
    _wakeOsd();
  }

  void _toggleMute() {
    if (_volume > 0.5) {
      _lastNonZeroVolume = _volume;
      unawaited(_setPlaybackVolume(0));
      _showHudHint('已静音');
    } else {
      final restore = _lastNonZeroVolume > 5 ? _lastNonZeroVolume : 80.0;
      unawaited(_setPlaybackVolume(restore));
      _showHudHint('音量 ${restore.round()}%');
    }
    _wakeOsd();
  }

  void _zapLiveChannel(int delta) {
    final next = LiveChannelNavigator.step(
      widget.liveGroups,
      groupIndex: _liveGroupIndex,
      channelIndex: _liveChannelIndex,
      delta: delta,
    );
    if (next == null) return;
    _liveDigitBuffer.clear();
    _switchLiveChannel(next);
  }

  void _selectLiveNumber(int number) {
    if (_errorMessage.isNotEmpty || _osdChildFocused) return;
    final next = LiveChannelNavigator.findByChannelNumber(widget.liveGroups, number);
    if (next == null) {
      _showHudHint('未找到频道 $number');
      return;
    }
    _switchLiveChannel(next, immediate: true);
  }

  void _switchLiveChannel(LiveChannelPosition next, {bool immediate = false}) {
    // Immediately invalidate any in-flight live load / timeout watchdog so a
    // previous dead line cannot fire during the 180ms zap debounce window and
    // cross-talk into the newly selected channel.
    _liveConnectWatchdog?.cancel();
    _loadSeq++;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveGroupIndex = next.groupIndex;
      _liveChannelIndex = next.channelIndex;
      _liveLineIndex = 0;
      _errorMessage = '';
    });
    _showHudHint(next.hudLabel);
    if (immediate) {
      _liveZapDebouncer.cancel();
      unawaited(_loadCurrentLiveChannel());
      return;
    }
    _liveZapDebouncer.schedule(() {
      if (!mounted) return;
      unawaited(_loadCurrentLiveChannel());
    });
  }

  void _focusErrorPrimaryButton() {
    if (!mounted || _errorMessage.isEmpty) return;
    if (_isModalSheetOpen || _isLiveDrawerOpen) return;
    if (_errorPrimaryFocusNode.canRequestFocus) {
      _errorPrimaryFocusNode.requestFocus();
    } else if (_errorScopeNode.canRequestFocus) {
      _errorScopeNode.requestFocus();
    }
  }

  void _restorePlayerRootFocus() {
    if (!mounted || _errorMessage.isNotEmpty) return;
    if (_isModalSheetOpen || _isLiveDrawerOpen) return;
    if (_keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _restoreFocusAfterModalClosed() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isModalSheetOpen || _isLiveDrawerOpen) return;
      if (_errorMessage.isNotEmpty) {
        _focusErrorPrimaryButton();
      } else {
        _restorePlayerRootFocus();
      }
    });
  }

  void _syncErrorFocusTransition() {
    final errorVisible = _errorMessage.isNotEmpty;
    if (errorVisible && !_wasErrorVisible) {
      _wasErrorVisible = true;
      _isScreenLocked = false;
      _lockOverlayTimer?.cancel();
      _nextEpisodeCountdownTimer?.cancel();
      _nextEpisodeCountdownSec = 0;
      _osdTimer?.cancel();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _errorMessage.isEmpty) return;
        _liveDigitBuffer.clear();
        _focusErrorPrimaryButton();
      });
    } else if (!errorVisible && _wasErrorVisible) {
      _wasErrorVisible = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _restorePlayerRootFocus();
      });
    }
  }

  void _openSourceOrEpisodeMenu() {
    if (widget.isLiveMode) {
      unawaited(_showLiveChannelDrawer());
      return;
    }
    if (_canSwitchQualityOrRoute) {
      unawaited(_showQualityAndRouteSheet());
      return;
    }
    if ((_currentSource?.episodes.length ?? 0) > 1) {
      unawaited(_showEpisodeOrChannelDrawer());
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final horizontal =
        key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight;
    if (event is KeyUpEvent && horizontal) {
      _seekAccelerator.reset();
      _heldSeekMs = null;
    }
    final repeat = event is KeyRepeatEvent;
    if (event is! KeyDownEvent && !(repeat && horizontal && !widget.isLiveMode)) {
      return KeyEventResult.ignored;
    }
    if (_isScreenLocked) return KeyEventResult.handled;
    final errorVisible = _errorMessage.isNotEmpty;
    final isBackKey = key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack;
    final isMenuKey = LiveChannelNavigator.isMenuKey(key);
    final isDirectionKey = key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.tab;

    // When a modal sheet / drawer is open, never swallow its keys.
    if (_isModalSheetOpen || _isLiveDrawerOpen) {
      return KeyEventResult.ignored;
    }

    if (_castDevice != null) {
      if (!isBackKey) return KeyEventResult.ignored;
      _handleBackButtonPressed();
      return KeyEventResult.handled;
    }
    if (repeat && errorVisible) return KeyEventResult.ignored;

    // Error overlay active (both VOD & Live): NEVER swallow D-Pad navigation,
    // select/enter activation, or menu key. Back still exits cleanly, Menu
    // opens route/channel switcher directly, and directional/select keys
    // operate the error overlay buttons (recovering focus into the card if
    // focus ever lingered on the player root).
    if (errorVisible) {
      if (isBackKey) {
        if (_isDesktop && _isDesktopFullscreen) {
          _toggleDesktopFullscreen();
        } else {
          _handleBackButtonPressed();
        }
        return KeyEventResult.handled;
      }
      if (isMenuKey) {
        _openSourceOrEpisodeMenu();
        return KeyEventResult.handled;
      }
      if (widget.isLiveMode) {
        if (key == LogicalKeyboardKey.channelUp) {
          _zapLiveChannel(-1);
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.channelDown) {
          _zapLiveChannel(1);
          return KeyEventResult.handled;
        }
      }
      if (isDirectionKey || isTvActivateKey(key)) {
        if (!_errorScopeNode.hasFocus) {
          _focusErrorPrimaryButton();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      return KeyEventResult.ignored;
    }

    // When OSD is visible and focus is on an OSD control (e.g. TV remote D-pad),
    // allow directional and select/enter keys to operate the focused widget.
    final focusedOnOsdChild = _showOsd &&
        FocusManager.instance.primaryFocus != null &&
        FocusManager.instance.primaryFocus != _keyboardFocusNode;

    if (_nextEpisodeCountdownSec > 0) {
      if (isBackKey) {
        _cancelNextEpisodeCountdown();
        return KeyEventResult.handled;
      }
      if (isTvActivateKey(key)) {
        _playEpisode(_episodeIndex + 1);
        return KeyEventResult.handled;
      }
    }

    if (!focusedOnOsdChild && widget.isLiveMode) {
      if (_liveDigitBuffer.hasDigits && isBackKey) {
        _liveDigitBuffer.clear();
        return KeyEventResult.handled;
      }
      if (_liveDigitBuffer.hasDigits && isTvActivateKey(key)) {
        _liveDigitBuffer.commitNow();
        return KeyEventResult.handled;
      }
      final digit = LiveChannelNavigator.digitFromKey(key);
      if (digit != null) {
        _liveDigitBuffer.pushDigit(digit);
        return KeyEventResult.handled;
      }
    }

    if (!widget.isLiveMode &&
        !focusedOnOsdChild &&
        _isDesktop &&
        _handleDesktopShortcut(key)) {
      return KeyEventResult.handled;
    }

    if (widget.isLiveMode) {
      final action = LiveChannelNavigator.routeLiveKey(
        key,
        drawerOpen: _isLiveDrawerOpen,
        focusedOnOsdChild: focusedOnOsdChild,
        osdVisible: _showOsd,
        errorVisible: false,
      );
      switch (action) {
        case LiveRemoteAction.zapPrev:
          _zapLiveChannel(-1);
          return KeyEventResult.handled;
        case LiveRemoteAction.zapNext:
          _zapLiveChannel(1);
          return KeyEventResult.handled;
        case LiveRemoteAction.openDrawer:
          unawaited(_showLiveChannelDrawer());
          return KeyEventResult.handled;
        case LiveRemoteAction.toggleOsd:
          if (_showOsd && !focusedOnOsdChild) {
            // OSD is already visible (e.g. initial 3.5s banner) while focus is
            // still on the player root: hand focus straight into the OSD bar.
            _scheduleOsdAutoHide();
            if (_osdAspectFocusNode.canRequestFocus) {
              _osdAspectFocusNode.requestFocus();
            }
          } else {
            _toggleOsd(focusOsdOnOpen: true);
          }
          return KeyEventResult.handled;
        case LiveRemoteAction.hideOsd:
          _hideOsdAndRestoreFocus();
          return KeyEventResult.handled;
        case LiveRemoteAction.playPause:
          unawaited(_togglePlayOrPause());
          _showHudHint(_isPlaying ? '暂停' : '播放');
          _wakeOsd();
          return KeyEventResult.handled;
        case LiveRemoteAction.back:
          if (_isDesktop && _isDesktopFullscreen) {
            _toggleDesktopFullscreen();
          } else {
            _handleBackButtonPressed();
          }
          return KeyEventResult.handled;
        case LiveRemoteAction.ignored:
          if (_showOsd || focusedOnOsdChild) {
            _scheduleOsdAutoHide();
          }
          return KeyEventResult.ignored;
      }
    }

    final action = VodRemoteNavigator.routeVodKey(
      key,
      isTvMode: CupoDeviceProfile.isTvMode(context),
      focusedOnOsdChild: focusedOnOsdChild,
      osdVisible: _showOsd,
      isRepeat: repeat,
    );
    switch (action) {
      case VodRemoteAction.focusOsd:
        _focusVodOsd();
      case VodRemoteAction.openEpisodeDrawer:
        if ((_currentSource?.episodes.length ?? 0) > 1 || _chapters.value.isNotEmpty) {
          unawaited(_showEpisodeOrChannelDrawer());
        } else {
          _focusVodOsd();
        }
      case VodRemoteAction.openMenu:
        _openSourceOrEpisodeMenu();
      case VodRemoteAction.hideOsd:
        _hideOsdAndRestoreFocus();
      case VodRemoteAction.prevEpisode:
      case VodRemoteAction.nextEpisode:
        _playEpisode(_episodeIndex + (action == VodRemoteAction.nextEpisode ? 1 : -1));
        _wakeOsd();
      case VodRemoteAction.playPause:
        unawaited(_togglePlayOrPause());
        _showHudHint(_isPlaying ? '暂停' : '播放');
        _wakeOsd();
      case VodRemoteAction.seekLeft:
      case VodRemoteAction.seekRight:
        // Repeats can arrive faster than the decoder reports the previous seek.
        if (!repeat) _heldSeekMs = _position.inMilliseconds;
        final step = _seekAccelerator.nextStepSeconds(isRepeat: repeat);
        _seekRelative(action == VodRemoteAction.seekLeft ? -step : step);
      case VodRemoteAction.volumeUp:
      case VodRemoteAction.volumeDown:
        _adjustVolume(action == VodRemoteAction.volumeUp ? 10 : -10);
      case VodRemoteAction.back:
        if (_isDesktop && _isDesktopFullscreen) {
          _toggleDesktopFullscreen();
        } else {
          _handleBackButtonPressed();
        }
      case VodRemoteAction.ignored:
        if (focusedOnOsdChild) _scheduleOsdAutoHide();
        if (key == LogicalKeyboardKey.keyF) {
          _toggleDesktopFullscreen();
        } else if (key == LogicalKeyboardKey.keyM) {
          _toggleMute();
        } else {
          return KeyEventResult.ignored;
        }
    }
    return KeyEventResult.handled;
  }

  // ---------------------------------------------------------------------------
  // Track, Speed, Aspect & Drawer Modals
  // ---------------------------------------------------------------------------

  List<AudioTrack> get _audioTracks =>
      _player?.state.tracks.audio.where((t) => t.id != 'auto' && t.id != 'no').toList() ??
      const [];

  List<SubtitleTrack> get _subtitleTracks =>
      _player?.state.tracks.subtitle
          .where((t) => t.id != 'auto' && t.id != 'no')
          .toList() ??
      const [];

  void _selectAudioTrackByUser(AudioTrack track) {
    _autoSelectedAudioOpenToken = _openMediaToken;
    unawaited(_player?.setAudioTrack(track));
    final lang = SubtitleSupport.canonicalLanguageTag(
      language: track.language,
      title: track.title,
    );
    if (lang.isNotEmpty && widget.sourceManager.storage.isInitialized) {
      _preferredAudioLang = lang;
      unawaited(widget.sourceManager.storage.setPreferredAudioLang(lang));
    }
  }

  bool _handleDesktopShortcut(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.bracketLeft || key == LogicalKeyboardKey.bracketRight) {
      final up = key == LogicalKeyboardKey.bracketRight;
      final rate = up
          ? _speedOptions.firstWhere((r) => r > _speed, orElse: () => _speedOptions.last)
          : _speedOptions.lastWhere((r) => r < _speed, orElse: () => _speedOptions.first);
      unawaited(_setPlaybackRate(rate));
      _showHudHint('倍速 ${rate}x');
      return true;
    }
    if (_isNativeEdrActive) return false;
    if (key == LogicalKeyboardKey.keyZ || key == LogicalKeyboardKey.keyX) {
      _setSubtitleDelay(_subtitleDelaySec + (key == LogicalKeyboardKey.keyX ? 0.5 : -0.5));
      _showHudHint('字幕延迟 ${_subtitleDelaySec.toStringAsFixed(1)}s');
      return true;
    }
    if (key == LogicalKeyboardKey.keyA) {
      final tracks = _audioTracks;
      if (tracks.isEmpty) {
        _showHudHint('无可用音轨');
      } else {
        final id = _player?.state.track.audio.id;
        final next = tracks[(tracks.indexWhere((t) => t.id == id) + 1) % tracks.length];
        _selectAudioTrackByUser(next);
        _showHudHint('音轨 ${_formatAudioTrackLabel(next)}');
      }
      return true;
    }
    if (key == LogicalKeyboardKey.keyS) {
      final tracks = _subtitleTracks;
      if (tracks.isEmpty) {
        _showHudHint('无可用字幕轨');
        return true;
      }
      final id = _userDisabledSubtitles
          ? null
          : _activeSubtitleTrackId ?? _player?.state.track.subtitle.id;
      final next = tracks.indexWhere((t) => t.id == id) + 1;
      if (next == tracks.length) {
        _disableSubtitlesByUser();
        _showHudHint('字幕已关闭');
      } else {
        _selectSubtitleTrackByUser(tracks[next]);
        _showHudHint('字幕 ${_formatSubtitleTrackLabel(tracks[next])}');
      }
      return true;
    }
    return false;
  }

  Future<void> _showTracksDialog() async {
    if (_isModalSheetOpen) return;
    final player = _player;
    final audioTracks = _audioTracks;
    final subTracks = _subtitleTracks;
    final activeAudio = player?.state.track.audio;
    final activeSub = player?.state.track.subtitle;
    final effectiveSubId =
        _userDisabledSubtitles ? 'no' : (_activeSubtitleTrackId ?? activeSub?.id);
    final isSubOffSelected = effectiveSubId == null ||
        effectiveSubId == 'no' ||
        effectiveSubId == 'auto';

    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        builder: (_) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            Widget row(String label, List<Widget> controls) => Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(label, style: const TextStyle(color: CupoColors.textSecondary)),
                  ...controls,
                ],
              ),
            );

            Widget pill(String text, VoidCallback change, {bool selected = false}) =>
                CupoFocusPill(
                  label: text,
                  selected: selected,
                  fontSize: 12.5,
                  borderRadius: 10,
                  backgroundColor: CupoColors.surfaceElevated,
                  onSelect: () => setSheetState(change),
                );

            Widget delay(String label, double value, double step, ValueChanged<double> set) =>
                row(label, [
                  pill('-${step}s', () => set(value - step)),
                  pill('${value.toStringAsFixed(1)}s · 归零', () => set(0)),
                  pill('+${step}s', () => set(value + step)),
                ]);

            return SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '音轨与字幕',
                          style: TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (_isNativeEdrActive) ...[
                          const SizedBox(height: 12),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: CupoColors.surfaceElevated,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: CupoColors.gold.withValues(alpha: 0.4),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '当前为 Apple 原生 EDR 渲染模式，暂不支持内封与外挂字幕切换。',
                                  style: TextStyle(
                                    color: CupoColors.textPrimary,
                                    fontSize: 12.5,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                CupoFocusPill(
                                  label: '切至 GPU 校色并启用完整字幕',
                                  selected: true,
                                  autofocus: true,
                                  fontSize: 12.5,
                                  borderRadius: 10,
                                  backgroundColor: CupoColors.surface,
                                  onSelect: () {
                                    if (_isDisposing || !mounted) return;
                                    Navigator.of(ctx).pop();
                                    setState(
                                      () => _doviPref = DoviEnginePreference.gpuShader,
                                    );
                                    _scheduleDoviSync();
                                    _showHudHint('已切换至 GPU 校色并启用完整字幕');
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 14),
                        const Text(
                          '音轨',
                          style: TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (audioTracks.isEmpty)
                          const Text(
                            '当前片源仅包含默认音轨',
                            style: TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 13,
                            ),
                          )
                        else
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (var i = 0; i < audioTracks.length; i++)
                                CupoFocusPill(
                                  label: _formatAudioTrackLabel(audioTracks[i]),
                                  selected: activeAudio?.id == audioTracks[i].id,
                                  autofocus: !_isNativeEdrActive &&
                                      (activeAudio?.id == audioTracks[i].id ||
                                          (i == 0 && activeAudio == null)),
                                  fontSize: 12.5,
                                  borderRadius: 10,
                                  backgroundColor: CupoColors.surfaceElevated,
                                  onSelect: () {
                                    if (_isDisposing || !mounted) return;
                                    _selectAudioTrackByUser(audioTracks[i]);
                                    Navigator.of(ctx).pop();
                                  },
                                ),
                            ],
                          ),
                        if (!_isNativeEdrActive) ...[
                          row('声道', [
                            for (final (mode, label) in const [
                              ('auto-safe', '自动 (auto-safe)'),
                              ('stereo', '立体声 2.0'),
                            ])
                              pill(label, () => _setAudioChannelMode(mode),
                                  selected: _audioChannelMode == mode),
                          ]),
                          delay('音画同步', _audioDelaySec, 0.1, _setAudioDelay),
                        ],
                        row('音量增益', [
                          pill('-10%', () => _adjustVolume(-10)),
                          Text(
                            '${_volume.round()}%',
                            style: TextStyle(
                              color: _volume > 100 ? CupoColors.gold : CupoColors.textPrimary,
                            ),
                          ),
                          pill('+10%', () => _adjustVolume(10)),
                        ]),
                        const SizedBox(height: 18),
                        const Text(
                          '内封 / 外挂字幕',
                          style: TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            CupoFocusPill(
                              label: '关闭字幕',
                              selected: isSubOffSelected,
                              autofocus: !_isNativeEdrActive &&
                                  audioTracks.isEmpty &&
                                  isSubOffSelected,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                if (_isDisposing || !mounted) return;
                                _disableSubtitlesByUser();
                                Navigator.of(ctx).pop();
                              },
                            ),
                            for (final track in subTracks)
                              CupoFocusPill(
                                label: _formatSubtitleTrackLabel(track),
                                selected: !_userDisabledSubtitles &&
                                    effectiveSubId == track.id,
                                autofocus: !_isNativeEdrActive &&
                                    audioTracks.isEmpty &&
                                    !_userDisabledSubtitles &&
                                    effectiveSubId == track.id,
                                fontSize: 12.5,
                                borderRadius: 10,
                                backgroundColor: CupoColors.surfaceElevated,
                                onSelect: () {
                                  if (_isDisposing || !mounted) return;
                                  _selectSubtitleTrackByUser(track);
                                  Navigator.of(ctx).pop();
                                },
                              ),
                          ],
                        ),
                        if (!_isNativeEdrActive) ...[
                          TextButton(
                            onPressed: () async {
                              var input = '';
                              final value = await showDialog<String>(
                                context: ctx,
                                builder: (dialogCtx) => AlertDialog(
                                  title: const Text('添加外挂字幕'),
                                  content: TextField(
                                    autofocus: true,
                                    onChanged: (value) => input = value,
                                    decoration: const InputDecoration(hintText: '字幕链接或本地绝对路径'),
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () => Navigator.pop(dialogCtx),
                                      child: const Text('取消'),
                                    ),
                                    TextButton(
                                      onPressed: () => Navigator.pop(dialogCtx, input),
                                      child: const Text('挂载'),
                                    ),
                                  ],
                                ),
                              );
                              if (value == null || !ctx.mounted) return;
                              Navigator.pop(ctx);
                              await _attachManualExternalSubtitle(value);
                            },
                            child: const Text('+ 添加外挂字幕'),
                          ),
                          delay('字幕偏移', _subtitleDelaySec, 0.5, _setSubtitleDelay),
                          row('字幕字号', [
                            for (final scale in const [0.75, 1.0, 1.25, 1.5])
                              pill('${scale}x', () => _setSubtitleScale(scale),
                                  selected: _subtitleScale == scale),
                          ]),
                          row('字幕底边', [
                            for (final (margin, label) in const [
                              (18.0, '低'), (36.0, '标准'), (64.0, '高'), (96.0, '更高'),
                            ])
                              pill(label, () => _setSubtitleBottomMargin(margin),
                                  selected: _subtitleBottomMargin == margin),
                          ]),
                        ],
                      ],
                    ),
                  ),
                ),
              );
          },
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  Widget _skipControls(BuildContext sheetContext) {
    final storage = widget.sourceManager.storage;
    final key = widget.vod!.vodKey;
    Widget pill(String label, VoidCallback save) => CupoFocusPill(
      label: label,
      selected: false,
      backgroundColor: CupoColors.surfaceElevated,
      onSelect: () {
        save();
        Navigator.of(sheetContext).pop();
      },
    );
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        const Text('片头/片尾跳过', style: TextStyle(color: CupoColors.textSecondary)),
        pill(
          _introSkipSec == 0 ? '设片头' : '片头 ${formatPlaybackTime(_introSkipSec * 1000)}',
          () {
            setState(() => _introSkipSec = _position.inSeconds.clamp(1, 600));
            unawaited(storage.setVodSkipSettings(key, introSec: _introSkipSec));
            _showHudHint('片头 ${formatPlaybackTime(_introSkipSec * 1000)}');
          },
        ),
        pill(
          _outroSkipSec == 0 ? '设片尾' : '片尾 ${formatPlaybackTime(_outroSkipSec * 1000)}',
          () {
            if (_duration.inMilliseconds <= 0) {
              _showHudHint('请等待视频时长加载');
              return;
            }
            setState(() => _outroSkipSec = (_duration - _position).inSeconds.clamp(1, 600));
            unawaited(storage.setVodSkipSettings(key, outroSec: _outroSkipSec));
            _showHudHint('片尾 ${formatPlaybackTime(_outroSkipSec * 1000)}');
          },
        ),
        if (_introSkipSec > 0 || _outroSkipSec > 0)
          pill('清除', () {
            setState(() => _introSkipSec = _outroSkipSec = 0);
            _cancelNextEpisodeCountdown();
            unawaited(storage.clearVodSkipSettings(key));
            _showHudHint('已清除片头片尾设置');
          }),
      ],
    );
  }

  Future<void> _showSpeedSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        isScrollControlled: true,
        builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '播放倍速',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (final rate in _speedOptions)
                      CupoFocusPill(
                        label: '${rate}x',
                        selected: (_speed - rate).abs() < 0.01,
                        autofocus: (_speed - rate).abs() < 0.01,
                        fontSize: 13,
                        borderRadius: 10,
                        backgroundColor: CupoColors.surfaceElevated,
                        onSelect: () {
                          if (!mounted) return;
                          unawaited(_setPlaybackRate(rate));
                          _showHudHint('倍速 ${rate}x');
                          Navigator.of(ctx).pop();
                        },
                      ),
                  ],
                ),
                if (!widget.isLiveMode && widget.vod != null) ...[
                  const SizedBox(height: 12),
                  _skipControls(ctx),
                ],
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  bool get _canSwitchQualityOrRoute {
    if (widget.isLiveMode) return false;
    final routeCount = widget.vod?.playSources.length ?? 0;
    return _variants.length > 1 || routeCount > 1;
  }

  Future<void> _showQualityAndRouteSheet() async {
    if (!_canSwitchQualityOrRoute || _isModalSheetOpen) return;
    final routes = widget.vod?.playSources ?? const <PlaySource>[];
    final hasVariants = _variants.length > 1;
    final safeRouteIndex = routes.isEmpty
        ? 0
        : _routeIndex.clamp(0, routes.length - 1);

    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: SingleChildScrollView(
              child: FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '清晰度与线路切换',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (hasVariants) ...[
                      const SizedBox(height: 14),
                      const Text(
                        '清晰度（支持 8 路原画 / CDN 流畅秒切）',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < _variants.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_variant_pill_$i'),
                              label: _variants[i].useLocalProxy
                                  ? '${_variants[i].label} · ${(LocalStreamProxy.isPlaylistUrl(_variants[i].url) || _variants[i].isTranscoded) ? '免限速代理' : (_variants[i].mirrorUrls.length > 1 ? '16路加速' : '${_variants[i].isVip == false ? widget.sourceManager.panResolver.streamProxy.effectiveNonVipConcurrencyFor(_variants[i].url) : widget.sourceManager.panResolver.streamProxy.maxConcurrency}路加速')}'
                                  : _variants[i].label,
                              selected: i == _selectedVariantIndex,
                              autofocus: i == _selectedVariantIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted || i == _selectedVariantIndex) {
                                  return;
                                }
                                unawaited(
                                  _openVariantAt(i, preservePosition: true),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                    if (routes.length > 1) ...[
                      const SizedBox(height: 18),
                      const Text(
                        '播放线路',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < routes.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_route_pill_$i'),
                              label: routes[i].name,
                              selected: i == safeRouteIndex,
                              autofocus: !hasVariants && i == safeRouteIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted) return;
                                _switchVodRoute(i);
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  static String _formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
    }
    return '';
  }

  String get _bufferingStatusLabel {
    final parts = <String>[];
    if (_bufferingPercent > 0 && _bufferingPercent < 99.5) {
      parts.add('正在缓冲 ${_bufferingPercent.round()}%');
    } else {
      parts.add('正在缓冲...');
    }
    final speed = _formatSpeed(_proxySpeedBps);
    if (speed.isNotEmpty) {
      parts.add(speed);
    }
    return parts.join(' · ');
  }


  String get _topTelemetryLabel {
    final aheadSec = !widget.isLiveMode
        ? (_bufferedPosition - _position).inSeconds
        : 0;
    return ProxyTelemetryBadge.formatTopLabel(
      isResolving: _isResolving,
      isBuffering: _isBuffering,
      bufferingPercent: _bufferingPercent,
      isProxyAccelerated: _isProxyAccelerated,
      activeWorkers: _proxyActiveWorkers,
      effectiveWorkers: _proxyEffectiveWorkers,
      maxWorkers: _proxyMaxWorkers,
      proxyBufferedBytes: _proxyBufferedBytes,
      proxyMaxMemoryBytes: widget.sourceManager.panResolver.streamProxy.maxMemoryBytes,
      speedBps: _proxySpeedBps,
      bufferedAheadSeconds: aheadSec,
      isLiveMode: widget.isLiveMode,
    );
  }

  void _syncVideoViewAspectParameters(PlayerAspectSpec spec) {
    final videoState = _videoKey.currentState;
    if (videoState == null) return;
    final current = videoState.videoViewParametersNotifier.value;
    final next = PlayerAspectSpec.buildVideoViewParameters(current, spec);
    if (next != current) {
      videoState.videoViewParametersNotifier.value = next;
    }
  }

  Future<void> _applyAspectToUnderlyingEngines(PlayerAspectSpec spec) async {
    if (_isDisposing || !mounted) return;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
          'mode': spec.appleVideoGravity,
        });
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await PlayerAspectSpec.applyToMpv(
        (key, value) => _setMpvProperty(platform, key, value),
        spec,
      );
    }
  }

  void _cycleAspectRatio() {
    final next = PlayerAspectSpec.nextOf(_aspectMode);
    setState(() => _aspectMode = next.id);
    // Run after VideoState.didUpdateWidget's own post-frame callback so we
    // explicitly reset aspectRatio back to null (bypassing media_kit_video's
    // VideoViewParameters.copyWith null-coalescing bug).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.microtask(() {
        if (!mounted) return;
        _syncVideoViewAspectParameters(_aspectSpec);
      });
    });
    unawaited(_applyAspectToUnderlyingEngines(next));
    _showHudHint('画面：${next.label}');
    _wakeOsd();
  }

  Future<void> _showEpisodeOrChannelDrawer() async {
    if (widget.isLiveMode) {
      await _showLiveChannelDrawer();
      return;
    }
    final src = _currentSource;
    if (src == null || _isModalSheetOpen) return;

    final isCompactHeight = MediaQuery.sizeOf(context).height < 450;
    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        isScrollControlled: true,
        useSafeArea: true,
        constraints: const BoxConstraints(maxWidth: 900),
        builder: (ctx) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: isCompactHeight ? 0.82 : 0.62,
          maxChildSize: 0.9,
          builder: (_, scrollCtrl) => ValueListenableBuilder(
            valueListenable: _chapters,
            builder: (_, chapters, _) => PlayerEpisodeSheet(
              source: src,
              currentEpisodeIndex: _episodeIndex,
              scrollController: scrollCtrl,
              chapters: chapters,
              onSelectChapter: (chapter) {
                Navigator.of(ctx).pop();
                unawaited(
                  _seekToPosition(Duration(milliseconds: chapter.startMs), exact: true),
                );
              },
              onSelectEpisode: (idx) {
                Navigator.of(ctx).pop();
                if (!mounted) return;
                _playEpisode(idx, seekMs: 0);
              },
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  Future<void> _showLiveChannelDrawer() async {
    if (widget.liveGroups.isEmpty || _isLiveDrawerOpen) return;
    _isLiveDrawerOpen = true;
    var activeGroupIdx = _liveGroupIndex.clamp(0, widget.liveGroups.length - 1);
    final currentChannel = _currentLiveChannel;

    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        isScrollControlled: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final group = widget.liveGroups[activeGroupIdx];
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.65,
              maxChildSize: 0.85,
              builder: (_, scrollCtrl) => Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '切台与换线 · ${group.name}',
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (widget.liveGroups.length > 1) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 44,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          itemCount: widget.liveGroups.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (_, gIdx) {
                            final g = widget.liveGroups[gIdx];
                            final selected = gIdx == activeGroupIdx;
                            return CupoFocusPill(
                              key: ValueKey('live_drawer_group_$gIdx'),
                              label: '${g.name} (${g.channels.length})',
                              selected: selected,
                              autoSelectOnFocus: false,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              onSelect: () =>
                                  setSheetState(() => activeGroupIdx = gIdx),
                            );
                          },
                        ),
                      ),
                    ],
                    if (currentChannel != null &&
                        currentChannel.urls.length > 1) ...[
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < currentChannel.urls.length; i++)
                            CupoFocusPill(
                              key: ValueKey('live_drawer_line_$i'),
                              label: '线路 ${i + 1}',
                              selected: i == _liveLineIndex,
                              autoSelectOnFocus: false,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted) return;
                                _liveConnectWatchdog?.cancel();
                                _streamErrorSelfHeal.clear();
                                setState(() {
                                  _liveLineIndex = i;
                                  _errorMessage = '';
                                });
                                _loadCurrentLiveChannel();
                              },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 14),
                    Expanded(
                      child: ListView.separated(
                        controller: scrollCtrl,
                        itemCount: group.channels.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (_, idx) {
                          final ch = group.channels[idx];
                          final selected = activeGroupIdx == _liveGroupIndex &&
                              idx == _liveChannelIndex;
                          return CupoFocusableBox(
                            key: ValueKey('live_drawer_ch_${activeGroupIdx}_$idx'),
                            autofocus: selected,
                            onTap: () {
                              _liveZapDebouncer.cancel();
                              _liveConnectWatchdog?.cancel();
                              Navigator.of(ctx).pop();
                              if (!mounted) return;
                              _streamErrorSelfHeal.clear();
                              setState(() {
                                _liveGroupIndex = activeGroupIdx;
                                _liveChannelIndex = idx;
                                _liveLineIndex = 0;
                                _errorMessage = '';
                              });
                              _loadCurrentLiveChannel();
                            },
                            builder: (_, focused, hovered) => AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: selected
                                    ? CupoColors.red.withValues(alpha: 0.24)
                                    : (focused || hovered
                                        ? CupoColors.surfaceElevated
                                        : CupoColors.surfaceElevated
                                            .withValues(alpha: 0.65)),
                                borderRadius: BorderRadius.circular(11),
                                border: Border.all(
                                  color: focused
                                      ? Colors.white
                                      : (selected
                                          ? CupoColors.red
                                          : CupoColors.hairline),
                                  width: focused ? 2.2 : 1.0,
                                ),
                                boxShadow: focused
                                    ? [
                                        BoxShadow(
                                          color: Colors.white
                                              .withValues(alpha: 0.22),
                                          blurRadius: 10,
                                        ),
                                      ]
                                    : const [],
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      ch.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: selected || focused
                                            ? Colors.white
                                            : CupoColors.textPrimary,
                                        fontSize: 13.5,
                                        fontWeight: selected || focused
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    '${ch.urls.length} 线',
                                    style: TextStyle(
                                      color: focused
                                          ? Colors.white
                                          : CupoColors.textSecondary,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    } finally {
      _isLiveDrawerOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  PlayerAspectSpec get _aspectSpec => PlayerAspectSpec.fromId(_aspectMode);

  BoxFit get _videoBoxFit => _aspectSpec.fit;

  double? get _videoAspectRatio => _aspectSpec.aspectRatio;

  String get _aspectLabel => _aspectSpec.shortLabel;

  @override
  Widget build(BuildContext context) {
    final cast = _castDevice;
    if (cast == null) _syncErrorFocusTransition();
    final interceptRelay = cast != null && _castMode.requiresForeground;
    final screenW = MediaQuery.sizeOf(context).width;
    final errorVisible = _errorMessage.isNotEmpty;
    final isMobileTouch = CupoDeviceProfile.isMobileTouch(context);
    final interceptBackToHideOsd =
        !isMobileTouch &&
        cast == null &&
        _showOsd &&
        _osdChildFocused &&
        !errorVisible;

    return PopScope(
      canPop:
          !interceptRelay &&
          !interceptBackToHideOsd &&
          !_liveDigitBuffer.hasDigits &&
          _nextEpisodeCountdownSec == 0 &&
          !_isScreenLocked,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (interceptRelay) {
          unawaited(_confirmRelayExit());
        } else if (_isScreenLocked) {
          _toggleUnlockButton();
        } else if (_liveDigitBuffer.hasDigits) {
          _liveDigitBuffer.clear();
        } else if (_nextEpisodeCountdownSec > 0) {
          _cancelNextEpisodeCountdown();
        } else if (interceptBackToHideOsd) {
          _hideOsdAndRestoreFocus();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _keyboardFocusNode,
          autofocus: true,
          onKeyEvent: _handleKeyEvent,
          child: MouseRegion(
            onHover: (_) => _wakeOsd(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Native libmpv 4K Video surface or Apple AVPlayerLayer 1600-nit EDR view
                Center(
                  child: _isNativeEdrActive
                      ? _buildNativeAppleEdrSurface()
                      : (_videoController != null
                          ? Video(
                              key: _videoKey,
                              controller: _videoController!,
                              controls: NoVideoControls,
                              fit: _videoBoxFit,
                              aspectRatio: _videoAspectRatio,
                              fill: Colors.black,
                              subtitleViewConfiguration:
                                  _buildSubtitleViewConfiguration(),
                            )
                          : const ColoredBox(color: Colors.black)),
                ),

                // Gesture layer (tap to toggle OSD; double-tap left/center/right;
                // mobile/tablet left-half brightness & right-half volume swipe)
                Positioned.fill(
                  child: PlayerTouchGestureLayer.realtime(
                    locked: _isScreenLocked,
                    onTap: _isScreenLocked ? _toggleUnlockButton : _toggleOsd,
                    allowLongPressSpeed: !widget.isLiveMode,
                    onLongPressSpeedStart: () {
                      _speedBeforeLongPress = _speed;
                      unawaited(_applyPlaybackRate(2.0));
                    },
                    onLongPressSpeedEnd: () {
                      unawaited(_applyPlaybackRate(_speedBeforeLongPress ?? _speed));
                      _speedBeforeLongPress = null;
                    },
                    onDoubleTapDown: (details) {
                      final dx = details.localPosition.dx;
                      if (dx < screenW * 0.32) {
                        _seekRelative(-10);
                      } else if (dx > screenW * 0.68) {
                        _seekRelative(10);
                      } else {
                        unawaited(_togglePlayOrPause());
                        _showHudHint(_isPlaying ? '暂停' : '播放');
                      }
                    },
                    allowHorizontalSeek: !widget.isLiveMode,
                    readProgress: () => (_position, _duration),
                    onHorizontalSeekStart: _cancelNextEpisodeCountdown,
                    onHorizontalSeekCommit: (target) {
                      unawaited(_seekToPosition(target, exact: true));
                    },
                  ),
                ),

                if (cast != null)
                  _buildCastRemote(cast)
                else ...[
                // Buffering / Resolving indicator
                ValueListenableBuilder(
                  valueListenable: _bufferStatus,
                  builder: (_, status, _) {
                    if (!_isResolving && (!status.$1 || errorVisible)) {
                      return const SizedBox.shrink();
                    }
                    return IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 14,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xCC0A0B0E),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: CupoColors.hairline),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.2,
                                  color: CupoColors.red,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Flexible(
                                child: Text(
                                  _isResolving ? _resolvingHint : status.$2,
                                  style: const TextStyle(
                                    color: CupoColors.textPrimary,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),

                // Center transient HUD hint (+10s, Volume, Speed, Pause)
                if (_centerHudHint.isNotEmpty)
                  IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xD90A0B0E),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: CupoColors.hairlineStrong),
                        ),
                        child: Text(
                          _centerHudHint,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),

                // Cinema OSD Overlay (excluded from focus & pointer when error
                // overlay is active so TV D-Pad stays cleanly on error actions)
                Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onFocusChange: (hasFocus) {
                    if (_osdChildFocused != hasFocus && mounted) {
                      if (hasFocus) _liveDigitBuffer.clear();
                      setState(() => _osdChildFocused = hasFocus);
                      if (hasFocus) _scheduleOsdAutoHide();
                    }
                  },
                  child: ExcludeFocus(
                    excluding: !_showOsd || errorVisible,
                    child: IgnorePointer(
                      ignoring: !_showOsd || errorVisible,
                      child: AnimatedOpacity(
                        opacity: _showOsd && !errorVisible ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 220),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            _buildTopBar(),
                            _buildBottomBar(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                if (isMobileTouch && !errorVisible)
                  _buildLockButton(),
                if (_nextEpisodeCountdownSec > 0 && !errorVisible)
                  IgnorePointer(
                    ignoring: _isScreenLocked,
                    child: _buildNextEpisodeCountdown(),
                  ),

                // Error / Cloud Auth Required overlay (topmost Z-layer with
                // isolated FocusScope and high-contrast TV action buttons)
                if (errorVisible) _buildErrorOverlay(),
                if (_liveDigitBuffer.hasDigits)
                  IgnorePointer(
                    child: SafeArea(
                      minimum: const EdgeInsets.all(20),
                      child: Align(
                        alignment: Alignment.topRight,
                        child: Container(
                          key: const Key('player_live_digit_osd'),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.black87,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            'CH ${_liveDigitBuffer.digits}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 24,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorOverlay() {
    final hasBackupLiveLines = (_currentLiveChannel?.urls.length ?? 0) > 1;
    final hasLiveDrawer = widget.liveGroups.isNotEmpty;
    final showCloudBind = _needsCloudAuth && widget.onOpenCloudSettings != null;
    final hasVodSwitchRoute = _canSwitchQualityOrRoute;
    final hasVodEpisodes = (_currentSource?.episodes.length ?? 0) > 1;
    final hasMenuDrawer =
        widget.isLiveMode ? hasLiveDrawer : (hasVodSwitchRoute || hasVodEpisodes);

    final buttons = <Widget>[];
    var assignedPrimary = false;
    FocusNode? takePrimaryFocusNode() {
      if (assignedPrimary) return null;
      assignedPrimary = true;
      return _errorPrimaryFocusNode;
    }

    if (widget.isLiveMode) {
      if (hasBackupLiveLines) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_line_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.alt_route_rounded,
            label: '切换下一线路',
            onPressed: _switchNextLiveLineFromError,
          ),
        );
      }
      if (hasLiveDrawer) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_drawer_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.live_tv_rounded,
            label: '切换线路/选台',
            onPressed: () => unawaited(_showLiveChannelDrawer()),
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: _loadCurrentMedia,
        ),
      );
      if (hasLiveDrawer) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_channel_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.skip_next_rounded,
            label: '切下一频道',
            onPressed: _switchNextLiveChannelNow,
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
      );
    } else {
      if (showCloudBind) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_cloud_bind_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.qr_code_scanner_rounded,
            label: '前往设置扫码绑定',
            onPressed: () {
              Navigator.of(context).pop();
              widget.onOpenCloudSettings?.call();
            },
          ),
        );
      }
      if (hasVodSwitchRoute) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_switch_route_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.alt_route_rounded,
            label: '切换线路',
            onPressed: () => unawaited(_showQualityAndRouteSheet()),
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: _loadCurrentMedia,
        ),
      );
      if (hasVodEpisodes) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_episodes_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.video_library_rounded,
            label: '选集',
            onPressed: () => unawaited(_showEpisodeOrChannelDrawer()),
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
      );
    }

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.56),
        child: FocusScope(
          node: _errorScopeNode,
          autofocus: true,
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Container(
                key: const ValueKey('player_error_card'),
                constraints: const BoxConstraints(maxWidth: 520),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.surface.withValues(alpha: 0.97),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: CupoColors.hairlineStrong),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _needsCloudAuth
                          ? Icons.cloud_off_rounded
                          : Icons.error_outline_rounded,
                      color: _needsCloudAuth ? CupoColors.gold : CupoColors.red,
                      size: 38,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _errorMessage,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 18),
                    FocusTraversalGroup(
                      policy: OrderedTraversalPolicy(),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.center,
                        children: [
                          for (var i = 0; i < buttons.length; i++)
                            FocusTraversalOrder(
                              order: NumericFocusOrder(i.toDouble()),
                              child: buttons[i],
                            ),
                        ],
                      ),
                    ),
                    if (hasMenuDrawer) ...[
                      const SizedBox(height: 14),
                      Text(
                        widget.isLiveMode
                            ? '遥控器方向键切换操作 · 菜单键快速打开切台/换线列表'
                            : '遥控器方向键切换操作 · 菜单键快速打开换源/选集',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggleUnlockButton() {
    _lockOverlayTimer?.cancel();
    setState(() => _showLockOverlayButton = !_showLockOverlayButton);
    if (_showLockOverlayButton) {
      _lockOverlayTimer = Timer(const Duration(seconds: 3), () {
        if (_isDisposing || !mounted) return;
        setState(() => _showLockOverlayButton = false);
      });
    }
  }

  void _toggleScreenLock() {
    _lockOverlayTimer?.cancel();
    setState(() {
      _isScreenLocked = !_isScreenLocked;
      _showLockOverlayButton = false;
    });
    if (_isScreenLocked) {
      _hideOsdAndRestoreFocus();
      _toggleUnlockButton();
    } else {
      _wakeOsd();
    }
  }

  Widget _buildLockButton() {
    final visible = _isScreenLocked ? _showLockOverlayButton : _showOsd;
    return Align(
      alignment: Alignment.centerLeft,
      child: SafeArea(
        minimum: const EdgeInsets.only(left: 12),
        child: IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            child: IconButton(
              key: Key(_isScreenLocked ? 'player_unlock_btn' : 'player_lock_btn'),
              tooltip: _isScreenLocked ? '解锁' : '锁屏',
              style: IconButton.styleFrom(backgroundColor: Colors.black54),
              icon: Icon(
                _isScreenLocked ? Icons.lock_rounded : Icons.lock_open_rounded,
                color: Colors.white,
                size: 20,
              ),
              onPressed: _toggleScreenLock,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNextEpisodeCountdown() {
    final nextEp = _currentSource!.episodes[_episodeIndex + 1];
    return SafeArea(
      minimum: EdgeInsets.fromLTRB(12, 8, 16, _showOsd ? 132 : 16),
      child: Align(
        alignment: Alignment.bottomRight,
        child: Material(
          color: const Color(0xDC161923),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '${_nextEpisodeCountdownSec}s 后播放下一集：${nextEp.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: Colors.white),
                  ),
                ),
                TextButton(
                  onPressed: () => _playEpisode(_episodeIndex + 1),
                  child: const Text('立即播放', style: TextStyle(color: CupoColors.gold)),
                ),
                TextButton(
                  onPressed: _cancelNextEpisodeCountdown,
                  child: const Text('取消', style: TextStyle(color: Colors.white)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    final controls = <Widget>[
      IconButton(
        key: const ValueKey('player_back_btn'),
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        onPressed: _handleBackButtonPressed,
        icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
        color: Colors.white,
        tooltip: '返回',
      ),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          _displayTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      if (_managesPhoneOrientation && _castDevice == null)
        IconButton(
          key: const ValueKey('player_osd_rotate_btn'),
          tooltip: _phoneIsLandscape ? '切换竖屏' : '切换横屏',
          onPressed: _togglePhoneOrientation,
          icon: const Icon(
            Icons.screen_rotation_rounded,
            size: 20,
            color: Colors.white,
          ),
        ),
      if (!CupoDeviceProfile.isTvMode(context))
        IconButton(
          key: const ValueKey('player_cast_btn'),
          tooltip: _castDevice == null ? '投屏' : '投屏中',
          onPressed: _castDevice == null && !_isResolving
              ? _pickCastDevice
              : null,
          icon: Icon(
            _castDevice == null
                ? Icons.cast_rounded
                : Icons.cast_connected_rounded,
            color: _castDevice == null ? Colors.white : CupoColors.success,
          ),
        ),
    ];
    final badges = <Widget>[
      if (_castDevice == null) ...[
        ValueListenableBuilder(
          valueListenable: _telemetry,
          builder: (_, badge, _) {
            if (badge.$2.isEmpty) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: badge.$1
                      ? CupoColors.gold.withValues(alpha: 0.22)
                      : Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: badge.$1
                        ? CupoColors.gold.withValues(alpha: 0.5)
                        : CupoColors.hairline,
                  ),
                ),
                child: Text(
                  badge.$2,
                  style: TextStyle(
                    color: badge.$1 ? CupoColors.gold : CupoColors.textPrimary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            );
          },
        ),
        if (_hwdecBadge != null && !_isNativeEdrActive)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
              _hwdecBadge!,
              key: const Key('player_hwdec_badge'),
              style: const TextStyle(color: Colors.white, fontSize: 11),
            ),
          ),
        if (_qualityLabel.isNotEmpty)
          InkWell(
            onTap: _canSwitchQualityOrRoute ? _showQualityAndRouteSheet : null,
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: _qualityLabel.contains('4K')
                    ? CupoColors.red.withValues(alpha: 0.9)
                    : Colors.white.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      _qualityLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (_canSwitchQualityOrRoute) ...[
                    const SizedBox(width: 3),
                    const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 14,
                      color: Colors.white,
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    ];
    final compact =
        _managesPhoneOrientation && MediaQuery.sizeOf(context).width < 600;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xD90A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: compact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Row(children: controls),
                    Wrap(
                      alignment: WrapAlignment.end,
                      runSpacing: 4,
                      children: badges,
                    ),
                  ],
                )
              : Row(children: [...controls, ...badges]),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final isTv = CupoDeviceProfile.isTvMode(context);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xE60A0B0E), Color(0x990A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!widget.isLiveMode)
                ValueListenableBuilder(
                  valueListenable: _timeline,
                  builder: (_, progress, _) {
                    final totalMs = progress.duration.inMilliseconds.toDouble();
                    final currentMs = progress.preview ??
                        progress.position.inMilliseconds
                            .toDouble()
                            .clamp(0.0, totalMs);
                    return Row(
                      children: [
                        Text(
                          formatPlaybackTime(currentMs.round()),
                          style: const TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        Expanded(
                          child: ExcludeFocus(
                            excluding: isTv,
                            child: Slider(
                            value: totalMs > 0
                                ? currentMs.clamp(0.0, totalMs)
                                : 0.0,
                            max: totalMs > 0 ? totalMs : 1.0,
                            secondaryTrackValue: progress
                                .buffered.inMilliseconds
                                .toDouble()
                                .clamp(0.0, totalMs),
                            onChangeStart: (v) {
                              _cancelNextEpisodeCountdown();
                              _isDraggingSlider = true;
                              _dragSliderMs = v;
                              _publishProgress();
                              _osdTimer?.cancel();
                            },
                            onChanged: (v) {
                              _dragSliderMs = v;
                              _publishProgress();
                            },
                            onChangeEnd: (v) {
                              _isDraggingSlider = false;
                              _publishProgress();
                              unawaited(
                                _seekToPosition(
                                  Duration(milliseconds: v.round()),
                                  exact: true,
                                ),
                              );
                              _scheduleOsdAutoHide();
                            },
                          ),
                          ),
                        ),
                        Text(
                          formatPlaybackTime(progress.duration.inMilliseconds),
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              const SizedBox(height: 4),
              FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Row(
                children: [
                  ValueListenableBuilder(
                    valueListenable: _playing,
                    builder: (_, playing, _) => _OsdPillButton(
                      key: const ValueKey('player_osd_play_pause_btn'),
                      focusNode: _osdPrimaryFocusNode,
                      onTap: () {
                        unawaited(_togglePlayOrPause());
                        _wakeOsd();
                      },
                      icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      label: playing ? '暂停' : '播放',
                    ),
                  ),
                  if (!widget.isLiveMode && _hasNextEpisode)
                    _OsdPillButton(
                      key: const ValueKey('player_osd_next_ep_btn'),
                      onTap: () => _playEpisode(_episodeIndex + 1),
                      icon: Icons.skip_next_rounded,
                      label: '下一集',
                    ),
                  if (_isDesktop && !isTv) ...[
                    IconButton(
                      onPressed: _toggleMute,
                      icon: Icon(
                        _volume <= 0.5
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        size: 21,
                        color: CupoColors.textPrimary,
                      ),
                      tooltip: '静音 (M)',
                    ),
                    SizedBox(
                      width: 88,
                      child: Slider(
                        value: _volume.clamp(0.0, 130.0),
                        max: 130,
                        onChanged: (v) {
                          if (v > 0) _lastNonZeroVolume = v;
                          unawaited(_setPlaybackVolume(v));
                          _wakeOsd();
                        },
                      ),
                    ),
                  ],
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!widget.isLiveMode) ...[
                              if (_canSwitchQualityOrRoute) ...[
                                _OsdPillButton(
                                  key: const ValueKey('player_osd_quality_btn'),
                                  label: _variants.length > 1
                                      ? '清晰度'
                                      : '线路',
                                  onTap: _showQualityAndRouteSheet,
                                ),
                                const SizedBox(width: 8),
                              ],
                              _OsdPillButton(
                                key: const ValueKey('player_osd_speed_btn'),
                                label: '${_speed}x',
                                onTap: _showSpeedSheet,
                              ),
                              const SizedBox(width: 8),
                              _OsdPillButton(
                                key: const ValueKey('player_osd_dovi_btn'),
                                label: _doviPillLabel,
                                highlighted:
                                    _activeDoviEngine != ActiveDoviEngine.none,
                                onTap: _cycleDoviMode,
                              ),
                              const SizedBox(width: 8),
                            ],
                            _OsdPillButton(
                              key: const ValueKey('player_osd_tracks_btn'),
                              label: '音轨/字幕',
                              onTap: _showTracksDialog,
                            ),
                            const SizedBox(width: 8),
                            _OsdPillButton(
                              key: const ValueKey('player_osd_aspect_btn'),
                              focusNode: _osdAspectFocusNode,
                              label: _aspectLabel,
                              highlighted: _aspectMode !=
                                  PlayerAspectSpec.fitOriginal.id,
                              onTap: _cycleAspectRatio,
                            ),
                            const SizedBox(width: 8),
                            _OsdPillButton(
                              key: const ValueKey('player_osd_drawer_btn'),
                              label: widget.isLiveMode ? '切台/换线' : '选集',
                              onTap: _showEpisodeOrChannelDrawer,
                            ),
                            if (_isDesktop && !isTv) ...[
                              const SizedBox(width: 6),
                              IconButton(
                                onPressed: _toggleDesktopFullscreen,
                                icon: Icon(
                                  _isDesktopFullscreen
                                      ? Icons.fullscreen_exit_rounded
                                      : Icons.fullscreen_rounded,
                                  color: Colors.white,
                                  size: 23,
                                ),
                                tooltip: '全屏 (F)',
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              ),
              if (isTv && !widget.isLiveMode && _showOsd)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    '方向键选择 · 确认打开 · 频道键切集 · 返回隐藏',
                    key: Key('player_tv_remote_hint'),
                    style: TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNativeAppleEdrSurface() {
    final Widget platformView;
    if (!kIsWeb && Platform.isIOS) {
      platformView = const IgnorePointer(
        child: UiKitView(viewType: _nativeEdrViewType),
      );
    } else if (!kIsWeb && Platform.isMacOS) {
      platformView = const IgnorePointer(
        child: AppKitView(viewType: _nativeEdrViewType),
      );
    } else {
      platformView = const SizedBox.shrink();
    }

    final ratio = _videoAspectRatio;
    if (ratio != null) {
      return AspectRatio(
        aspectRatio: ratio,
        child: platformView,
      );
    }
    return SizedBox.expand(child: platformView);
  }

  String _formatAudioTrackLabel(AudioTrack track) {
    final parts = <String>[
      if ((track.title ?? '').trim().isNotEmpty) track.title!.trim(),
      if ((track.language ?? '').trim().isNotEmpty) track.language!.trim(),
    ];
    return parts.isNotEmpty ? parts.join(' · ') : '音轨 ${track.id}';
  }

  String _formatSubtitleTrackLabel(SubtitleTrack track) {
    return SubtitleSupport.formatTrackLabel(
      _describeSubtitleTrack(track),
      supportsPgsDecoder: _supportsPgsDecoder,
    );
  }
}

class _OsdPillButton extends StatelessWidget {
  const _OsdPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.highlighted = false,
    this.focusNode,
  });

  final String label;
  final IconData? icon;
  final VoidCallback onTap;
  final bool highlighted;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      focusNode: focusNode,
      ensureVisibleOnFocus: true,
      onTap: onTap,
      builder: (_, focused, hovered) => AnimatedScale(
        scale: focused ? 1.05 : 1.0,
        duration: const Duration(milliseconds: 120),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: highlighted
                ? CupoColors.red.withValues(alpha: focused ? 0.96 : 0.82)
                : (focused || hovered
                      ? Colors.white.withValues(alpha: 0.24)
                      : Colors.white.withValues(alpha: 0.12)),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: focused
                  ? Colors.white
                  : (highlighted ? CupoColors.red : CupoColors.hairline),
              width: focused ? 2.2 : 1.0,
            ),
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.28),
                      blurRadius: 10,
                    ),
                  ]
                : const [],
          ),
          child: icon != null
              ? Tooltip(
                  message: label,
                  child: Icon(icon, color: Colors.white, size: 26),
                )
              : Text(
                  label,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: focused || highlighted
                        ? FontWeight.w700
                        : FontWeight.w600,
                  ),
                ),
        ),
      ),
    );
  }
}
