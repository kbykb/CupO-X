import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;

import '../utils/doh_resolver.dart';
import '../utils/http_client.dart' as cupo_http;
import '../player/subtitle_support.dart';

/// Live telemetry snapshot for a registered [LocalStreamProxy] stream.
class ProxyStreamStats {
  const ProxyStreamStats({
    required this.bytesPerSecond,
    required this.activeWorkers,
    required this.bufferedBytes,
    required this.totalBytes,
    this.effectiveConcurrency = 0,
    this.maxConcurrency = 0,
    this.chunkSize = 0,
    this.maxBufferedChunks = 0,
    this.hotCacheBytes = 0,
    this.hotCacheHits = 0,
    this.hlsCacheBytes = 0,
    this.hlsCacheHits = 0,
    this.isNonVipBoost = false,
    this.hedgeCount = 0,
    this.strippedPrefixBytes = 0,
    this.doviScanBytes = 0,
    this.doviProfile,
    this.container,
  });

  final double bytesPerSecond;
  final int activeWorkers;
  final int bufferedBytes;
  final int totalBytes;
  final int effectiveConcurrency;
  final int maxConcurrency;
  final int chunkSize;
  final int maxBufferedChunks;
  final int hotCacheBytes;
  final int hotCacheHits;
  final int hlsCacheBytes;
  final int hlsCacheHits;
  final bool isNonVipBoost;
  final int hedgeCount;
  final int strippedPrefixBytes;
  final int doviScanBytes;
  final int? doviProfile;
  final String? container;

  static const ProxyStreamStats empty = ProxyStreamStats(
    bytesPerSecond: 0,
    activeWorkers: 0,
    bufferedBytes: 0,
    totalBytes: 0,
  );
}

/// Detected container format and optional camouflage prefix offset.
class DetectedMediaContainer {
  const DetectedMediaContainer({
    required this.headerOffset,
    required this.contentType,
  });

  /// Byte offset where the real video container begins (0 for normal files,
  /// e.g. 8 for 8-byte PNG-camouflaged Matroska/MP4 cloud-drive files).
  final int headerOffset;

  /// Canonical MIME type for the detected container (`video/x-matroska`, etc.).
  final String? contentType;
}

/// Cross-platform pure-Dart `dart:io` loopback HTTP proxy (`127.0.0.1:0`) that
/// accelerates single-connection rate-limited cloud direct links (Quark / UC 4K
/// MKV/MP4) using 8-way concurrent HTTP `Range` sliding-window prefetching.
///
/// Key guarantees:
/// - Listens strictly on `127.0.0.1` (never exposed to LAN).
/// - 512 KB first-chunk sprint for <1s time-to-first-frame, followed by 2 MB
///   parallel chunks across up to 8 concurrent connections.
/// - Automatic camouflage-header stripping: transparently detects and skips
///   fake PNG/GIF/JPEG/BMP prefixes prepended to Quark/UC 4K MKV/MP4 files so
///   `libmpv` sees a pure container at virtual byte 0 with exact seek offsets.
/// - Strict validation & adaptive concurrency backoff: rejects non-200/206 or
///   `text/*` / `application/json` risk-control error payloads, halves
///   concurrency (8 -> 4 -> 2 -> 1) on 403/429/503 with exponential backoff,
///   and never commits `200/206` headers until chunk 0 is verified.
/// - Dual concurrent Range tolerance: allows simultaneous header + EOF
///   `moov`/`Cues` probes without mutual cancellation or chunk mix-up.
/// - Strict sliding-window memory ceiling (<= 24 MB, max 10 buffered chunks).
class LocalStreamProxy {
  LocalStreamProxy({
    int? firstChunkSize,
    int? chunkSize,
    int? maxConcurrency,
    this.multiMirrorConcurrency = defaultMultiMirrorConcurrency,
    int? nonVipConcurrency,
    int? quarkNonVipConcurrency,
    int? quarkNonVipPeakConcurrency,
    int? maxBufferedChunks,
    int? maxMemoryBytes,
    int? hotCacheMaxBytes,
    int? hlsCacheMaxBytes,
    this.hlsPrefetchCount = defaultHlsPrefetchCount,
    this.backoffCooldown = defaultBackoffCooldown,
    this.aimdRecoveryChunks = defaultAimdRecoveryChunks,
    this.aimdRecoveryBytes = defaultAimdRecoveryBytes,
    Duration? hedgeDelay,
    double? hedgeMinBytesPerSecond,
    this.maxRedirects = 6,
    this.maxChunkRetries = 4,
    this.connectTimeout = const Duration(seconds: 12),
    this.idleChunkTimeout = defaultIdleChunkTimeout,
    this.chunkTimeout = defaultMaxChunkWallTimeout,
    this.probeReadBytes = defaultProbeReadBytes,
    DohResolver? dohResolver,
    DateTime Function()? clock,
    bool? isDesktopOverride,
  }) : _isDesktop = isDesktopOverride ?? _isDesktopPlatform,
       _clock = clock ?? DateTime.now,
       hasCustomFirstChunkSize = firstChunkSize != null,
       hasCustomChunkSize = chunkSize != null,
       hasCustomMaxConcurrency = maxConcurrency != null,
       hasCustomMaxBufferedChunks = maxBufferedChunks != null,
       hasCustomHedgeConfig =
           hedgeDelay != null || hedgeMinBytesPerSecond != null,
       firstChunkSize = firstChunkSize ?? defaultFirstChunkSize,
       chunkSize =
           chunkSize ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? desktopDefaultChunkSize
               : defaultChunkSize),
       maxConcurrency = maxConcurrency ?? defaultMaxConcurrency,
       nonVipConcurrency =
           nonVipConcurrency ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? defaultNonVipDesktopConcurrency
               : defaultNonVipMobileConcurrency),
       quarkNonVipConcurrency =
           quarkNonVipConcurrency ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? defaultQuarkNonVipDesktopConcurrency
               : defaultQuarkNonVipMobileConcurrency),
       quarkNonVipPeakConcurrency =
           quarkNonVipPeakConcurrency ?? defaultQuarkNonVipPeakConcurrency,
       maxBufferedChunks = maxBufferedChunks ?? defaultMaxBufferedChunks,
       maxMemoryBytes =
           maxMemoryBytes ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? desktopDefaultMaxMemoryBytes
               : defaultMaxMemoryBytes),
       hotCacheMaxBytes =
           hotCacheMaxBytes ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? desktopHotCacheMaxBytes
               : defaultHotCacheMaxBytes),
       hlsCacheMaxBytes =
           hlsCacheMaxBytes ??
           ((isDesktopOverride ?? _isDesktopPlatform)
               ? desktopHlsCacheMaxBytes
               : defaultHlsCacheMaxBytes),
       hedgeDelay = hedgeDelay ?? defaultHedgeDelay,
       hedgeMinBytesPerSecond =
           hedgeMinBytesPerSecond ?? defaultHedgeMinBytesPerSecond,
       dohResolver = dohResolver ?? DohResolver(),
       assert(multiMirrorConcurrency > 0),
       assert(probeReadBytes > 0),
       assert(aimdRecoveryChunks > 0),
       assert(aimdRecoveryBytes > 0),
       assert(hlsPrefetchCount >= 0) {
    assert(this.firstChunkSize > 0);
    assert(this.chunkSize > 0);
    assert(this.maxConcurrency > 0);
    assert(this.nonVipConcurrency > 0);
    assert(this.quarkNonVipConcurrency > 0);
    assert(this.quarkNonVipPeakConcurrency > 0);
    assert(this.maxBufferedChunks > 0);
    assert(this.maxMemoryBytes > 0);
    assert(this.hotCacheMaxBytes >= 0);
    assert(this.hlsCacheMaxBytes >= 0);
  }

  static bool get _isDesktopPlatform =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  static const int defaultFirstChunkSize =
      512 * 1024; // 512 KB VIP first-frame sprint
  static const int defaultChunkSize =
      2 * 1024 * 1024; // 2 MB VIP piece (mobile)
  static const int desktopDefaultChunkSize =
      4 * 1024 * 1024; // 4 MB VIP piece (desktop)
  static const int defaultMaxConcurrency =
      8; // 8 parallel TCP connections (VIP single host)
  static const int defaultMultiMirrorConcurrency =
      16; // 16 parallel across CDN mirrors
  static const int defaultMaxBufferedChunks = 24; // sliding-window chunks (VIP)
  static const int defaultMaxMemoryBytes = 32 * 1024 * 1024; // 32 MB mobile cap
  static const int desktopDefaultMaxMemoryBytes =
      64 * 1024 * 1024; // 64 MB desktop cap
  static const int defaultHotCacheMaxBytes =
      16 * 1024 * 1024; // 16 MB shared hot cache (mobile)
  static const int desktopHotCacheMaxBytes =
      24 * 1024 * 1024; // 24 MB shared hot cache (desktop)
  static const int defaultHlsCacheMaxBytes =
      16 * 1024 * 1024; // 16 MB HLS TS cache (mobile)
  static const int desktopHlsCacheMaxBytes =
      24 * 1024 * 1024; // 24 MB HLS TS cache (desktop)
  static const int defaultHlsPrefetchCount =
      4; // 4 parallel look-ahead TS segments
  static const int defaultProbeReadBytes =
      64 * 1024; // 64 KB initial probe + camouflage scan
  static const Duration defaultBackoffCooldown = Duration(seconds: 3);
  static const int defaultAimdRecoveryChunks = 4;
  static const int defaultAimdRecoveryBytes =
      2 * 1024 * 1024; // 2 MB min clean bytes per AIMD step
  static const Duration defaultHedgeDelay = Duration(milliseconds: 2800);
  static const double defaultHedgeMinBytesPerSecond =
      180 * 1024.0; // 180 KB/s (VIP)
  static const Duration defaultIdleChunkTimeout = Duration(seconds: 8);
  static const Duration defaultMaxChunkWallTimeout = Duration(seconds: 60);

  // Non-VIP high-concurrency small-chunk sprint tier (aligned with PG/TVBox):
  // beats per-connection 100-200 KB/s throttling without tripping chunk timeouts.
  static const int defaultNonVipFirstChunkSize =
      256 * 1024; // 256 KB instant first frame (generic)
  static const int defaultNonVipChunkSize =
      512 * 1024; // 512 KB (~3.4s @ 150 KB/s, generic)
  static const int defaultNonVipDesktopConcurrency =
      24; // 24 parallel workers on generic per-conn throttled hosts
  static const int defaultNonVipMobileConcurrency =
      16; // 16 parallel workers on generic mobile hosts
  // PG R0.java:2199-2207 Quark/UC non-VIP high-concurrency 64 KB micro-chunk
  // engine: harvests CDN burst buckets (`limit_rate_after`) with ~0.4s chunk
  // turnaround and 32/24 off-peak (16 evening peak 19:00-23:59) workers.
  static const int defaultQuarkNonVipFirstChunkSize = 64 * 1024; // 65536 B
  static const int defaultQuarkNonVipChunkSize = 64 * 1024; // 65536 B
  static const int defaultQuarkNonVipDesktopConcurrency =
      32; // 32 off-peak workers (PC)
  static const int defaultQuarkNonVipMobileConcurrency =
      24; // 24 off-peak workers (mobile)
  static const int defaultQuarkNonVipPeakConcurrency =
      16; // 16 evening-peak workers (19:00-23:59)
  static const int defaultQuarkNonVipDesktopMaxBufferedChunks =
      320; // 320 * 64 KB = 20 MB
  static const int defaultQuarkNonVipMobileMaxBufferedChunks =
      160; // 160 * 64 KB = 10 MB
  static const int defaultNonVipMaxBufferedChunks =
      56; // 56-chunk sliding window (generic)
  static const Duration defaultNonVipHedgeDelay = Duration(milliseconds: 3000);
  static const double defaultNonVipHedgeMinBytesPerSecond =
      45 * 1024.0; // 45 KB/s
  // Suppress HoL duplicate hedging when aggregate throughput across >=2 workers
  // sits inside an account-level UID global bucket (< 750 KB/s) and head chunk
  // is actively making progress, preventing duplicate requests from stealing
  // bandwidth from the same throttled bucket.
  static const double accountBucketHedgeSuppressBps = 750 * 1024.0;
  static const double adaptiveSlowSingleConnThresholdBps =
      500 * 1024.0; // <500 KB/s -> auto boost

  static const Set<String> _knownVideoExtensions = {
    'mkv',
    'mp4',
    'mov',
    'ts',
    'm2ts',
    'avi',
    'flv',
    'm4v',
    'webm',
  };

  static const Set<String> _knownMp4Brands = {
    'isom',
    'iso2',
    'iso3',
    'iso4',
    'iso5',
    'iso6',
    'mp41',
    'mp42',
    'avc1',
    'hev1',
    'hvc1',
    'M4V ',
    'M4A ',
    'qt  ',
    'MSNV',
    'dash',
    '3gp4',
    '3gp5',
    'f4v ',
    'dby1',
  };

  final bool _isDesktop;
  final DateTime Function() _clock;
  final bool hasCustomFirstChunkSize;
  final bool hasCustomChunkSize;
  final bool hasCustomMaxConcurrency;
  final bool hasCustomMaxBufferedChunks;
  final bool hasCustomHedgeConfig;
  final int firstChunkSize;
  final int chunkSize;
  final int maxConcurrency;
  final int multiMirrorConcurrency;
  final int nonVipConcurrency;
  final int quarkNonVipConcurrency;
  final int quarkNonVipPeakConcurrency;
  final int maxBufferedChunks;
  final int maxMemoryBytes;
  final int hotCacheMaxBytes;
  final int hlsCacheMaxBytes;
  final int hlsPrefetchCount;
  final Duration backoffCooldown;
  final int aimdRecoveryChunks;
  final int aimdRecoveryBytes;
  final Duration hedgeDelay;
  final double hedgeMinBytesPerSecond;
  final int maxRedirects;
  final int maxChunkRetries;
  final Duration connectTimeout;
  final Duration idleChunkTimeout;
  final Duration chunkTimeout;
  final int probeReadBytes;
  final DohResolver dohResolver;

  final Random _random = Random.secure();
  final Map<String, _RegisteredStream> _streams = {};
  final Map<String, _RegisteredSubtitle> _subtitles = {};

  HttpServer? _server;
  Future<HttpServer>? _startFuture;
  HttpClient? _client;
  bool _disposed = false;

  int _currentBufferedBytes = 0;
  int _peakBufferedBytes = 0;
  int _totalActiveInFlightBytes = 0;
  int _currentTotalMemoryBytes = 0;
  int _peakTotalMemoryBytes = 0;

  bool get isRunning => _server != null && !_disposed;
  int? get port => _server?.port;
  int get currentBufferedBytes => _currentBufferedBytes;
  int get peakBufferedBytes => _peakBufferedBytes;

  /// Sum of session buffers, outstanding Range reservations and both caches.
  /// A shared block counts against each budget that retains it.
  int get currentTotalMemoryBytes => _currentTotalMemoryBytes;
  int get peakTotalMemoryBytes => _peakTotalMemoryBytes;

  /// Returns true when [url] belongs to Quark or UC Cloud Drive CDN/API hosts
  /// where non-VIP original downloads enforce strict concurrency & UID caps.
  static bool isQuarkOrUcHost(String url) {
    final host = (Uri.tryParse(url.trim())?.host ?? '').toLowerCase();
    if (host.isEmpty) return false;
    return host == 'quark.cn' ||
        host.endsWith('.quark.cn') ||
        host == 'uc.cn' ||
        host.endsWith('.uc.cn') ||
        host == 'ucweb.com' ||
        host.endsWith('.ucweb.com');
  }

  /// Returns true when local time [now] falls within PG's evening peak window
  /// (`19:00–23:59`) where Quark/UC non-VIP concurrency scales down to 16.
  static bool isEveningPeakHour(DateTime now) =>
      now.hour >= 19 && now.hour <= 23;

  /// Returns true when [url] or its `Referer` header identifies a Quark or UC
  /// Cloud Drive original download stream.
  static bool isQuarkOrUcStream(
    String url, [
    Map<String, String> headers = const {},
  ]) {
    if (isQuarkOrUcHost(url)) return true;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'referer' &&
          isQuarkOrUcHost(entry.value)) {
        return true;
      }
    }
    return false;
  }

  /// Returns the PG-aligned Quark/UC non-VIP concurrency ceiling for [now]:
  /// - Off-peak: `32` (desktop) / `24` (mobile) by default ([quarkNonVipConcurrency]).
  /// - Evening peak (`19:00–23:59` local time): `16` ([quarkNonVipPeakConcurrency]).
  int effectiveQuarkNonVipConcurrency({DateTime? now}) {
    final current = now ?? _clock();
    if (isEveningPeakHour(current)) {
      return min(quarkNonVipConcurrency, quarkNonVipPeakConcurrency);
    }
    return quarkNonVipConcurrency;
  }

  /// Returns the non-VIP concurrency ceiling for [url]:
  /// - Quark/UC streams: PG `32/24` off-peak, `16` during `19:00–23:59`.
  /// - Other hosts: [nonVipConcurrency].
  int effectiveNonVipConcurrencyFor(
    String url, {
    Map<String, String> headers = const {},
    DateTime? now,
  }) => isQuarkOrUcStream(url, headers)
      ? effectiveQuarkNonVipConcurrency(now: now)
      : nonVipConcurrency;

  int get _defaultQuarkNonVipMaxBufferedChunks => _isDesktop
      ? defaultQuarkNonVipDesktopMaxBufferedChunks
      : defaultQuarkNonVipMobileMaxBufferedChunks;

  /// Returns true when [url] points to an HLS / DASH playlist (including
  /// Baidu Netdisk `/api/streaming?...&type=M3U8_*`) that should never be
  /// split into fixed byte-range segments.
  static bool isHlsPlaylistUrl(String url) {
    final uri = Uri.tryParse(url);
    final path = (uri?.path ?? url).toLowerCase();
    return path.endsWith('.m3u8') ||
        (path.contains('/api/streaming') && url.toLowerCase().contains('m3u8'));
  }

  static bool isDashManifestUrl(String url) =>
      (Uri.tryParse(url)?.path ?? url).toLowerCase().endsWith('.mpd');

  static bool isPlaylistUrl(String url) =>
      isHlsPlaylistUrl(url) || isDashManifestUrl(url);

  /// Extracts the registered stream token from a proxy URL generated by
  /// [registerStream], supporting `/s/<token>`, `/s/<token>/media.<ext>`,
  /// `/stream.mp4?token=<token>`, `/hls.m3u8?token=<token>`, and
  /// `/hls/seg?token=<token>`.
  static String? tokenFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.host != '127.0.0.1' && uri.host != 'localhost') return null;
    final segs = uri.pathSegments;
    if (segs.length == 1 &&
        (segs[0] == 'stream.mp4' || segs[0] == 'hls.m3u8')) {
      final qp = (uri.queryParameters['token'] ?? '').trim();
      return qp.isEmpty ? null : qp;
    }
    if (segs.length == 2 && segs[0] == 'hls' && segs[1] == 'seg') {
      final qp = (uri.queryParameters['token'] ?? '').trim();
      return qp.isEmpty ? null : qp;
    }
    if (segs.length >= 2 && segs.length <= 3 && segs[0] == 's') {
      final token = segs[1].trim();
      return token.isEmpty ? null : token;
    }
    return null;
  }

  /// Rewrites an HLS playlist (master or media) so every sub-playlist, TS
  /// segment, `#EXT-X-KEY` and `#EXT-X-MAP` URI is proxied through this local
  /// loopback server (`/hls.m3u8` / `/hls/seg`) with upstream Cookie/UA/Referer.
  /// Also strips obvious leading pre-roll ad blocks separated by
  /// `#EXT-X-DISCONTINUITY` when ad URL markers are detected.
  static String rewriteM3u8Playlist(
    String content,
    Uri baseUri, {
    required String token,
    required int port,
    String host = '127.0.0.1',
    String Function(String path, String url)? registerTarget,
    List<String>? outSegmentUrls,
  }) {
    final rawLines = content.replaceAll('\r\n', '\n').split('\n');
    final lines = _stripLeadingAdBlock(rawLines);
    final out = <String>[];
    var nextLineIsSubPlaylist = false;

    String buildLocalUrl(String path, String targetUrl) {
      final encoded =
          registerTarget?.call(path, targetUrl) ??
          base64Url.encode(utf8.encode(targetUrl));
      return Uri(
        scheme: 'http',
        host: host,
        port: port,
        path: path,
        queryParameters: {'token': token, 'u': encoded},
      ).toString();
    }

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        out.add(rawLine);
        continue;
      }

      if (line.startsWith('#')) {
        // Player-specific request headers must stay off the LAN playlist.
        if (registerTarget != null &&
            (line.startsWith('#EXTVLCOPT:') ||
                line.startsWith('#EXTHTTP:') ||
                line.startsWith('#KODIPROP:'))) {
          continue;
        }
        if (line.startsWith('#EXT-X-STREAM-INF')) {
          nextLineIsSubPlaylist = true;
          out.add(rawLine);
          continue;
        }
        final isMediaPlaylistAttr = line.startsWith('#EXT-X-MEDIA:');
        if ((registerTarget != null && line.contains('URI="')) ||
            line.startsWith('#EXT-X-KEY:') ||
            line.startsWith('#EXT-X-MAP:') ||
            isMediaPlaylistAttr) {
          final rewrittenTag = line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (
            m,
          ) {
            final resolved = baseUri.resolve(m.group(1)!.trim());
            if (resolved.scheme != 'http' && resolved.scheme != 'https') {
              return m.group(0)!;
            }
            final abs = resolved.toString();
            final route = isMediaPlaylistAttr || isHlsPlaylistUrl(abs)
                ? '/hls.m3u8'
                : '/hls/seg';
            return 'URI="${buildLocalUrl(route, abs)}"';
          });
          out.add(rewrittenTag);
          continue;
        }
        out.add(rawLine);
        continue;
      }

      final absUrl = baseUri.resolve(line).toString();
      final isSub = nextLineIsSubPlaylist || isHlsPlaylistUrl(absUrl);
      final route = isSub ? '/hls.m3u8' : '/hls/seg';
      if (!isSub && outSegmentUrls != null) {
        outSegmentUrls.add(absUrl);
      }
      nextLineIsSubPlaylist = false;
      out.add(buildLocalUrl(route, absUrl));
    }

    return out.join('\n');
  }

  static List<String> _stripLeadingAdBlock(List<String> lines) {
    final discIdx = lines.indexWhere((l) => l.trim() == '#EXT-X-DISCONTINUITY');
    if (discIdx < 0) return lines;

    final preUrls = <String>[];
    final postUrls = <String>[];
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      if (i < discIdx) {
        preUrls.add(t.toLowerCase());
      } else if (i > discIdx) {
        postUrls.add(t.toLowerCase());
      }
    }
    if (preUrls.isEmpty || postUrls.isEmpty) return lines;

    bool looksLikeAd(String u) =>
        u.contains('/ad/') ||
        u.contains('/ads/') ||
        u.contains('vod-ad') ||
        u.contains('guanggao') ||
        u.contains('pre_ad') ||
        u.contains('commercial');

    if (preUrls.every(looksLikeAd) && !postUrls.any(looksLikeAd)) {
      final kept = <String>[];
      var skipping = false;
      for (var i = 0; i < lines.length; i++) {
        final t = lines[i].trim();
        if (i < discIdx) {
          if (t.isEmpty) continue;
          if (t.startsWith('#EXTINF') ||
              t.startsWith('#EXT-X-BYTERANGE') ||
              !t.startsWith('#')) {
            skipping = true;
            continue;
          }
          if (skipping) continue;
          // HLS derives implicit IVs from the original segment sequence.
          const sequenceTag = '#EXT-X-MEDIA-SEQUENCE:';
          if (t.startsWith(sequenceTag)) {
            final sequence = int.tryParse(
              t.substring(sequenceTag.length),
              radix: 10,
            );
            if (sequence != null && sequence >= 0) {
              kept.add('$sequenceTag${sequence + preUrls.length}');
              continue;
            }
          }
          kept.add(lines[i]);
        } else if (i == discIdx) {
          continue;
        } else {
          kept.add(lines[i]);
        }
      }
      return kept;
    }
    return lines;
  }

  /// Builds an Apple `AVURLAsset`-friendly `.mp4` route on the running loopback
  /// proxy server (`/stream.mp4?token=<token>`).
  String? buildMp4StreamUrl(String? token) {
    final server = _server;
    if (server == null || token == null || token.isEmpty) return null;
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/stream.mp4',
      queryParameters: {'token': token},
    ).toString();
  }

  // The detector searches up to 4096 bytes for the first TS sync byte.
  static const _tsProbeBytes = 4096 + 188 * 5;

  static ({Uint8List bytes, int strippedBytes}) stripCamouflageTsSegment(
    Uint8List bytes,
  ) {
    final detected = detectCamouflageHeader(
      bytes.length > _tsProbeBytes
          ? Uint8List.sublistView(bytes, 0, _tsProbeBytes)
          : bytes,
    );
    final offset = detected.headerOffset;
    final fifthSync = offset + 188 * 4;
    if (offset <= 0 ||
        detected.contentType != 'video/mp2t' ||
        bytes.length < fifthSync ||
        (bytes.length > fifthSync && bytes[fifthSync] != 0x47)) {
      return (bytes: bytes, strippedBytes: 0);
    }
    return (bytes: Uint8List.sublistView(bytes, offset), strippedBytes: offset);
  }

  /// Detects whether [bytes] already starts with a valid video container or has
  /// a cloud-drive anti-censorship camouflage prefix (such as an 8-byte PNG
  /// header `\x89PNG\r\n\x1a\n` or small fake image) before the real MKV/MP4/
  /// FLV/AVI/TS stream.
  static DetectedMediaContainer detectCamouflageHeader(Uint8List bytes) {
    if (bytes.length < 12) {
      return const DetectedMediaContainer(headerOffset: 0, contentType: null);
    }

    // 1. If byte 0 already matches a valid video container, never strip anything.
    final directType = _matchDirectVideoMagicAtZero(bytes);
    if (directType != null) {
      return DetectedMediaContainer(headerOffset: 0, contentType: directType);
    }

    // 2. Scan for a strict double-verified container header inside the prefix.
    final limit = bytes.length - 12;
    for (var i = 1; i <= limit; i++) {
      // Matroska / WebM EBML header (`1A 45 DF A3`) + DocType (`matroska` / `webm`)
      if (bytes[i] == 0x1A &&
          bytes[i + 1] == 0x45 &&
          bytes[i + 2] == 0xDF &&
          bytes[i + 3] == 0xA3) {
        final docType = _matchEbmlDocType(bytes, i);
        if (docType != null) {
          return DetectedMediaContainer(headerOffset: i, contentType: docType);
        }
      }

      // MP4 / MOV ISO BMFF `ftyp` box: `[4B size][ftyp][4B major_brand]`
      if (i + 12 <= bytes.length &&
          bytes[i + 4] == 0x66 && // f
          bytes[i + 5] == 0x74 && // t
          bytes[i + 6] == 0x79 && // y
          bytes[i + 7] == 0x70) {
        // p
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        if (boxSize >= 16 && boxSize <= 256 && boxSize % 4 == 0) {
          final brand = String.fromCharCodes(bytes.sublist(i + 8, i + 12));
          if (_knownMp4Brands.contains(brand)) {
            return DetectedMediaContainer(
              headerOffset: i,
              contentType: 'video/mp4',
            );
          }
        }
      }

      // FLV (`FLV\x01`, valid type flags, 9-byte header length)
      if (i + 9 <= bytes.length &&
          bytes[i] == 0x46 &&
          bytes[i + 1] == 0x4C &&
          bytes[i + 2] == 0x56 &&
          bytes[i + 3] == 0x01 &&
          (bytes[i + 4] & 0xFA) == 0 &&
          bytes[i + 5] == 0 &&
          bytes[i + 6] == 0 &&
          bytes[i + 7] == 0 &&
          bytes[i + 8] == 9) {
        return DetectedMediaContainer(
          headerOffset: i,
          contentType: 'video/x-flv',
        );
      }

      // AVI (`RIFF....AVI `)
      if (i + 12 <= bytes.length &&
          bytes[i] == 0x52 &&
          bytes[i + 1] == 0x49 &&
          bytes[i + 2] == 0x46 &&
          bytes[i + 3] == 0x46 &&
          bytes[i + 8] == 0x41 &&
          bytes[i + 9] == 0x56 &&
          bytes[i + 10] == 0x49 &&
          bytes[i + 11] == 0x20) {
        return DetectedMediaContainer(
          headerOffset: i,
          contentType: 'video/x-msvideo',
        );
      }
    }

    // MPEG-TS: 4 consecutive 188-byte sync packets (`0x47`)
    if (bytes.length >= 188 * 4) {
      final tsLimit = min(bytes.length - 188 * 4, 4096);
      for (var i = 1; i <= tsLimit; i++) {
        if (bytes[i] == 0x47 &&
            bytes[i + 188] == 0x47 &&
            bytes[i + 376] == 0x47 &&
            bytes[i + 564] == 0x47) {
          return DetectedMediaContainer(
            headerOffset: i,
            contentType: 'video/mp2t',
          );
        }
      }
    }

    return const DetectedMediaContainer(headerOffset: 0, contentType: null);
  }

  static String? _matchDirectVideoMagicAtZero(Uint8List b) {
    // Matroska / WebM
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
      return _matchEbmlDocType(b, 0) ?? 'video/x-matroska';
    }
    // MP4 / MOV (`ftyp`)
    if (b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70) {
      final size = (b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3];
      if ((size >= 8 && size <= 4096) || size == 1) {
        return 'video/mp4';
      }
    }
    // FLV
    if (b[0] == 0x46 && b[1] == 0x4C && b[2] == 0x56 && b[3] == 0x01) {
      return 'video/x-flv';
    }
    // AVI (`RIFF....AVI `)
    if (b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x41 &&
        b[9] == 0x56 &&
        b[10] == 0x49 &&
        b[11] == 0x20) {
      return 'video/x-msvideo';
    }
    // MPEG-PS (`00 00 01 BA`)
    if (b[0] == 0x00 && b[1] == 0x00 && b[2] == 0x01 && b[3] == 0xBA) {
      return 'video/mpeg';
    }
    // Ogg (`OggS`)
    if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) {
      return 'video/ogg';
    }
    // ASF / WMV
    if (b[0] == 0x30 &&
        b[1] == 0x26 &&
        b[2] == 0xB2 &&
        b[3] == 0x75 &&
        b[4] == 0x8E &&
        b[5] == 0x66 &&
        b[6] == 0xCF &&
        b[7] == 0x11) {
      return 'video/x-ms-asf';
    }
    // MPEG-TS (188-byte) or M2TS (192-byte)
    if (b.length >= 377 && b[0] == 0x47 && b[188] == 0x47 && b[376] == 0x47) {
      return 'video/mp2t';
    }
    if (b.length >= 389 && b[4] == 0x47 && b[196] == 0x47 && b[388] == 0x47) {
      return 'video/mp2t';
    }
    return null;
  }

  /// Scans an MP4 / MOV (`dvcC` / `dvvC` / `dvh1` / `dvhe`) or Matroska
  /// (`BlockAddIDExtraData` `0x41 0xED`) header chunk for Dolby Vision
  /// configuration records (`dv_version_major == 1 && dv_version_minor == 0`)
  /// and returns the detected Dolby Vision profile (e.g. `5`, `7`, `8`).
  static int? detectDoviProfileFromBytes(Uint8List bytes) {
    final result = _scanDovi(bytes);
    return result.profile ?? result.hint;
  }

  // A dvh1/dvhe sample entry is only a hint. A later dvcC/dvvC can identify P8.
  static ({int? profile, int? hint}) _scanDovi(Uint8List bytes) {
    int? codecEntryFallback;

    // 1. Scan ISO BMFF `dvcC` / `dvvC` boxes and `dvh1` / `dvhe` sample entries.
    final boxLimit = bytes.length - 8;
    for (var i = 0; i <= boxLimit; i++) {
      final b4 = bytes[i + 4];
      final b5 = bytes[i + 5];
      final b6 = bytes[i + 6];
      final b7 = bytes[i + 7];

      // `dvcC` (0x64 76 63 43) or `dvvC` (0x64 76 76 43)
      if (b4 == 0x64 &&
          b5 == 0x76 &&
          (b6 == 0x63 || b6 == 0x76) &&
          b7 == 0x43) {
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        final payload = i + 8;
        if (boxSize >= 12 &&
            boxSize <= 64 &&
            payload + 4 <= bytes.length &&
            bytes[payload] == 1 &&
            bytes[payload + 1] == 0) {
          final profile = (bytes[payload + 2] >> 1) & 0x7F;
          if (profile >= 4 && profile <= 20) {
            return (profile: profile, hint: null);
          }
        }
      }

      // `dvh1` (0x64 76 68 31) or `dvhe` (0x64 76 68 65) sample entry fallback
      if (codecEntryFallback == null &&
          b4 == 0x64 &&
          b5 == 0x76 &&
          b6 == 0x68 &&
          (b7 == 0x31 || b7 == 0x65)) {
        final boxSize =
            (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        if (boxSize >= 86 && boxSize <= 2048) {
          codecEntryFallback = 5;
        }
      }

      // 2. Matroska BlockAddIDExtraData (`0x41 0xED`) holding DOVIDecoderConfigurationRecord
      if (bytes[i] == 0x41 && bytes[i + 1] == 0xED) {
        final vint = bytes[i + 2];
        if (vint >= 0x85 &&
            vint <= 0xa4 &&
            bytes[i + 3] == 1 &&
            bytes[i + 4] == 0) {
          final profile = bytes[i + 5] >> 1;
          if (profile >= 4 && profile <= 20) {
            return (profile: profile, hint: null);
          }
        }
      }
    }

    return (profile: null, hint: codecEntryFallback);
  }

  /// Identifies normalized container family (`'mp4'` or `'mkv'`) from the
  /// first 16 net stream bytes (after stripping any camouflage prefix).
  static String? detectContainerFromNetBytes(Uint8List netBytes) {
    if (netBytes.length >= 8 &&
        netBytes[4] == 0x66 && // f
        netBytes[5] == 0x74 && // t
        netBytes[6] == 0x79 && // y
        netBytes[7] == 0x70) {
      // p
      return 'mp4';
    }
    if (netBytes.length >= 4 &&
        netBytes[0] == 0x1A &&
        netBytes[1] == 0x45 &&
        netBytes[2] == 0xDF &&
        netBytes[3] == 0xA3) {
      return 'mkv';
    }
    return null;
  }

  static String? _matchEbmlDocType(Uint8List bytes, int start) {
    final scanEnd = min(bytes.length, start + 80);
    if (scanEnd - start < 12) return null;
    final snippet = String.fromCharCodes(
      bytes
          .sublist(start + 4, scanEnd)
          .map((c) => (c >= 32 && c < 127) ? c : 0),
    ).toLowerCase();
    if (snippet.contains('matroska')) return 'video/x-matroska';
    if (snippet.contains('webm')) return 'video/webm';
    return null;
  }

  static bool _isErrorContentType(String? contentType) {
    if (contentType == null || contentType.trim().isEmpty) return false;
    final lower = contentType.split(';').first.trim().toLowerCase();
    return lower.startsWith('text/') ||
        lower == 'application/json' ||
        lower == 'application/problem+json' ||
        lower == 'application/xml' ||
        lower == 'application/xhtml+xml';
  }

  static String _pickSafeMediaFileName(String upstreamUrl, String? fileName) {
    String? extFrom(String? raw) {
      if (raw == null || raw.trim().isEmpty) return null;
      final clean = raw.split('?').first.split('#').first.trim();
      final dot = clean.lastIndexOf('.');
      if (dot < 0 || dot == clean.length - 1) return null;
      final ext = clean.substring(dot + 1).toLowerCase();
      return _knownVideoExtensions.contains(ext) ? ext : null;
    }

    if (isDashManifestUrl(upstreamUrl) ||
        (fileName ?? '').toLowerCase().split('?').first.endsWith('.mpd')) {
      return 'manifest.mpd';
    }
    final ext = extFrom(fileName) ?? extFrom(Uri.tryParse(upstreamUrl)?.path);
    return ext != null ? 'media.$ext' : 'media.mkv';
  }

  /// Lazily binds the loopback HTTP server on `127.0.0.1:0`.
  Future<HttpServer> ensureStarted() {
    if (_disposed) {
      throw StateError('LocalStreamProxy has already been disposed.');
    }
    final existing = _server;
    if (existing != null) return Future.value(existing);
    return _startFuture ??= _startServer();
  }

  void _ensureHttpClient() {
    if (_client != null) return;
    final maxNeededConn = max(
      max(maxConcurrency, multiMirrorConcurrency),
      max(nonVipConcurrency, quarkNonVipConcurrency),
    );
    final client = HttpClient()
      ..autoUncompress = false
      ..maxConnectionsPerHost = max(maxNeededConn * 2, 64)
      ..connectionTimeout = connectTimeout
      ..idleTimeout = const Duration(seconds: 30);
    dohResolver.configureDirectHttpClient(client, directAll: true);
    _client = client;
  }

  Future<HttpServer> _startServer() async {
    _ensureHttpClient();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(
      (request) {
        unawaited(_handleRequest(request));
      },
      onError: (_) {
        // Ignore transient local socket errors.
      },
    );
    return server;
  }

  static bool _requiresHlsRewrite(
    String upstreamUrl,
    Map<String, String> headers,
  ) =>
      headers.isNotEmpty ||
      upstreamUrl.toLowerCase().contains('/api/streaming') ||
      DohResolver.isDomesticCloudDriveHost(
        Uri.tryParse(upstreamUrl)?.host ?? '',
      );

  /// Registers an upstream direct media URL (plus optional [mirrorUrls] CDN
  /// alternates for multi-mirror striped concurrency) or HLS playlist and its
  /// required HTTP headers.
  ///
  /// When [isVip] is `false`, activates the non-VIP high-concurrency small-chunk
  /// sprint tier (`256 KB` first chunk + `512 KB` pieces + `24`/`16` parallel
  /// workers + `45 KB/s` stall-only hedge threshold) to overcome per-connection
  /// `100–200 KB/s` free-tier throttling.
  Future<Uri> registerStream({
    required String upstreamUrl,
    required Map<String, String> headers,
    String? fileName,
    List<String> mirrorUrls = const [],
    bool? isVip,
  }) async {
    final server = await ensureStarted();
    final token = _registerStream(upstreamUrl, headers, mirrorUrls, isVip);
    if (isHlsPlaylistUrl(upstreamUrl) &&
        _requiresHlsRewrite(upstreamUrl, headers)) {
      return Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: server.port,
        path: '/hls.m3u8',
        queryParameters: {'token': token},
      );
    }
    final mediaFile = _pickSafeMediaFileName(upstreamUrl, fileName);
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/s/$token/$mediaFile',
    );
  }

  String _registerStream(
    String upstreamUrl,
    Map<String, String> headers,
    List<String> mirrorUrls,
    bool? isVip,
  ) {
    final token = _generateToken();
    final uniqueMirrors = <String>[];
    final seen = <String>{};
    void addMirror(String raw) {
      final t = raw.trim();
      if (t.isNotEmpty && seen.add(t)) uniqueMirrors.add(t);
    }

    addMirror(upstreamUrl);
    for (final m in mirrorUrls) {
      addMirror(m);
    }

    final lowerPrimary = upstreamUrl.toLowerCase();
    final isBaiduPcs =
        lowerPrimary.contains('baidupcs.com') ||
        lowerPrimary.contains('pcs.baidu.com');
    final isMultiMirror = uniqueMirrors.length > 1;
    final startNonVipBoost = isVip == false && !isPlaylistUrl(upstreamUrl);
    final isQuarkOrUc = isQuarkOrUcStream(upstreamUrl, headers);

    // Strip redundant `Origin` header on Quark/UC CDN requests to stay aligned
    // with PG / OpenList clean headers (`User-Agent` + `Referer` + `Cookie`).
    final effectiveHeaders = isQuarkOrUc
        ? <String, String>{
            for (final e in headers.entries)
              if (e.key.toLowerCase() != 'origin') e.key: e.value,
          }
        : headers;

    final baseCap = (isMultiMirror || isBaiduPcs)
        ? max(maxConcurrency, multiMirrorConcurrency)
        : maxConcurrency;
    final quarkNonVipCap = effectiveQuarkNonVipConcurrency();
    final nonVipSafeCap = isQuarkOrUc
        ? (isMultiMirror ? max(baseCap, quarkNonVipCap) : quarkNonVipCap)
        : max(baseCap, nonVipConcurrency);
    final targetCap = startNonVipBoost ? nonVipSafeCap : baseCap;

    final nonVipFirstChunk = isQuarkOrUc
        ? defaultQuarkNonVipFirstChunkSize
        : defaultNonVipFirstChunkSize;
    final nonVipPieceChunk = isQuarkOrUc
        ? defaultQuarkNonVipChunkSize
        : defaultNonVipChunkSize;
    final nonVipWindowChunks = isQuarkOrUc
        ? max(maxBufferedChunks, _defaultQuarkNonVipMaxBufferedChunks)
        : max(maxBufferedChunks, defaultNonVipMaxBufferedChunks);

    final streamFirstChunk = (startNonVipBoost && !hasCustomFirstChunkSize)
        ? nonVipFirstChunk
        : firstChunkSize;
    final streamChunkSize = (startNonVipBoost && !hasCustomChunkSize)
        ? nonVipPieceChunk
        : chunkSize;
    final streamWindowChunks = (startNonVipBoost && !hasCustomMaxBufferedChunks)
        ? nonVipWindowChunks
        : maxBufferedChunks;
    final streamHedgeDelay = (startNonVipBoost && !hasCustomHedgeConfig)
        ? defaultNonVipHedgeDelay
        : hedgeDelay;
    final streamHedgeMinBps = (startNonVipBoost && !hasCustomHedgeConfig)
        ? defaultNonVipHedgeMinBytesPerSecond
        : hedgeMinBytesPerSecond;

    _streams[token] = _RegisteredStream(
      onCacheChanged: _recomputeMemoryStats,
      token: token,
      upstreamUrl: upstreamUrl,
      mirrorUrls: uniqueMirrors,
      initialHeaders: effectiveHeaders,
      streamConcurrencyCap: targetCap,
      nonVipTargetConcurrency: nonVipSafeCap,
      nonVipFirstChunkSize: nonVipFirstChunk,
      nonVipChunkSize: nonVipPieceChunk,
      nonVipMaxBufferedChunks: nonVipWindowChunks,
      isVipAccount: isVip,
      isNonVipBoost: startNonVipBoost,
      effectiveFirstChunkSize: streamFirstChunk,
      effectiveChunkSize: streamChunkSize,
      effectiveMaxBufferedChunks: streamWindowChunks,
      effectiveHedgeDelay: streamHedgeDelay,
      effectiveHedgeMinBps: streamHedgeMinBps,
      hotCacheMaxBytes: hotCacheMaxBytes,
      hlsCacheMaxBytes: hlsCacheMaxBytes,
      backoffCooldown: backoffCooldown,
      aimdRecoveryChunks: aimdRecoveryChunks,
      aimdRecoveryBytes: aimdRecoveryBytes,
      clock: _clock,
    );
    return token;
  }

  _LanRelay? _lanRelay;
  int _relayGeneration = 0;
  bool get isLanRelayRunning => _lanRelay != null;
  int? get lanRelayPort => _lanRelay?.server.port;

  Future<({Uri url, String castToken, int port, String host})> startLanRelay({
    required String lanHost,
    String? existingStreamToken,
    String? upstreamUrl,
    Map<String, String> headers = const {},
    String? fileName,
    List<String> mirrorUrls = const [],
    bool? isVip,
  }) async {
    final stopped = stopLanRelay();
    final generation = _relayGeneration;
    await stopped;
    if (_disposed) throw StateError('LocalStreamProxy disposed');
    if (InternetAddress.tryParse(lanHost)?.type != InternetAddressType.IPv4) {
      throw const FormatException('局域网中转需要 IPv4 地址');
    }
    _ensureHttpClient();
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    if (_disposed || generation != _relayGeneration) {
      await server.close(force: true);
      throw const HttpException('中转已取消');
    }
    final existing = _streams[existingStreamToken];
    final ownsStream = existing == null || existing.disposed;
    if (ownsStream && (upstreamUrl == null || upstreamUrl.isEmpty)) {
      await server.close(force: true);
      throw ArgumentError('需要可用的视频源');
    }
    final entry = ownsStream
        ? _streams[_registerStream(upstreamUrl!, headers, mirrorUrls, isVip)]!
        : existing;
    final token = _generateToken();
    final relay = _LanRelay(server, lanHost, token, entry, ownsStream);
    _lanRelay = relay;
    server.listen((request) => _handleRequest(request, relay: relay));
    final hls = isHlsPlaylistUrl(entry.upstreamUrl);
    final url = Uri(
      scheme: 'http',
      host: lanHost,
      port: server.port,
      path: hls
          ? '/hls.m3u8'
          : '/s/$token/${_pickSafeMediaFileName(entry.upstreamUrl, fileName)}',
      queryParameters: hls ? {'token': token} : null,
    );
    return (url: url, castToken: token, port: server.port, host: lanHost);
  }

  Future<void> stopLanRelay() async {
    _relayGeneration++;
    final relay = _lanRelay;
    _lanRelay = null;
    if (relay == null) return;
    final closing = relay.server.close(force: true);
    if (relay.ownsStream) await unregister(relay.entry.token);
    await closing;
  }

  static const int _maxSubtitleBytes = 20 * 1024 * 1024;

  static const Set<String> _crossOriginSafeRedirectHeaders = {
    'user-agent',
    'accept',
    'accept-language',
    'referer',
  };

  static bool _isSameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;

  static Map<String, String> _sanitizeSubtitleHeaders(
    String upstreamUrl,
    Map<String, String> headers,
  ) {
    final isQuarkOrUc = isQuarkOrUcStream(upstreamUrl, headers);
    return isQuarkOrUc
        ? <String, String>{
            for (final e in headers.entries)
              if (e.key.toLowerCase() != 'origin') e.key: e.value,
          }
        : Map<String, String>.from(headers);
  }

  static String _pickSafeSubtitleFileName(
    String upstreamUrl,
    String? fileName,
  ) {
    final candidates = <String>[
      if (fileName != null && fileName.trim().isNotEmpty) fileName.trim(),
      ...?Uri.tryParse(upstreamUrl)?.pathSegments.reversed.take(1),
    ];
    for (final raw in candidates) {
      final match = RegExp(
        r'\.(srt|ass|ssa|vtt|sup|idx|sub|lrc)$',
        caseSensitive: false,
      ).firstMatch(raw.trim());
      if (match != null) {
        final ext = match.group(1)!.toLowerCase();
        final base = raw
            .substring(0, raw.length - ext.length - 1)
            .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_')
            .replaceAll(RegExp(r'_+'), '_')
            .replaceAll(RegExp(r'^_+|_+$'), '');
        final safeBase = base.isEmpty ? 'subtitle' : base;
        return '$safeBase.$ext';
      }
    }
    return 'subtitle.srt';
  }

  /// Registers an authenticated external subtitle behind
  /// `http://127.0.0.1:<port>/sub/<token>/<safeFileName>` so `libmpv` `sub-add`
  /// works reliably with Cloud Drive Cookie/Referer/UA headers, DoH bypass,
  /// UTF-16/GBK -> UTF-8 normalization, and binary `.sup`/VobSub passthrough.
  ///
  /// For VobSub `.idx` tracks, pass [companionSubUrl] (and optional
  /// [companionSubHeaders]) so `mpv`'s sibling request for `<base>.sub` under
  /// the same `/sub/<token>/` directory resolves directly to the paired `.sub`
  /// binary stream.
  Future<Uri> registerSubtitle({
    required String upstreamUrl,
    Map<String, String> headers = const {},
    String? fileName,
    String? companionSubUrl,
    Map<String, String> companionSubHeaders = const {},
  }) async {
    final server = await ensureStarted();
    final token = _generateToken();
    final safeName = _pickSafeSubtitleFileName(upstreamUrl, fileName);
    final effectiveHeaders = _sanitizeSubtitleHeaders(upstreamUrl, headers);

    final companions = <String, _RegisteredSubtitle>{};
    final trimmedCompanionUrl = companionSubUrl?.trim() ?? '';
    if (safeName.toLowerCase().endsWith('.idx') &&
        trimmedCompanionUrl.isNotEmpty) {
      final companionFileName =
          '${safeName.substring(0, safeName.length - 4)}.sub';
      companions[companionFileName.toLowerCase()] = _RegisteredSubtitle(
        url: trimmedCompanionUrl,
        headers: _sanitizeSubtitleHeaders(
          trimmedCompanionUrl,
          companionSubHeaders,
        ),
        fileName: companionFileName,
        forceBinary: true,
      );
    }

    _subtitles[token] = _RegisteredSubtitle(
      url: upstreamUrl,
      headers: effectiveHeaders,
      fileName: safeName,
      companions: companions,
    );
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/sub/$token/$safeName',
    );
  }

  static String? subtitleTokenFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.host != '127.0.0.1' && uri.host != 'localhost')) {
      return null;
    }
    final parts = uri.pathSegments;
    return parts.length == 3 && parts.first == 'sub' ? parts[1] : null;
  }

  Future<void> unregisterSubtitle(String? token) async {
    if (token == null || token.isEmpty) return;
    _subtitles.remove(token);
  }

  /// Ensures the loopback server is listening and wraps an upstream image URL
  /// behind `/img` so `CachedNetworkImage` transparently benefits from
  /// [dohResolver] Fake-IP/WAF bypass and custom Referer headers.
  Future<String> registerImageUrl(String upstreamUrl, {String? referer}) async {
    final server = await ensureStarted();
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/img',
      queryParameters: {
        'url': upstreamUrl,
        if (referer != null && referer.trim().isNotEmpty) 'ref': referer.trim(),
      },
    ).toString();
  }

  /// Triggers upstream header/container probe for [token] (if not yet probed)
  /// and returns the resulting [ProxyStreamStats].
  Future<ProxyStreamStats> probeStream(String? token) async {
    if (token == null || token.isEmpty) return ProxyStreamStats.empty;
    final entry = _streams[token];
    if (entry == null || entry.disposed) return ProxyStreamStats.empty;
    try {
      await _probeUpstream(entry);
    } catch (_) {
      // Return best-effort stats if upstream probe fails transiently.
    }
    return getStats(token);
  }

  /// Returns live throughput and buffer stats for [token].
  ProxyStreamStats getStats(String? token) {
    if (token == null || token.isEmpty) return ProxyStreamStats.empty;
    final entry = _streams[token];
    if (entry == null) return ProxyStreamStats.empty;
    var buffered = 0;
    for (final s in entry.sessions) {
      buffered += s.cachedBytes;
    }
    return ProxyStreamStats(
      bytesPerSecond: entry.speedMeter.bytesPerSecond(),
      activeWorkers: entry.totalInFlight,
      bufferedBytes: buffered,
      totalBytes: entry.meta?.virtualContentLength ?? 0,
      effectiveConcurrency: entry.effectiveConcurrency,
      maxConcurrency: entry.streamConcurrencyCap,
      chunkSize: entry.effectiveChunkSize,
      maxBufferedChunks: entry.effectiveMaxBufferedChunks,
      hotCacheBytes: entry.hotCacheBytes,
      hotCacheHits: entry.hotCacheHits,
      hlsCacheBytes: entry.hlsCacheBytes,
      hlsCacheHits: entry.hlsCacheHits,
      isNonVipBoost: entry.isNonVipBoost,
      hedgeCount: entry.hedgeCount,
      strippedPrefixBytes: entry.meta?.headerOffset ?? 0,
      doviScanBytes: entry.dovi.scanned,
      doviProfile: entry.doviProfile ?? entry.meta?.doviProfile,
      container: entry.container ?? entry.meta?.container,
    );
  }

  /// Unregisters [token], immediately aborting all in-flight upstream requests
  /// and releasing buffered chunk memory.
  Future<void> unregister(String? token) async {
    if (token == null || token.isEmpty) return;
    final entry = _streams.remove(token);
    if (entry == null) return;
    entry.dispose();
    _recomputeMemoryStats();
  }

  /// Convenience wrapper accepting a full proxy URL returned by [registerStream].
  Future<void> unregisterByUrl(String? proxyUrl) async {
    if (proxyUrl == null || proxyUrl.isEmpty) return;
    await unregister(tokenFromUrl(proxyUrl));
  }

  /// Shuts down all registered streams, upstream sockets, and the loopback server.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stopLanRelay();
    final entries = _streams.values.toList();
    _streams.clear();
    _subtitles.clear();
    for (final entry in entries) {
      entry.dispose();
    }
    _recomputeMemoryStats();

    final client = _client;
    _client = null;
    client?.close(force: true);

    final server = _server;
    _server = null;
    _startFuture = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {
        // Ignore shutdown races.
      }
    }
  }

  void _recomputeMemoryStats() {
    var buffered = 0;
    var inFlight = 0;
    var cached = 0;
    for (final entry in _streams.values) {
      cached += entry.hotCacheBytes + entry.hlsCacheBytes;
      for (final session in entry.sessions) {
        buffered += session.cachedBytes;
        inFlight += session._inFlightBytes;
      }
    }
    _currentBufferedBytes = buffered;
    _peakBufferedBytes = max(_peakBufferedBytes, buffered);
    _totalActiveInFlightBytes = inFlight;
    _currentTotalMemoryBytes = buffered + inFlight + cached;
    _peakTotalMemoryBytes = max(
      _peakTotalMemoryBytes,
      _currentTotalMemoryBytes,
    );
  }

  int _reclaimStaleBufferedBytes(
    _RegisteredStream entry, {
    required _RangeSession newestSession,
    required int neededBytes,
  }) {
    var reclaimed = 0;
    for (final other in entry.sessions) {
      if (identical(other, newestSession) ||
          !other.isOpenEndedStream ||
          other.isCancelled) {
        continue;
      }
      reclaimed += other.reclaimFutureBufferedBytes(neededBytes - reclaimed);
      if (reclaimed >= neededBytes) break;
    }
    return reclaimed;
  }

  // ---------------------------------------------------------------------------
  // Request Routing
  // ---------------------------------------------------------------------------

  Future<void> _handleRequest(HttpRequest request, {_LanRelay? relay}) async {
    final response = request.response;
    response.bufferOutput = false;

    try {
      final segments = request.uri.pathSegments;
      if (relay != null) {
        if (relay != _lanRelay || !relay.allows(request.uri)) {
          response.statusCode = HttpStatus.forbidden;
          await response.close();
          return;
        }
        response.headers.set('transferMode.dlna.org', 'Streaming');
      }
      if (segments.length == 3 && segments[0] == 'sub') {
        await _handleSubtitleRequest(request, segments[1], segments[2]);
        return;
      }
      if (segments.length == 1 && segments[0] == 'img') {
        await _handleImagePassthrough(request);
        return;
      }

      if (segments.length == 1 && segments[0] == 'hls.m3u8') {
        final token = (request.uri.queryParameters['token'] ?? '').trim();
        final entry = relay?.entry ?? _streams[token];
        if (entry == null || entry.disposed) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        final encodedTarget = (request.uri.queryParameters['u'] ?? '').trim();
        final targetUrl = encodedTarget.isNotEmpty
            ? (relay == null
                  ? _decodeBase64Url(encodedTarget)
                  : relay.targets[('/hls.m3u8', encodedTarget)])
            : entry.upstreamUrl;
        if (targetUrl == null) {
          response.statusCode = HttpStatus.badRequest;
          await response.close();
          return;
        }
        await _serveHlsPlaylist(request, entry, targetUrl, relay);
        return;
      }

      if (segments.length == 2 &&
          segments[0] == 'hls' &&
          segments[1] == 'seg') {
        final token = (request.uri.queryParameters['token'] ?? '').trim();
        final entry = relay?.entry ?? _streams[token];
        final encodedSeg = (request.uri.queryParameters['u'] ?? '').trim();
        final segUrl = relay == null
            ? _decodeBase64Url(encodedSeg)
            : relay.targets[('/hls/seg', encodedSeg)];
        if (entry == null || entry.disposed) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        if (segUrl == null) {
          response.statusCode = HttpStatus.badRequest;
          await response.close();
          return;
        }
        await _serveHlsSegment(request, entry, segUrl);
        return;
      }

      String? token;
      if (segments.length == 1 && segments[0] == 'stream.mp4') {
        token = (request.uri.queryParameters['token'] ?? '').trim();
      } else if (segments.length >= 2 &&
          segments.length <= 3 &&
          segments[0] == 's') {
        token = segments[1];
      }

      if (token == null || token.isEmpty) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final entry = relay?.entry ?? _streams[token];
      if (entry == null || entry.disposed) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final method = request.method.toUpperCase();
      if (method != 'GET' && method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        await response.close();
        return;
      }

      final _UpstreamMeta meta;
      try {
        meta = await _probeUpstream(entry);
      } on Exception {
        response.statusCode = entry.disposed
            ? HttpStatus.serviceUnavailable
            : HttpStatus.badGateway;
        await response.close();
        return;
      }
      if (entry.disposed) {
        response.statusCode = HttpStatus.serviceUnavailable;
        await response.close();
        return;
      }

      if (meta.probeErrorStatus != null) {
        response.statusCode = meta.probeErrorStatus!;
        await response.close();
        return;
      }

      if (method == 'HEAD') {
        response.statusCode = HttpStatus.ok;
        response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);
        if (meta.supportsRange) {
          response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        }
        if (meta.virtualContentLength != null &&
            meta.virtualContentLength! >= 0) {
          response.headers.set(
            HttpHeaders.contentLengthHeader,
            meta.virtualContentLength!.toString(),
          );
        }
        await response.close();
        return;
      }

      // Non-rangeable upstreams or playlists: never send into binary Range engine.
      final lowerContentType = meta.contentType.toLowerCase();
      final isDash =
          lowerContentType.contains('dash+xml') ||
          isDashManifestUrl(entry.upstreamUrl);
      if (isDash) {
        await _serveDashManifest(request, entry);
        return;
      }
      if (lowerContentType.contains('mpegurl') ||
          isHlsPlaylistUrl(entry.upstreamUrl)) {
        await _serveHlsPlaylist(request, entry, entry.upstreamUrl, relay);
        return;
      }
      if (!meta.supportsRange ||
          meta.virtualContentLength == null ||
          meta.virtualContentLength! <= 0) {
        await _servePassthrough(request, entry);
        return;
      }

      await _serveAcceleratedRange(request, entry, meta);
    } catch (_) {
      try {
        await response.close();
      } catch (_) {
        // Client already disconnected.
      }
    }
  }

  Future<({Uint8List bytes, String contentType})> _fetchSubtitlePayload(
    _RegisteredSubtitle entry,
  ) {
    final cachedBytes = entry.bytes;
    final cachedCt = entry.contentType;
    if (cachedBytes != null && cachedCt != null) {
      return Future.value((bytes: cachedBytes, contentType: cachedCt));
    }
    return entry.fetchFuture ??= _doFetchSubtitlePayload(entry)
        .then((result) {
          entry.bytes = result.bytes;
          entry.contentType = result.contentType;
          entry.fetchFuture = null;
          return result;
        })
        .catchError((Object err) {
          entry.fetchFuture = null;
          throw err;
        });
  }

  Future<({Uint8List bytes, String contentType})> _doFetchSubtitlePayload(
    _RegisteredSubtitle entry,
  ) async {
    final client = _client;
    if (client == null || _disposed) {
      throw const _NonRetryableUpstreamException(HttpStatus.serviceUnavailable);
    }

    final initialUri = Uri.parse(entry.url);
    var uri = initialUri;
    var crossedOrigin = false;
    HttpClientResponse? upstream;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (hop > 0 && !_isSameOrigin(initialUri, uri)) {
        crossedOrigin = true;
      }
      final req = await client.getUrl(uri);
      req.followRedirects = false;
      entry.headers.forEach((key, value) {
        if (!crossedOrigin ||
            _crossOriginSafeRedirectHeaders.contains(key.toLowerCase())) {
          req.headers.set(key, value);
        }
      });
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final res = await req.close().timeout(chunkTimeout);
      if (!_isRedirectStatus(res.statusCode)) {
        upstream = res;
        break;
      }
      final location = res.headers.value(HttpHeaders.locationHeader);
      await res.drain<void>();
      if (location == null || location.trim().isEmpty || hop == maxRedirects) {
        throw const _NonRetryableUpstreamException(HttpStatus.badGateway);
      }
      uri = uri.resolve(location.trim());
    }

    if (upstream == null) {
      throw const _NonRetryableUpstreamException(HttpStatus.badGateway);
    }
    if (upstream.statusCode < 200 || upstream.statusCode >= 300) {
      await upstream.drain<void>();
      throw const _NonRetryableUpstreamException(HttpStatus.badGateway);
    }
    if (upstream.contentLength > _maxSubtitleBytes) {
      await upstream.drain<void>();
      throw const _NonRetryableUpstreamException(
        HttpStatus.requestEntityTooLarge,
      );
    }

    final builder = BytesBuilder(copy: false);
    await for (final chunk in upstream.timeout(chunkTimeout)) {
      if (builder.length + chunk.length > _maxSubtitleBytes) {
        throw const _NonRetryableUpstreamException(
          HttpStatus.requestEntityTooLarge,
        );
      }
      builder.add(chunk);
    }

    var rawBytes = builder.takeBytes();
    final contentEncoding =
        (upstream.headers.value(HttpHeaders.contentEncodingHeader) ?? '')
            .toLowerCase();
    if (contentEncoding.contains('gzip') && rawBytes.isNotEmpty) {
      final decoded = gzip.decode(rawBytes);
      if (decoded.length > _maxSubtitleBytes) {
        throw const _NonRetryableUpstreamException(
          HttpStatus.requestEntityTooLarge,
        );
      }
      rawBytes = Uint8List.fromList(decoded);
    }

    if (entry.forceBinary) {
      if (SubtitleSupport.looksLikeHtmlOrJsonErrorPayload(rawBytes)) {
        throw const _NonRetryableUpstreamException(HttpStatus.badGateway);
      }
      return (bytes: rawBytes, contentType: 'application/octet-stream');
    }

    final normalized = SubtitleSupport.normalizeExternalSubtitlePayload(
      fileName: entry.fileName,
      bytes: rawBytes,
    );
    if (!normalized.isBinary &&
        SubtitleSupport.looksLikeHtmlOrJsonErrorPayload(normalized.bytes)) {
      throw const _NonRetryableUpstreamException(HttpStatus.badGateway);
    }
    return (bytes: normalized.bytes, contentType: normalized.contentType);
  }

  Future<void> _handleSubtitleRequest(
    HttpRequest request,
    String token,
    String requestedFileName,
  ) async {
    final response = request.response;
    final rootEntry = _subtitles[token];
    if (rootEntry == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final normalizedRequested = requestedFileName.trim().toLowerCase();
    final _RegisteredSubtitle? entry;
    if (normalizedRequested == rootEntry.fileName.toLowerCase()) {
      entry = rootEntry;
    } else {
      entry = rootEntry.companions[normalizedRequested];
    }
    if (entry == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final method = request.method.toUpperCase();
    if (method != 'GET' && method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close();
      return;
    }

    final ({Uint8List bytes, String contentType}) payload;
    try {
      payload = await _fetchSubtitlePayload(entry);
    } on _NonRetryableUpstreamException catch (e) {
      response.statusCode = e.statusCode;
      await response.close();
      return;
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
      await response.close();
      return;
    }

    final bytes = payload.bytes;
    response.headers.set(HttpHeaders.contentTypeHeader, payload.contentType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    final rawRange = request.headers.value(HttpHeaders.rangeHeader);
    if (rawRange != null && rawRange.trim().isNotEmpty && bytes.isNotEmpty) {
      final parsed = _parseByteRange(rawRange, bytes.length);
      if (parsed == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${bytes.length}',
        );
        await response.close();
        return;
      }
      final length = parsed.end - parsed.start + 1;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes ${parsed.start}-${parsed.end}/${bytes.length}',
      );
      response.headers.contentLength = length;
      if (method == 'GET') {
        response.add(
          Uint8List.sublistView(bytes, parsed.start, parsed.end + 1),
        );
      }
      await response.close();
      return;
    }

    response.statusCode = HttpStatus.ok;
    response.headers.contentLength = bytes.length;
    if (method == 'GET' && bytes.isNotEmpty) {
      response.add(bytes);
    }
    await response.close();
  }

  // ---------------------------------------------------------------------------
  // Upstream Probe (Range: bytes=0-65535) + Camouflage Prefix Detection
  // ---------------------------------------------------------------------------

  Future<_UpstreamMeta> _probeUpstream(_RegisteredStream entry) {
    final cached = entry.meta;
    if (cached != null) return Future.value(cached);
    return entry.probeFuture ??= _doProbeUpstream(entry)
        .then((meta) {
          // Only cache successful metadata; transient upstream errors should re-probe.
          if (meta.probeErrorStatus == null) {
            entry.meta = meta;
          }
          entry.probeFuture = null;
          return meta;
        })
        .catchError((Object err) {
          entry.probeFuture = null;
          throw err;
        });
  }

  Future<_UpstreamMeta> _doProbeUpstream(_RegisteredStream entry) async {
    if (isDashManifestUrl(entry.upstreamUrl)) {
      return const _UpstreamMeta(
        supportsRange: false,
        upstreamContentLength: null,
        headerOffset: 0,
        contentType: 'application/dash+xml',
      );
    }
    if (isHlsPlaylistUrl(entry.upstreamUrl)) {
      return const _UpstreamMeta(
        supportsRange: false,
        upstreamContentLength: null,
        headerOffset: 0,
        contentType: 'application/vnd.apple.mpegurl',
      );
    }

    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    entry.probeCancelToken = cancelToken;
    entry.probeRequests = activeReqs;

    try {
      final probeEnd = max(0, probeReadBytes - 1);
      final mirrorsToTry = entry.mirrors.isNotEmpty
          ? entry.mirrors
          : [_MirrorState(entry.upstreamUrl)];
      _UpstreamMeta? lastFailure;
      Object? lastError;

      for (var mIdx = 0; mIdx < mirrorsToTry.length; mIdx++) {
        final mirror = mirrorsToTry[mIdx];
        if (cancelToken.isCancelled || entry.disposed) {
          throw const _CancelledException();
        }
        try {
          final opened = await _openUpstreamWithRedirects(
            entry,
            extraHeaders: {'Range': 'bytes=0-$probeEnd'},
            cancelToken: cancelToken,
            activeRequests: activeReqs,
            targetUrlOverride: mirror.url,
          );
          final res = opened.response;
          final rawCt =
              res.headers.value(HttpHeaders.contentTypeHeader)?.trim() ??
              'application/octet-stream';
          final lowerCt = rawCt.toLowerCase();

          if (lowerCt.contains('dash+xml') ||
              isDashManifestUrl(opened.finalUri.toString())) {
            _abortSilently(opened.request, res);
            return _UpstreamMeta(
              supportsRange: false,
              upstreamContentLength: null,
              headerOffset: 0,
              contentType: lowerCt.contains('dash+xml')
                  ? rawCt
                  : 'application/dash+xml',
            );
          }
          if (lowerCt.contains('mpegurl') ||
              isHlsPlaylistUrl(opened.finalUri.toString())) {
            _abortSilently(opened.request, res);
            return _UpstreamMeta(
              supportsRange: false,
              upstreamContentLength: null,
              headerOffset: 0,
              contentType: rawCt,
            );
          }

          // Reject text/html / application/json risk-control or error payloads cleanly.
          if (_isErrorContentType(rawCt)) {
            _abortSilently(opened.request, res);
            mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
            lastFailure = _UpstreamMeta(
              supportsRange: false,
              upstreamContentLength: null,
              headerOffset: 0,
              contentType: rawCt,
              probeErrorStatus: res.statusCode >= 400
                  ? res.statusCode
                  : HttpStatus.badGateway,
            );
            continue;
          }

          if (res.statusCode == HttpStatus.partialContent) {
            final contentRange = res.headers.value(
              HttpHeaders.contentRangeHeader,
            );
            final total = _parseContentRangeTotal(contentRange);
            final Uint8List sampleBytes;
            try {
              if (total != null && _parseContentRangeStart(contentRange) != 0) {
                throw const HttpException('Probe did not start at byte zero');
              }
              sampleBytes = await _readUpTo(
                res,
                probeReadBytes,
                cancelToken: cancelToken,
              );
              if (sampleBytes.isEmpty) {
                throw const HttpException('Empty probe response');
              }
            } catch (_) {
              _abortSilently(opened.request, res);
              rethrow;
            } finally {
              activeReqs.remove(opened.request);
            }

            if (total != null && total > 0) {
              if (opened.finalUri.toString() != entry.upstreamUrl) {
                entry.resolvedUrl = opened.finalUri;
              }
              if (opened.finalUri.toString() != mirror.url) {
                mirror.resolvedUrl = opened.finalUri;
              }

              final detected = detectCamouflageHeader(sampleBytes);
              final safeOffset =
                  (detected.headerOffset > 0 &&
                      total > detected.headerOffset + 1024)
                  ? detected.headerOffset
                  : 0;
              var effectiveCt =
                  detected.contentType ??
                  (rawCt.toLowerCase().startsWith('image/')
                      ? 'application/octet-stream'
                      : rawCt);

              final netView = Uint8List.sublistView(sampleBytes, safeOffset);
              entry.headCache = netView;
              final container = detectContainerFromNetBytes(netView);
              if (container == 'mp4') {
                effectiveCt = 'video/mp4';
              } else if (container == 'mkv' &&
                  effectiveCt == 'application/octet-stream') {
                effectiveCt = 'video/x-matroska';
              }
              if (container != null) {
                entry.container ??= container;
              }

              entry.dovi.inspect(0, netView, total - safeOffset, container);
              final detectedDovi = entry.dovi.profile;
              entry.doviProfile ??= detectedDovi;

              return _UpstreamMeta(
                supportsRange: true,
                upstreamContentLength: total,
                headerOffset: safeOffset,
                contentType: effectiveCt,
                doviProfile: detectedDovi,
                container: container,
              );
            }

            return _UpstreamMeta(
              supportsRange: false,
              upstreamContentLength: null,
              headerOffset: 0,
              contentType: rawCt,
            );
          }

          if (res.statusCode == HttpStatus.ok) {
            final total = res.contentLength >= 0 ? res.contentLength : null;
            _abortSilently(opened.request, res);
            return _UpstreamMeta(
              supportsRange: false,
              upstreamContentLength: total,
              headerOffset: 0,
              contentType: rawCt,
            );
          }

          final status = res.statusCode;
          _abortSilently(opened.request, res);
          mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
          lastFailure = _UpstreamMeta(
            supportsRange: false,
            upstreamContentLength: null,
            headerOffset: 0,
            contentType: rawCt,
            probeErrorStatus: status,
          );
        } catch (err) {
          if (err is _CancelledException) rethrow;
          mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
          lastError = err;
        }
      }

      if (lastFailure != null) return lastFailure;
      if (lastError != null) throw lastError;
      return const _UpstreamMeta(
        supportsRange: false,
        upstreamContentLength: null,
        headerOffset: 0,
        contentType: 'application/octet-stream',
        probeErrorStatus: HttpStatus.badGateway,
      );
    } finally {
      entry.probeCancelToken = null;
      entry.probeRequests = null;
    }
  }

  Future<_OpenedUpstream> _openUpstreamWithRedirects(
    _RegisteredStream entry, {
    required Map<String, String> extraHeaders,
    required _CancellationToken cancelToken,
    required Set<HttpClientRequest> activeRequests,
    bool preferResolvedUrl = false,
    String? targetUrlOverride,
  }) async {
    final client = _client;
    if (client == null ||
        _disposed ||
        entry.disposed ||
        cancelToken.isCancelled) {
      throw const _CancelledException();
    }

    var currentUri = (targetUrlOverride != null && targetUrlOverride.isNotEmpty)
        ? Uri.parse(targetUrlOverride)
        : ((preferResolvedUrl && entry.resolvedUrl != null)
              ? entry.resolvedUrl!
              : Uri.parse(entry.upstreamUrl));

    for (var hop = 0; hop <= maxRedirects; hop++) {
      if (cancelToken.isCancelled || entry.disposed) {
        throw const _CancelledException();
      }

      final req = await client.getUrl(currentUri);
      req.followRedirects = false;
      activeRequests.add(req);

      if (cancelToken.isCancelled || entry.disposed) {
        activeRequests.remove(req);
        try {
          req.abort();
        } catch (_) {}
        throw const _CancelledException();
      }

      final headers = entry.buildUpstreamHeaders(extraHeaders);
      headers.forEach((key, value) {
        req.headers.set(key, value);
      });
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

      HttpClientResponse res;
      try {
        res = await req.close().timeout(chunkTimeout);
      } catch (e) {
        req.abort();
        activeRequests.remove(req);
        rethrow;
      }

      entry.absorbSetCookies(res.headers[HttpHeaders.setCookieHeader]);

      if (cancelToken.isCancelled || entry.disposed) {
        activeRequests.remove(req);
        _abortSilently(req, res);
        throw const _CancelledException();
      }

      if (_isRedirectStatus(res.statusCode)) {
        final location = res.headers.value(HttpHeaders.locationHeader);
        activeRequests.remove(req);
        _abortSilently(req, res);
        if (location == null ||
            location.trim().isEmpty ||
            hop == maxRedirects) {
          throw HttpException(
            'Redirect limit reached or missing Location ($currentUri)',
          );
        }
        currentUri = currentUri.resolve(location.trim());
        continue;
      }

      return _OpenedUpstream(request: req, response: res, finalUri: currentUri);
    }

    throw const HttpException('Too many upstream redirects');
  }

  // ---------------------------------------------------------------------------
  // HLS Playlist Rewriting & Passthrough Mode (Non-Range / TS Segments)
  // ---------------------------------------------------------------------------

  static String? _decodeBase64Url(String encoded) {
    try {
      final norm = base64Url.normalize(encoded);
      final decoded = utf8.decode(base64Url.decode(norm)).trim();
      final uri = Uri.tryParse(decoded);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        return null;
      }
      return decoded;
    } catch (_) {
      return null;
    }
  }

  Future<void> _serveDashManifest(
    HttpRequest request,
    _RegisteredStream entry,
  ) async {
    final response = request.response;
    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    void cancelAll() {
      if (cancelToken.isCancelled) return;
      cancelToken.cancel();
      for (final req in activeReqs.toList()) {
        _abortSilently(req, null);
      }
      activeReqs.clear();
    }

    entry.passthroughCancels.add(cancelAll);
    unawaited(
      response.done
          .catchError((Object error) {
            debugPrint(
              '[LocalStreamProxy] DASH client disconnected: ${error.runtimeType}',
            );
          })
          .whenComplete(cancelAll),
    );

    try {
      final opened = await _openUpstreamWithRedirects(
        entry,
        targetUrlOverride: entry.upstreamUrl,
        extraHeaders: const {},
        cancelToken: cancelToken,
        activeRequests: activeReqs,
      );
      final upstream = opened.response;
      if (upstream.statusCode >= 400) {
        _abortSilently(opened.request, upstream);
        response.statusCode = upstream.statusCode;
      } else {
        final bytes = await _readUpTo(
          upstream,
          2 * 1024 * 1024,
          cancelToken: cancelToken,
        );
        final lower = utf8.decode(bytes, allowMalformed: true).toLowerCase();
        if (!lower.contains('<mpd') &&
            (lower.contains('<html') ||
                lower.contains('{"') ||
                _isErrorContentType(
                  upstream.headers.value(HttpHeaders.contentTypeHeader),
                ))) {
          response.statusCode = HttpStatus.badGateway;
        } else {
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/dash+xml; charset=utf-8',
          );
          response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
          response.contentLength = bytes.length;
          response.add(bytes);
        }
      }
    } on Exception catch (error) {
      if (!cancelToken.isCancelled) {
        debugPrint(
          '[LocalStreamProxy] DASH upstream failed: ${error.runtimeType}',
        );
        response.statusCode = HttpStatus.badGateway;
      }
    } finally {
      entry.passthroughCancels.remove(cancelAll);
      cancelAll();
      await response.close();
    }
  }

  Future<void> _serveHlsPlaylist(
    HttpRequest request,
    _RegisteredStream entry,
    String targetUrl,
    _LanRelay? relay,
  ) async {
    final response = request.response;
    final server = relay?.server ?? _server;
    if (server == null) {
      response.statusCode = HttpStatus.serviceUnavailable;
      await response.close();
      return;
    }

    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    void cancelAll() {
      if (cancelToken.isCancelled) return;
      cancelToken.cancel();
      for (final req in activeReqs.toList()) {
        try {
          req.abort();
        } catch (_) {}
      }
      activeReqs.clear();
    }

    entry.passthroughCancels.add(cancelAll);
    unawaited(response.done.catchError((_) {}).whenComplete(cancelAll));

    try {
      final opened = await _openUpstreamWithRedirects(
        entry,
        targetUrlOverride: targetUrl,
        extraHeaders: const {},
        cancelToken: cancelToken,
        activeRequests: activeReqs,
      );
      final upRes = opened.response;
      if (upRes.statusCode >= 400) {
        _abortSilently(opened.request, upRes);
        response.statusCode = upRes.statusCode;
        await response.close();
        return;
      }

      if (request.method.toUpperCase() == 'HEAD') {
        _abortSilently(opened.request, upRes);
        response.statusCode = HttpStatus.ok;
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl',
        );
        response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        await response.close();
        return;
      }

      final bytes = await _readUpTo(upRes, 2 * 1024 * 1024);
      final body = utf8.decode(bytes, allowMalformed: true);
      if (!body.contains('#EXTM3U')) {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
        return;
      }

      final parsedSegUrls = <String>[];
      final outputText = relay != null || entry.needsHlsRewrite
          ? rewriteM3u8Playlist(
              body,
              opened.finalUri,
              token: relay?.token ?? entry.token,
              host: relay?.host ?? '127.0.0.1',
              registerTarget: relay?.beginPlaylist(targetUrl),
              port: server.port,
              outSegmentUrls: parsedSegUrls,
            )
          : body;
      if (parsedSegUrls.isNotEmpty) {
        entry.updateHlsSegments(parsedSegUrls);
      }
      final outBytes = utf8.encode(outputText);
      response.statusCode = HttpStatus.ok;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl; charset=utf-8',
      );
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        outBytes.length.toString(),
      );
      response.add(outBytes);
      await response.flush();
      await response.close();
    } catch (_) {
      cancelAll();
      try {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
      } catch (_) {}
    } finally {
      entry.passthroughCancels.remove(cancelAll);
      cancelAll();
    }
  }

  /// Serves an HLS TS/fMP4 segment with memory LRU caching and 4-way
  /// asynchronous look-ahead prefetching (`N+1..N+4`) so cloud-transcoded
  /// streams (Quark/UC `v2/play` and Baidu `M3U8_AUTO_1080`) stay stutter-free.
  Future<void> _serveHlsSegment(
    HttpRequest request,
    _RegisteredStream entry,
    String segUrl,
  ) async {
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final isPlainGet =
        request.method.toUpperCase() == 'GET' &&
        (rangeHeader == null || rangeHeader.trim().isEmpty);

    // Proactively prefetch the next `hlsPrefetchCount` (default 4) TS segments
    // in parallel immediately whenever the player touches segment N.
    if (hlsPrefetchCount > 0 && entry.hlsCacheMaxBytes > 0) {
      _scheduleHlsLookahead(entry, segUrl);
    }

    if (!isPlainGet || entry.hlsCacheMaxBytes <= 0) {
      await _servePassthrough(
        request,
        entry,
        targetUrlOverride: segUrl,
        stripCamouflageTs: isPlainGet,
      );
      return;
    }

    final response = request.response;
    final cached = entry.getCachedHlsSegment(segUrl);
    if (cached != null) {
      response.statusCode = HttpStatus.ok;
      response.headers.set(HttpHeaders.contentTypeHeader, cached.contentType);
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        cached.bytes.length.toString(),
      );
      response.add(cached.bytes);
      await response.flush();
      await response.close();
      return;
    }

    final inflight = entry.hlsInFlight[segUrl];
    if (inflight != null) {
      try {
        final fetched = await inflight;
        if (fetched != null && !entry.disposed) {
          entry.hlsCacheHits++;
          response.statusCode = HttpStatus.ok;
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            fetched.contentType,
          );
          response.headers.set(
            HttpHeaders.contentLengthHeader,
            fetched.bytes.length.toString(),
          );
          response.add(fetched.bytes);
          await response.flush();
          await response.close();
          return;
        }
      } catch (_) {
        // Fall through to direct passthrough.
      }
    }

    await _servePassthrough(
      request,
      entry,
      targetUrlOverride: segUrl,
      stripCamouflageTs: true,
    );
  }

  void _scheduleHlsLookahead(_RegisteredStream entry, String currentSegUrl) {
    if (entry.disposed ||
        hlsPrefetchCount <= 0 ||
        entry.hlsCacheMaxBytes <= 0) {
      return;
    }
    final idx = entry.hlsSegmentIndex[currentSegUrl];
    if (idx == null) return;
    final maxIdx = min(entry.hlsSegmentUrls.length - 1, idx + hlsPrefetchCount);
    for (var nextIdx = idx + 1; nextIdx <= maxIdx; nextIdx++) {
      final nextUrl = entry.hlsSegmentUrls[nextIdx];
      if (entry.hasCachedHlsSegment(nextUrl) ||
          entry.hlsInFlight.containsKey(nextUrl)) {
        continue;
      }
      if (entry.hlsInFlight.length >= max(hlsPrefetchCount, 4)) break;
      final fut = _prefetchHlsSegment(entry, nextUrl);
      entry.hlsInFlight[nextUrl] = fut;
      unawaited(
        fut.whenComplete(() {
          if (identical(entry.hlsInFlight[nextUrl], fut)) {
            entry.hlsInFlight.remove(nextUrl);
          }
        }),
      );
    }
  }

  Future<_CachedHlsSegment?> _prefetchHlsSegment(
    _RegisteredStream entry,
    String segUrl,
  ) async {
    if (entry.disposed) return null;
    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    Completer<void>? activeDone;
    void cancelAll() {
      if (cancelToken.isCancelled) return;
      cancelToken.cancel();
      final pendingDone = activeDone;
      if (pendingDone != null && !pendingDone.isCompleted) {
        pendingDone.completeError(const _CancelledException());
      }
      for (final req in activeReqs.toList()) {
        try {
          req.abort();
        } catch (_) {}
      }
      activeReqs.clear();
    }

    entry.passthroughCancels.add(cancelAll);
    entry.totalInFlight++;
    StreamSubscription<List<int>>? sub;
    Timer? idleTimer;
    try {
      final opened = await _openUpstreamWithRedirects(
        entry,
        targetUrlOverride: segUrl,
        extraHeaders: const {},
        cancelToken: cancelToken,
        activeRequests: activeReqs,
      );
      final res = opened.response;
      if (res.statusCode < 200 || res.statusCode >= 300) {
        _abortSilently(opened.request, res);
        return null;
      }
      final maxSegBytes = min(8 * 1024 * 1024, entry.hlsCacheMaxBytes);
      if (res.contentLength > maxSegBytes) {
        _abortSilently(opened.request, res);
        return null;
      }

      final ct = res.headers.value(HttpHeaders.contentTypeHeader)?.trim();
      final builder = BytesBuilder(copy: false);
      var streamEndedNormally = false;
      final done = Completer<void>();
      activeDone = done;
      if (cancelToken.isCancelled || entry.disposed) {
        _abortSilently(opened.request, res);
        return null;
      }

      void resetIdle() {
        idleTimer?.cancel();
        idleTimer = Timer(idleChunkTimeout, () {
          if (!done.isCompleted) {
            done.completeError(
              TimeoutException(
                'HLS segment idle stall > ${idleChunkTimeout.inSeconds}s',
              ),
            );
          }
        });
      }

      resetIdle();
      sub = res.listen(
        (piece) {
          if (cancelToken.isCancelled || entry.disposed) {
            if (!done.isCompleted) {
              done.completeError(const _CancelledException());
            }
            return;
          }
          if (piece.isEmpty) return;
          resetIdle();
          entry.speedMeter.record(piece.length);
          if (builder.length + piece.length > maxSegBytes) {
            if (!done.isCompleted) {
              done.completeError(const _CancelledException());
            }
            return;
          }
          builder.add(piece);
        },
        onDone: () {
          streamEndedNormally = true;
          if (!done.isCompleted) done.complete();
        },
        onError: (Object err) {
          if (!done.isCompleted) done.completeError(err);
        },
        cancelOnError: true,
      );

      await done.future.timeout(chunkTimeout);
      idleTimer?.cancel();
      if (!streamEndedNormally) {
        await sub.cancel();
      }
      if (cancelToken.isCancelled || entry.disposed) return null;
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) return null;
      final segment = stripCamouflageTsSegment(bytes);
      final seg = _CachedHlsSegment(
        bytes: segment.bytes,
        contentType: segment.strippedBytes > 0 || ct == null || ct.isEmpty
            ? 'video/mp2t'
            : ct,
      );
      entry.putCachedHlsSegment(segUrl, seg);
      return seg;
    } catch (_) {
      idleTimer?.cancel();
      if (sub != null) {
        unawaited(sub.cancel());
      }
      return null;
    } finally {
      idleTimer?.cancel();
      entry.passthroughCancels.remove(cancelAll);
      cancelAll();
      if (entry.totalInFlight > 0) entry.totalInFlight--;
    }
  }

  Future<void> _servePassthrough(
    HttpRequest request,
    _RegisteredStream entry, {
    String? targetUrlOverride,
    bool stripCamouflageTs = false,
  }) async {
    final response = request.response;
    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    StreamSubscription<List<int>>? sub;

    void cancelAll() {
      if (cancelToken.isCancelled) return;
      cancelToken.cancel();
      sub?.cancel();
      for (final req in activeReqs.toList()) {
        try {
          req.abort();
        } catch (_) {}
      }
      activeReqs.clear();
    }

    entry.passthroughCancels.add(cancelAll);
    unawaited(response.done.catchError((_) {}).whenComplete(cancelAll));

    try {
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final opened = await _openUpstreamWithRedirects(
        entry,
        targetUrlOverride: targetUrlOverride,
        extraHeaders: {
          if (rangeHeader != null && rangeHeader.trim().isNotEmpty)
            'Range': rangeHeader.trim(),
        },
        cancelToken: cancelToken,
        activeRequests: activeReqs,
      );
      final upRes = opened.response;
      response.statusCode = upRes.statusCode;

      final ct = upRes.headers.value(HttpHeaders.contentTypeHeader);
      if (ct != null && ct.isNotEmpty) {
        response.headers.set(HttpHeaders.contentTypeHeader, ct);
      }
      final cr = upRes.headers.value(HttpHeaders.contentRangeHeader);
      if (cr != null && cr.isNotEmpty) {
        response.headers.set(HttpHeaders.contentRangeHeader, cr);
      }
      final ar = upRes.headers.value(HttpHeaders.acceptRangesHeader);
      if (ar != null && ar.isNotEmpty) {
        response.headers.set(HttpHeaders.acceptRangesHeader, ar);
      }
      if (upRes.contentLength >= 0) {
        response.headers.set(
          HttpHeaders.contentLengthHeader,
          upRes.contentLength.toString(),
        );
      }

      final prefix = stripCamouflageTs && upRes.statusCode == HttpStatus.ok
          ? Uint8List(_tsProbeBytes)
          : null;
      var filled = 0;

      void writePrefix(Uint8List bytes) {
        final segment = stripCamouflageTsSegment(bytes);
        if (segment.strippedBytes > 0) {
          response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
          if (upRes.contentLength >= segment.strippedBytes) {
            response.contentLength =
                upRes.contentLength - segment.strippedBytes;
          }
        }
        response.add(segment.bytes);
      }

      final done = Completer<void>();
      sub = upRes.listen(
        (chunk) {
          if (cancelToken.isCancelled) return;
          entry.speedMeter.record(chunk.length);
          try {
            if (prefix == null || filled == prefix.length) {
              response.add(chunk);
              return;
            }
            final take = min(prefix.length - filled, chunk.length);
            prefix.setRange(filled, filled + take, chunk);
            filled += take;
            if (filled < prefix.length) return;
            writePrefix(prefix);
            if (take < chunk.length) {
              response.add(
                chunk is Uint8List
                    ? Uint8List.sublistView(chunk, take)
                    : chunk.sublist(take),
              );
            }
          } catch (_) {
            cancelAll();
            if (!done.isCompleted) done.complete();
          }
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        onError: (Object err) {
          if (!done.isCompleted) done.completeError(err);
        },
        cancelOnError: true,
      );
      await done.future;
      if (prefix != null && filled > 0 && filled < prefix.length) {
        writePrefix(Uint8List.sublistView(prefix, 0, filled));
      }
      await response.flush();
      await response.close();
    } catch (_) {
      cancelAll();
      try {
        await response.close();
      } catch (_) {}
    } finally {
      entry.passthroughCancels.remove(cancelAll);
      cancelAll();
    }
  }

  // ---------------------------------------------------------------------------
  // Accelerated Multi-Connection Sliding-Window Range Streaming
  // ---------------------------------------------------------------------------

  Future<void> _serveAcceleratedRange(
    HttpRequest request,
    _RegisteredStream entry,
    _UpstreamMeta meta,
  ) async {
    final response = request.response;
    final virtualTotal = meta.virtualContentLength!;
    final rawRange = request.headers.value(HttpHeaders.rangeHeader);

    int reqStart = 0;
    int reqEnd = virtualTotal - 1;
    var isPartial = false;

    if (rawRange != null && rawRange.trim().isNotEmpty) {
      final parsed = _parseByteRange(rawRange, virtualTotal);
      if (parsed == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$virtualTotal',
        );
        await response.close();
        return;
      }
      reqStart = parsed.start;
      reqEnd = parsed.end;
      isPartial = true;
    }

    final requestedBytes = reqEnd - reqStart + 1;

    // Fast path: serve tiny header probes directly from `headCache` in <1ms.
    final headCache = entry.headCache;
    if (headCache != null && reqEnd < headCache.length) {
      response.statusCode = isPartial
          ? HttpStatus.partialContent
          : HttpStatus.ok;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        requestedBytes.toString(),
      );
      if (isPartial) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $reqStart-$reqEnd/$virtualTotal',
        );
      }
      response.add(Uint8List.sublistView(headCache, reqStart, reqEnd + 1));
      await response.flush();
      await response.close();
      return;
    }

    // Fast path 2: serve exact/sub-range hits directly from cross-session shared
    // hot block cache in <1ms (critical for macOS AVPlayer short Range fetches &
    // mpv small seeks) and trigger asynchronous look-ahead prefetching.
    final upstreamReqStart = reqStart + meta.headerOffset;
    final upstreamReqEnd = reqEnd + meta.headerOffset;
    final hotHit = entry.tryReadHotRange(upstreamReqStart, upstreamReqEnd);
    if (hotHit != null) {
      response.statusCode = isPartial
          ? HttpStatus.partialContent
          : HttpStatus.ok;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        requestedBytes.toString(),
      );
      if (isPartial) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $reqStart-$reqEnd/$virtualTotal',
        );
      }
      response.add(hotHit);
      await response.flush();
      await response.close();
      if (isPartial &&
          !rawRange!.trim().endsWith('-') &&
          reqEnd + 1 < virtualTotal &&
          requestedBytes >= 64 * 1024) {
        _scheduleHotLookahead(
          entry,
          nextUpstreamStart: upstreamReqEnd + 1,
          upstreamTotal:
              meta.upstreamContentLength ?? (virtualTotal + meta.headerOffset),
        );
      }
      return;
    }

    // Keep bounded-Range classification (and hot lookahead prefetching for
    // AVPlayer 512 KB–2 MB slices) anchored to the proxy's base `chunkSize * 2`
    // so non-VIP 64 KB micro-chunks never shrink the threshold to 128 KB.
    final boundedRangeCeiling = max(
      entry.effectiveChunkSize * 2,
      chunkSize * 2,
    );
    final isOpenEndedStream =
        rawRange == null ||
        rawRange.trim().endsWith('-') ||
        requestedBytes > boundedRangeCeiling;

    // EOF tail probes are independent of playback seeks, including on small files.
    if (isOpenEndedStream) {
      final eofProbeCeiling = max(chunkSize * 2, 256 * 1024);
      final isEofProbe = reqStart > 0 && requestedBytes <= eofProbeCeiling;
      final proximity = max(4 * 1024 * 1024, chunkSize * 2);
      if (!isEofProbe) {
        for (final old in entry.sessions.toList()) {
          final oldBytes = old.reqEnd - old.reqStart + 1;
          final oldIsEofProbe = old.reqStart > 0 && oldBytes <= eofProbeCeiling;
          if (old.isOpenEndedStream &&
              !old.isCancelled &&
              !oldIsEofProbe &&
              (old.reqStart == reqStart ||
                  (old.reqStart - reqStart).abs() <= proximity)) {
            old.cancel(_RangeEnd.supersededBySeek);
          }
        }
      }
      final openEnded = entry.sessions
          .where((session) => session.isOpenEndedStream && !session.isCancelled)
          .toList();
      while (openEnded.length >= 2) {
        openEnded.removeAt(0).cancel(_RangeEnd.supersededBySeek);
      }
    }

    final session = _RangeSession(
      proxy: this,
      entry: entry,
      reqStart: reqStart,
      reqEnd: reqEnd,
      headerOffset: meta.headerOffset,
      isOpenEndedStream: isOpenEndedStream,
    );
    entry.sessions.add(session);

    // Cancel upstream workers immediately if the client socket drops.
    unawaited(response.done.catchError((_) {}).whenComplete(session.cancel));

    var headersCommitted = false;
    var sent = false;
    try {
      // Wait for chunk 0 to succeed and pass validation BEFORE committing
      // HTTP 200/206 headers, so upstream failures never send a 0-byte 200 OK.
      await session.ensureFirstChunkReady();
      if (session.isCancelled) {
        response.statusCode = HttpStatus.serviceUnavailable;
        return;
      }

      response.statusCode = isPartial
          ? HttpStatus.partialContent
          : HttpStatus.ok;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        requestedBytes.toString(),
      );
      if (isPartial) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $reqStart-$reqEnd/$virtualTotal',
        );
      }
      headersCommitted = true;

      await session.pipeTo(response);
      sent = !session.isCancelled;
    } catch (err) {
      if (!headersCommitted) {
        response.statusCode = (err is _NonRetryableUpstreamException)
            ? err.statusCode
            : HttpStatus.badGateway;
      }
    } finally {
      session.cancel();
      entry.sessions.remove(session);
      _recomputeMemoryStats();
      entry.notifySessionsToPump();
      try {
        await response.close();
      } on IOException {
        // A truncated committed response or a disconnected player.
        sent = false;
      }
      // For sequential short Range consumers (e.g. Apple AVPlayer fetching 512KB–2MB
      // slices), proactively warm the next 2 chunks into the shared hot cache so
      // subsequent short Range requests hit memory in <1ms.
      if (sent &&
          !entry.disposed &&
          !isOpenEndedStream &&
          requestedBytes >= 64 * 1024 &&
          reqEnd + 1 < virtualTotal) {
        _scheduleHotLookahead(
          entry,
          nextUpstreamStart: reqEnd + 1 + meta.headerOffset,
          upstreamTotal:
              meta.upstreamContentLength ?? (virtualTotal + meta.headerOffset),
        );
      }
    }
  }

  void _scheduleHotLookahead(
    _RegisteredStream entry, {
    required int nextUpstreamStart,
    required int upstreamTotal,
  }) {
    if (entry.disposed ||
        entry.hotCacheMaxBytes <= 0 ||
        hotCacheMaxBytes <= 0) {
      return;
    }
    final firstMissing = entry.firstUncoveredOffset(
      nextUpstreamStart,
      upstreamTotal - 1,
    );
    if (firstMissing == null || firstMissing >= upstreamTotal) return;
    final prefetchPieceSize = entry.isNonVipBoost
        ? entry.effectiveChunkSize
        : min(chunkSize, max(256 * 1024, entry.hotCacheMaxBytes ~/ 4));
    final maxLookaheadPieces = entry.isNonVipBoost
        ? max(2, min(8, (512 * 1024) ~/ max(1, prefetchPieceSize)))
        : 2;
    var cursor = firstMissing;
    for (var i = 0; i < maxLookaheadPieces; i++) {
      final uncovered = entry.firstUncoveredOffset(cursor, upstreamTotal - 1);
      if (uncovered == null || uncovered >= upstreamTotal) break;
      final end = min(uncovered + prefetchPieceSize - 1, upstreamTotal - 1);
      cursor = end + 1;
      if (entry.prefetchStarts.contains(uncovered)) continue;
      if (entry.totalInFlight >= entry.effectiveConcurrency) break;
      entry.prefetchStarts.add(uncovered);
      entry.totalInFlight++;
      unawaited(_runHotPrefetchPiece(entry, uncovered, end));
    }
  }

  Future<void> _runHotPrefetchPiece(
    _RegisteredStream entry,
    int upstreamStart,
    int upstreamEnd,
  ) async {
    final cancelToken = _CancellationToken();
    final activeReqs = <HttpClientRequest>{};
    void cancelPrefetch() {
      if (cancelToken.isCancelled) return;
      cancelToken.cancel();
      for (final req in activeReqs.toList()) {
        try {
          req.abort();
        } catch (_) {}
      }
      activeReqs.clear();
    }

    entry.passthroughCancels.add(cancelPrefetch);
    final lease = entry.acquireMirrorForAttempt();
    final mirror = lease.mirror;
    final expectedLen = upstreamEnd - upstreamStart + 1;
    StreamSubscription<List<int>>? sub;
    try {
      final targetOverride = mirror.resolvedUrl?.toString() ?? mirror.url;
      final opened = await _openUpstreamWithRedirects(
        entry,
        extraHeaders: {'Range': 'bytes=$upstreamStart-$upstreamEnd'},
        cancelToken: cancelToken,
        activeRequests: activeReqs,
        preferResolvedUrl: entry.resolvedUrl != null,
        targetUrlOverride: targetOverride,
      );
      final res = opened.response;
      if (res.statusCode != HttpStatus.partialContent) {
        _abortSilently(opened.request, res);
        return;
      }
      final exactContentLength = res.contentLength <= expectedLen;
      final buffer = Uint8List(expectedLen);
      var offset = 0;
      var streamEndedNormally = false;
      final done = Completer<void>();

      sub = res.listen(
        (piece) {
          if (cancelToken.isCancelled || entry.disposed) {
            if (!done.isCompleted) {
              done.completeError(const _CancelledException());
            }
            return;
          }
          if (piece.isEmpty) return;
          entry.speedMeter.record(piece.length);
          final remaining = expectedLen - offset;
          if (remaining > 0) {
            final toCopy = piece.length <= remaining ? piece.length : remaining;
            buffer.setRange(offset, offset + toCopy, piece, 0);
            offset += toCopy;
          }
          if (!exactContentLength &&
              offset >= expectedLen &&
              !done.isCompleted) {
            done.complete();
          }
        },
        onDone: () {
          streamEndedNormally = true;
          if (!done.isCompleted) done.complete();
        },
        onError: (Object err) {
          if (!done.isCompleted) done.completeError(err);
        },
        cancelOnError: true,
      );
      await done.future.timeout(chunkTimeout);
      if (!streamEndedNormally) {
        await sub.cancel();
      }
      if (!cancelToken.isCancelled &&
          !entry.disposed &&
          offset == expectedLen) {
        entry.putHotBlock(upstreamStart, buffer);
        entry.recordChunkSuccess(buffer.length);
      }
    } catch (_) {
      if (sub != null) {
        unawaited(sub.cancel());
      }
    } finally {
      entry.releaseMirror(mirror);
      entry.prefetchStarts.remove(upstreamStart);
      entry.passthroughCancels.remove(cancelPrefetch);
      if (entry.totalInFlight > 0) entry.totalInFlight--;
      entry.notifySessionsToPump();
    }
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  String _generateToken() {
    final buf = StringBuffer();
    for (var i = 0; i < 24; i++) {
      buf.write(_random.nextInt(16).toRadixString(16));
    }
    return buf.toString();
  }

  static bool _isRedirectStatus(int statusCode) =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  static int? _parseContentRangeTotal(String? header) {
    if (header == null || header.isEmpty) return null;
    final match = RegExp(
      r'bytes\s+\d+-\d+/(\d+)',
      caseSensitive: false,
    ).firstMatch(header);
    if (match == null) return null;
    return int.tryParse(match.group(1) ?? '');
  }

  static int? _parseContentRangeStart(String? header) {
    if (header == null || header.isEmpty) return null;
    final match = RegExp(
      r'bytes\s+(\d+)-\d+/(?:\d+|\*)',
      caseSensitive: false,
    ).firstMatch(header);
    if (match == null) return null;
    return int.tryParse(match.group(1) ?? '');
  }

  static ({int start, int end})? _parseByteRange(String header, int total) {
    final match = RegExp(
      r'bytes\s*=\s*(\d*)\s*-\s*(\d*)',
      caseSensitive: false,
    ).firstMatch(header);
    if (match == null) return null;
    final startStr = match.group(1) ?? '';
    final endStr = match.group(2) ?? '';

    if (startStr.isEmpty && endStr.isEmpty) return null;
    if (startStr.isEmpty) {
      final suffix = int.tryParse(endStr);
      if (suffix == null || suffix <= 0) return null;
      final start = max(0, total - suffix);
      return (start: start, end: total - 1);
    }

    final start = int.tryParse(startStr);
    if (start == null || start < 0 || start >= total) return null;
    if (endStr.isEmpty) {
      return (start: start, end: total - 1);
    }
    final rawEnd = int.tryParse(endStr);
    if (rawEnd == null || rawEnd < start) return null;
    return (start: start, end: min(rawEnd, total - 1));
  }

  Future<Uint8List> _readUpTo(
    HttpClientResponse res,
    int maxBytes, {
    _CancellationToken? cancelToken,
  }) async {
    final builder = BytesBuilder(copy: false);
    // A chunked 206 has no Content-Length. Let it reach EOF too.
    final exactContentLength =
        res.contentLength <= maxBytes &&
        (res.contentLength >= 0 || res.statusCode == HttpStatus.partialContent);
    var streamEndedNormally = false;
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;
    void cancelled() {
      if (!done.isCompleted) done.completeError(const _CancelledException());
    }

    cancelToken?.addListener(cancelled);
    sub = res
        .timeout(idleChunkTimeout)
        .listen(
          (chunk) {
            if (chunk.isEmpty) return;
            final remaining = maxBytes - builder.length;
            if (remaining > 0) {
              if (chunk.length <= remaining) {
                builder.add(chunk);
              } else {
                builder.add(chunk.sublist(0, remaining));
              }
            }
            // Only complete early (and cancel the socket) when upstream is sending
            // more bytes than requested; for exact 206 Range responses wait for
            // natural onDone so Dart HttpClient returns the socket to Keep-Alive!
            if (!exactContentLength &&
                builder.length >= maxBytes &&
                !done.isCompleted) {
              done.complete();
            }
          },
          onDone: () {
            streamEndedNormally = true;
            if (!done.isCompleted) done.complete();
          },
          onError: (Object err) {
            if (!done.isCompleted) done.completeError(err);
          },
          cancelOnError: true,
        );
    try {
      await done.future.timeout(chunkTimeout);
    } finally {
      cancelToken?.removeListener(cancelled);
      if (!streamEndedNormally) {
        await sub.cancel();
      }
    }
    return builder.takeBytes();
  }

  Future<void> _handleImagePassthrough(HttpRequest request) async {
    final response = request.response;
    final rawUrl = (request.uri.queryParameters['url'] ?? '').trim();
    final ref = (request.uri.queryParameters['ref'] ?? '').trim();
    final parsed = Uri.tryParse(rawUrl);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      response.statusCode = HttpStatus.badRequest;
      await response.close();
      return;
    }
    try {
      final res = await dohResolver.getBytesWithBypass(
        rawUrl,
        headers: {
          if (ref.isNotEmpty) 'Referer': ref,
          'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
        },
        receiveTimeout: const Duration(seconds: 10),
      );
      response.statusCode = HttpStatus.ok;
      final ct = res.contentType.trim().isNotEmpty
          ? res.contentType
          : 'image/jpeg';
      response.headers.set(HttpHeaders.contentTypeHeader, ct);
      response.headers.set(HttpHeaders.cacheControlHeader, 'max-age=86400');
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        res.bytes.length.toString(),
      );
      response.add(res.bytes);
      await response.close();
    } catch (_) {
      response.statusCode = HttpStatus.badGateway;
      await response.close();
    }
  }

  static void _abortSilently(HttpClientRequest req, HttpClientResponse? res) {
    try {
      req.abort();
    } catch (_) {}
    if (res != null) {
      try {
        final sub = res.listen((_) {}, onError: (_) {});
        unawaited(sub.cancel());
      } catch (_) {}
    }
  }
}

// =============================================================================
// Internal State & Sliding-Window Worker Engine
// =============================================================================

class _UpstreamMeta {
  const _UpstreamMeta({
    required this.supportsRange,
    required this.upstreamContentLength,
    required this.headerOffset,
    required this.contentType,
    this.probeErrorStatus,
    this.doviProfile,
    this.container,
  });

  final bool supportsRange;
  final int? upstreamContentLength;
  final int headerOffset;
  final String contentType;
  final int? probeErrorStatus;
  final int? doviProfile;
  final String? container;

  int? get virtualContentLength {
    final total = upstreamContentLength;
    if (total == null) return null;
    return max(0, total - headerOffset);
  }
}

class _OpenedUpstream {
  const _OpenedUpstream({
    required this.request,
    required this.response,
    required this.finalUri,
  });

  final HttpClientRequest request;
  final HttpClientResponse response;
  final Uri finalUri;
}

class _CancellationToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];
  bool get isCancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final snapshot = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final fn in snapshot) {
      try {
        fn();
      } catch (_) {}
    }
  }
}

class _CancelledException implements Exception {
  const _CancelledException();
}

class _NonRetryableUpstreamException implements Exception {
  const _NonRetryableUpstreamException(this.statusCode);
  final int statusCode;

  @override
  String toString() => 'Upstream returned non-retryable HTTP $statusCode';
}

class _SpeedSample {
  const _SpeedSample(this.timestampMs, this.bytes);
  final int timestampMs;
  final int bytes;
}

class _RollingSpeedMeter {
  static const int _windowMs = 3000;
  final List<_SpeedSample> _samples = [];
  int _windowBytes = 0;

  void record(int bytes) {
    if (bytes <= 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _samples.add(_SpeedSample(now, bytes));
    _windowBytes += bytes;
    _prune(now);
  }

  double bytesPerSecond() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _prune(now);
    if (_samples.isEmpty || _windowBytes <= 0) return 0;
    final spanMs = max(now - _samples.first.timestampMs, 350);
    return _windowBytes * 1000.0 / spanMs;
  }

  void _prune(int now) {
    final cutoff = now - _windowMs;
    while (_samples.isNotEmpty && _samples.first.timestampMs < cutoff) {
      _windowBytes -= _samples.removeAt(0).bytes;
    }
    if (_windowBytes < 0) _windowBytes = 0;
  }
}

class _MirrorState {
  _MirrorState(this.url) : host = (Uri.tryParse(url)?.host ?? '').toLowerCase();

  final String url;
  final String host;
  Uri? resolvedUrl;
  int inFlight = 0;
  int consecutiveFailures = 0;
  int cooldownUntilMs = 0;
  double ewmaLatencyMs = 0;

  bool isHealthyAt(int nowMs) => cooldownUntilMs <= nowMs;

  void markSuccess(int elapsedMs) {
    consecutiveFailures = 0;
    cooldownUntilMs = 0;
    final sample = elapsedMs.toDouble();
    ewmaLatencyMs = ewmaLatencyMs == 0
        ? sample
        : (ewmaLatencyMs * 0.7 + sample * 0.3);
  }

  void markFailure(int nowMs) {
    consecutiveFailures++;
    final cooldownSec = consecutiveFailures == 1
        ? 6
        : (consecutiveFailures == 2 ? 15 : 30);
    cooldownUntilMs = nowMs + cooldownSec * 1000;
  }
}

class _HotBlock {
  _HotBlock({required this.start, required this.bytes, required this.accessSeq})
    : end = start + bytes.length - 1;

  final int start;
  final int end;
  final Uint8List bytes;
  int accessSeq;
}

class _CachedHlsSegment {
  const _CachedHlsSegment({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;
}

// Inspect metadata windows, not every video frame. Adjacent ranges may
// arrive in either order, so retain just the unmatched record edges.
class _DoviProbe {
  int? _confirmed, _hint;
  int? get profile => _confirmed ?? _hint;
  int scanned = 0;
  int _head = 0;
  int? _payloadStart, _payloadEnd;
  int _nextBox = 0;
  int? _moovStart, _moovEnd;
  final _left = <int, Uint8List>{}, _right = <int, Uint8List>{};

  void _scan(Uint8List data) {
    scanned += data.length;
    final result = LocalStreamProxy._scanDovi(data);
    _confirmed = result.profile;
    _hint ??= result.hint;
  }

  void inspect(int start, Uint8List data, int total, String? container) {
    if (_confirmed != null || data.isEmpty) return;
    final end = start + data.length;
    if (end <= _head) return;
    if (start < _head) {
      data = Uint8List.sublistView(data, _head - start);
      start = _head;
    }
    if (start == 0) _head = end;
    // ISO BMFF top-level sizes identify the end of mdat, even for a
    // trailing moov far larger than the normal tail window.
    if (container == 'mp4' && _nextBox >= start && _nextBox < end) {
      final view = ByteData.sublistView(data);
      while (_nextBox + 8 <= end) {
        final i = _nextBox - start;
        var size = view.getUint32(i);
        final type = view.getUint32(i + 4);
        if (size == 1 && i + 16 <= data.length) size = view.getUint64(i + 8);
        if (size == 0) size = total - _nextBox;
        if (size < 8 || size > total - _nextBox) break;
        if (type == 0x6d646174) {
          // mdat
          _payloadStart = _nextBox;
          _payloadEnd = _nextBox + size;
        } else if (type == 0x6d6f6f76) {
          // moov
          _moovStart = _nextBox;
          _moovEnd = _nextBox + size;
        }
        _nextBox += size;
      }
    }
    if (container == 'mkv' &&
        _payloadStart == null &&
        start < 2 * 1024 * 1024) {
      // Tracks precede the first Matroska Cluster (1F 43 B6 75).
      final limit = min(data.length, 2 * 1024 * 1024 - start);
      for (var i = 0; i + 4 <= limit; i++) {
        if (data[i] == 0x1f &&
            data[i + 1] == 0x43 &&
            data[i + 2] == 0xb6 &&
            data[i + 3] == 0x75) {
          // SeekHead lists the Cluster ID as a four-byte SeekID (53 AB 84).
          if (i >= 3 &&
              data[i - 3] == 0x53 &&
              data[i - 2] == 0xab &&
              data[i - 1] == 0x84) {
            continue;
          }
          _payloadStart = start + i;
          _payloadEnd = total;
          break;
        }
      }
    }
    final headLimit = container == 'mkv' ? 2 * 1024 * 1024 : 512 * 1024;
    final tail = container == 'mkv' ? total : max(0, total - 512 * 1024);
    var payloadStart = min(_payloadStart ?? headLimit, headLimit);
    var payloadEnd = _payloadEnd ?? tail;
    if (_moovStart != null) {
      if (_moovStart! < (_payloadStart ?? total)) {
        payloadStart = _moovEnd!;
      } else {
        payloadEnd = _moovStart!;
      }
    }
    if (start >= payloadStart && end <= payloadEnd) return;
    if (start < payloadStart) {
      _window(
        start,
        Uint8List.sublistView(data, 0, min(data.length, payloadStart - start)),
      );
    }
    final from = max(start, max(payloadStart, payloadEnd));
    if (from < end && _confirmed == null) {
      _window(from, Uint8List.sublistView(data, from - start));
    }
  }

  void _window(int start, Uint8List bytes) {
    final end = start + bytes.length;
    _scan(bytes);
    if (_confirmed != null) return;
    final prefix = _right.remove(start);
    final suffix = _left.remove(end);
    final count = min(15, bytes.length);
    if (prefix != null) {
      _scan(Uint8List.fromList([...prefix, ...bytes.take(count)]));
    } else if (start != 0) {
      _left[start] = bytes.sublist(0, count);
    }
    if (_confirmed != null) return;
    if (suffix != null) {
      _scan(
        Uint8List.fromList([...bytes.skip(bytes.length - count), ...suffix]),
      );
    } else {
      _right[end] = bytes.sublist(bytes.length - count);
    }
    // Bound sparse seeks independently of file length.
    if (_left.length > 64) _left.remove(_left.keys.first);
    if (_right.length > 64) _right.remove(_right.keys.first);
  }
}

class _RegisteredSubtitle {
  _RegisteredSubtitle({
    required this.url,
    required this.headers,
    required this.fileName,
    this.forceBinary = false,
    this.companions = const {},
  });

  final String url;
  final Map<String, String> headers;
  final String fileName;
  final bool forceBinary;
  final Map<String, _RegisteredSubtitle> companions;
  Uint8List? bytes;
  String? contentType;
  Future<({Uint8List bytes, String contentType})>? fetchFuture;
}

class _RegisteredStream {
  _RegisteredStream({
    required this.onCacheChanged,
    required this.token,
    required this.upstreamUrl,
    required List<String> mirrorUrls,
    required Map<String, String> initialHeaders,
    required this.streamConcurrencyCap,
    required this.nonVipTargetConcurrency,
    required this.nonVipFirstChunkSize,
    required this.nonVipChunkSize,
    required this.nonVipMaxBufferedChunks,
    required this.isVipAccount,
    required this.isNonVipBoost,
    required this.effectiveFirstChunkSize,
    required this.effectiveChunkSize,
    required this.effectiveMaxBufferedChunks,
    required this.effectiveHedgeDelay,
    required this.effectiveHedgeMinBps,
    required this.hotCacheMaxBytes,
    required this.hlsCacheMaxBytes,
    required this.backoffCooldown,
    required this.aimdRecoveryChunks,
    required this.aimdRecoveryBytes,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       mirrors = [
         for (final u in (mirrorUrls.isEmpty ? [upstreamUrl] : mirrorUrls))
           _MirrorState(u),
       ],
       _baseHeaders = Map<String, String>.from(initialHeaders),
       effectiveConcurrency = streamConcurrencyCap {
    for (final entry in _baseHeaders.entries) {
      if (entry.key.toLowerCase() == 'cookie') {
        _cookie = entry.value;
        break;
      }
    }
  }

  final void Function() onCacheChanged;
  final String token;
  final String upstreamUrl;
  final List<_MirrorState> mirrors;
  int streamConcurrencyCap;
  final int nonVipTargetConcurrency;
  final int nonVipFirstChunkSize;
  final int nonVipChunkSize;
  final int nonVipMaxBufferedChunks;
  final bool? isVipAccount;
  bool isNonVipBoost;
  int effectiveFirstChunkSize;
  int effectiveChunkSize;
  int effectiveMaxBufferedChunks;
  Duration effectiveHedgeDelay;
  double effectiveHedgeMinBps;
  final int hotCacheMaxBytes;
  final int hlsCacheMaxBytes;
  final Duration backoffCooldown;
  final int aimdRecoveryChunks;
  final int aimdRecoveryBytes;
  final DateTime Function() _clock;
  final Map<String, String> _baseHeaders;
  final _RollingSpeedMeter speedMeter = _RollingSpeedMeter();
  final List<_RangeSession> sessions = [];
  final Set<void Function()> passthroughCancels = {};
  final Set<int> prefetchStarts = {};
  final List<_HotBlock> _hotBlocks = [];

  // HLS segment order index + LRU cache for 4-way TS look-ahead prefetching
  List<String> hlsSegmentUrls = const [];
  final Map<String, int> hlsSegmentIndex = {};
  final LinkedHashMap<String, _CachedHlsSegment> _hlsSegCache =
      LinkedHashMap<String, _CachedHlsSegment>();
  final Map<String, Future<_CachedHlsSegment?>> hlsInFlight = {};

  int _rrCursor = 0;
  int effectiveConcurrency;
  int totalInFlight = 0;
  int _lastBackoffMs = 0;
  int _consecutiveCooldownBackoffs = 0;
  int _consecutiveCleanChunks = 0;
  int _consecutiveCleanBytes = 0;
  int hotCacheBytes = 0;
  int hotCacheHits = 0;
  int hlsCacheBytes = 0;
  int hlsCacheHits = 0;
  int hedgeCount = 0;
  int _hotAccessSeq = 0;
  int? doviProfile;
  String? container;
  String _cookie = '';

  bool get hasMultipleMirrors => mirrors.length > 1;

  bool get hasHealthyAlternate {
    final now = DateTime.now().millisecondsSinceEpoch;
    var healthy = 0;
    for (final m in mirrors) {
      if (m.isHealthyAt(now)) healthy++;
    }
    return healthy > 0;
  }

  /// Dynamically upgrades an unknown-tier stream into the non-VIP high-concurrency
  /// small-chunk sprint tier when chunk 0 measures a single-connection throttle
  /// below `500 KB/s`, preventing 4 MB chunks from starving slow connections.
  void activateNonVipBoost({
    required bool allowChunkResize,
    required bool allowConcurrencyBoost,
    required bool allowWindowBoost,
    required bool allowHedgeRelax,
  }) {
    if (isNonVipBoost || disposed) return;
    isNonVipBoost = true;
    if (allowChunkResize) {
      effectiveFirstChunkSize = min(
        effectiveFirstChunkSize,
        nonVipFirstChunkSize,
      );
      effectiveChunkSize = nonVipChunkSize;
    }
    if (allowConcurrencyBoost &&
        nonVipTargetConcurrency != streamConcurrencyCap) {
      streamConcurrencyCap = nonVipTargetConcurrency;
      effectiveConcurrency = min(effectiveConcurrency, streamConcurrencyCap);
      if (effectiveConcurrency < streamConcurrencyCap &&
          _consecutiveCooldownBackoffs == 0) {
        effectiveConcurrency = streamConcurrencyCap;
      }
    }
    if (allowWindowBoost) {
      effectiveMaxBufferedChunks = max(
        effectiveMaxBufferedChunks,
        nonVipMaxBufferedChunks,
      );
    }
    if (allowHedgeRelax) {
      effectiveHedgeDelay = LocalStreamProxy.defaultNonVipHedgeDelay;
      effectiveHedgeMinBps =
          LocalStreamProxy.defaultNonVipHedgeMinBytesPerSecond;
    }
    notifySessionsToPump();
  }

  void updateHlsSegments(List<String> urls) {
    if (urls.isEmpty) return;
    hlsSegmentUrls = List<String>.unmodifiable(urls);
    hlsSegmentIndex.clear();
    for (var i = 0; i < urls.length; i++) {
      hlsSegmentIndex[urls[i]] = i;
    }
  }

  bool hasCachedHlsSegment(String url) => _hlsSegCache.containsKey(url);

  _CachedHlsSegment? getCachedHlsSegment(String url) {
    final existing = _hlsSegCache.remove(url);
    if (existing == null) return null;
    _hlsSegCache[url] = existing; // Refresh LRU recency.
    hlsCacheHits++;
    return existing;
  }

  void putCachedHlsSegment(String url, _CachedHlsSegment seg) {
    if (disposed || hlsCacheMaxBytes <= 0 || seg.bytes.isEmpty) return;
    if (seg.bytes.length > hlsCacheMaxBytes) return;
    final old = _hlsSegCache.remove(url);
    if (old != null) {
      hlsCacheBytes -= old.bytes.length;
    }
    _hlsSegCache[url] = seg;
    hlsCacheBytes += seg.bytes.length;
    while (hlsCacheBytes > hlsCacheMaxBytes && _hlsSegCache.length > 1) {
      final oldestKey = _hlsSegCache.keys.first;
      final removed = _hlsSegCache.remove(oldestKey);
      if (removed != null) {
        hlsCacheBytes -= removed.bytes.length;
      }
    }
    if (hlsCacheBytes < 0) hlsCacheBytes = 0;
    onCacheChanged();
  }

  ({_MirrorState mirror, int index}) acquireMirrorForAttempt({
    Set<int>? avoidIndices,
  }) {
    if (mirrors.length == 1) {
      final only = mirrors.first;
      only.inFlight++;
      return (mirror: only, index: 0);
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final n = mirrors.length;

    int? pickFrom({required bool respectCooldown, required bool respectAvoid}) {
      int? bestIdx;
      var bestScore = 1 << 30;
      for (var step = 0; step < n; step++) {
        final idx = (_rrCursor + step) % n;
        if (respectAvoid &&
            avoidIndices != null &&
            avoidIndices.contains(idx)) {
          continue;
        }
        final m = mirrors[idx];
        if (respectCooldown && !m.isHealthyAt(now)) continue;
        final score = m.inFlight;
        if (score < bestScore) {
          bestScore = score;
          bestIdx = idx;
          if (score == 0) break;
        }
      }
      return bestIdx;
    }

    var picked = pickFrom(respectCooldown: true, respectAvoid: true);
    picked ??= pickFrom(respectCooldown: true, respectAvoid: false);
    if (picked == null) {
      // Every mirror entered cooldown: clear cooldowns gracefully so playback recovers.
      for (final m in mirrors) {
        m.cooldownUntilMs = 0;
      }
      picked = pickFrom(respectCooldown: false, respectAvoid: true) ?? 0;
    }

    _rrCursor = (picked + 1) % n;
    final chosen = mirrors[picked];
    chosen.inFlight++;
    return (mirror: chosen, index: picked);
  }

  void releaseMirror(_MirrorState mirror) {
    if (mirror.inFlight > 0) mirror.inFlight--;
  }

  bool get needsHlsRewrite =>
      _baseHeaders.isNotEmpty ||
      upstreamUrl.toLowerCase().contains('/api/streaming') ||
      DohResolver.isDomesticCloudDriveHost(
        Uri.tryParse(upstreamUrl)?.host ?? '',
      );
  Uri? resolvedUrl;
  Uint8List? headCache;
  final dovi = _DoviProbe();
  _UpstreamMeta? meta;
  Future<_UpstreamMeta>? probeFuture;
  _CancellationToken? probeCancelToken;
  Set<HttpClientRequest>? probeRequests;
  bool disposed = false;

  /// Rate-limited multiplicative decrease: always clears clean recovery
  /// progress on every 429/403/503/502 signal (even inside an active cooldown
  /// window), collapses simultaneous burst errors within [backoffCooldown]
  /// (default 3s) into a single halving step, and keeps a 2-worker floor unless
  /// multiple independent cooldown windows still fail.
  void backOffConcurrency({int? nowMs}) {
    final now = nowMs ?? _clock().millisecondsSinceEpoch;
    _consecutiveCleanChunks = 0;
    _consecutiveCleanBytes = 0;
    if (_lastBackoffMs > 0 &&
        (now - _lastBackoffMs) < backoffCooldown.inMilliseconds) {
      return;
    }
    _lastBackoffMs = now;
    _consecutiveCooldownBackoffs++;

    final floor =
        (streamConcurrencyCap >= 2 && _consecutiveCooldownBackoffs < 3) ? 2 : 1;
    if (effectiveConcurrency > floor) {
      effectiveConcurrency = max(floor, effectiveConcurrency ~/ 2);
    }
  }

  /// Additive increase recovery (AIMD): refuses to climb or decay backoff debt
  /// during an active [backoffCooldown] window, and after cooldown expires
  /// requires both [aimdRecoveryChunks] AND [aimdRecoveryBytes] (default 2 MB,
  /// i.e. 32 × 64 KB micro-chunks) of clean delivery before stepping up +1.
  void recordChunkSuccess(int bytes, {int? nowMs}) {
    final now = nowMs ?? _clock().millisecondsSinceEpoch;
    if (_lastBackoffMs > 0 &&
        (now - _lastBackoffMs) < backoffCooldown.inMilliseconds) {
      return;
    }
    if (effectiveConcurrency >= streamConcurrencyCap) {
      _consecutiveCooldownBackoffs = 0;
      _consecutiveCleanChunks = 0;
      _consecutiveCleanBytes = 0;
      return;
    }
    _consecutiveCleanChunks++;
    _consecutiveCleanBytes += bytes;
    final requiredChunks = max(
      aimdRecoveryChunks,
      effectiveChunkSize > 0
          ? (aimdRecoveryBytes + effectiveChunkSize - 1) ~/ effectiveChunkSize
          : aimdRecoveryChunks,
    );
    if (_consecutiveCleanChunks >= requiredChunks &&
        _consecutiveCleanBytes >= aimdRecoveryBytes) {
      _consecutiveCleanChunks = 0;
      _consecutiveCleanBytes = 0;
      effectiveConcurrency = min(
        streamConcurrencyCap,
        effectiveConcurrency + 1,
      );
      if (effectiveConcurrency >= 2 && _consecutiveCooldownBackoffs > 0) {
        _consecutiveCooldownBackoffs--;
      }
      notifySessionsToPump();
    }
  }

  void notifySessionsToPump() {
    if (disposed || sessions.isEmpty) return;
    for (final s in sessions.toList()) {
      if (!s.isCancelled) {
        s._pumpWorkers();
      }
    }
  }

  void putHotBlock(int upstreamStart, Uint8List bytes) {
    if (disposed || bytes.isEmpty) return;
    if (meta != null) {
      dovi.inspect(
        upstreamStart - meta!.headerOffset,
        bytes,
        meta!.virtualContentLength!,
        container,
      );
      doviProfile = dovi.profile;
    }
    if (hotCacheMaxBytes <= 0) return;
    if (bytes.length > hotCacheMaxBytes) return;
    final end = upstreamStart + bytes.length - 1;
    // Remove identical or strictly contained older slices to avoid duplication.
    for (var i = _hotBlocks.length - 1; i >= 0; i--) {
      final b = _hotBlocks[i];
      if (b.start >= upstreamStart && b.end <= end) {
        hotCacheBytes -= b.bytes.length;
        _hotBlocks.removeAt(i);
      }
    }
    _hotBlocks.add(
      _HotBlock(start: upstreamStart, bytes: bytes, accessSeq: ++_hotAccessSeq),
    );
    hotCacheBytes += bytes.length;
    while (hotCacheBytes > hotCacheMaxBytes && _hotBlocks.length > 1) {
      var oldestIdx = 0;
      for (var i = 1; i < _hotBlocks.length; i++) {
        if (_hotBlocks[i].accessSeq < _hotBlocks[oldestIdx].accessSeq) {
          oldestIdx = i;
        }
      }
      final removed = _hotBlocks.removeAt(oldestIdx);
      hotCacheBytes -= removed.bytes.length;
    }
    if (hotCacheBytes < 0) hotCacheBytes = 0;
    onCacheChanged();
  }

  /// Advances [fromOffset] past any contiguous bytes already held in
  /// [_hotBlocks], returning the first uncovered byte offset `<= maxOffset`
  /// (or `null` if the entire tail up to [maxOffset] is already cached).
  int? firstUncoveredOffset(int fromOffset, int maxOffset) {
    if (fromOffset > maxOffset) return null;
    if (_hotBlocks.isEmpty) return fromOffset;
    var cursor = fromOffset;
    while (cursor <= maxOffset) {
      var advanced = false;
      for (final b in _hotBlocks) {
        if (b.start <= cursor && b.end >= cursor) {
          cursor = b.end + 1;
          advanced = true;
          break;
        }
      }
      if (!advanced) return cursor;
    }
    return null;
  }

  bool hasHotCoverage(int upstreamStart, int upstreamEnd) {
    return firstUncoveredOffset(upstreamStart, upstreamEnd) == null;
  }

  /// Reads `[upstreamStart, upstreamEnd]` completely from the cross-session
  /// hot block ring cache if covered (either within a single block or across
  /// contiguous blocks), returning `null` on cache miss.
  Uint8List? tryReadHotRange(int upstreamStart, int upstreamEnd) {
    if (_hotBlocks.isEmpty || upstreamEnd < upstreamStart) return null;
    final wanted = upstreamEnd - upstreamStart + 1;

    // Fast path: single hot block covers entire requested range.
    for (final b in _hotBlocks) {
      if (b.start <= upstreamStart && b.end >= upstreamEnd) {
        b.accessSeq = ++_hotAccessSeq;
        hotCacheHits++;
        final off = upstreamStart - b.start;
        return Uint8List.fromList(
          Uint8List.sublistView(b.bytes, off, off + wanted),
        );
      }
    }

    // Multi-block contiguous stitch path.
    final slices = <({Uint8List bytes, int start, int len})>[];
    var cursor = upstreamStart;
    while (cursor <= upstreamEnd) {
      _HotBlock? match;
      for (final b in _hotBlocks) {
        if (b.start <= cursor && b.end >= cursor) {
          if (match == null || b.end > match.end) {
            match = b;
          }
        }
      }
      if (match == null) return null;
      match.accessSeq = ++_hotAccessSeq;
      final takeEnd = min(match.end, upstreamEnd);
      final off = cursor - match.start;
      final len = takeEnd - cursor + 1;
      slices.add((bytes: match.bytes, start: off, len: len));
      cursor = takeEnd + 1;
    }

    final out = Uint8List(wanted);
    var writePos = 0;
    for (final s in slices) {
      out.setRange(writePos, writePos + s.len, s.bytes, s.start);
      writePos += s.len;
    }
    hotCacheHits++;
    return out;
  }

  Map<String, String> buildUpstreamHeaders(Map<String, String> extra) {
    final out = <String, String>{};
    _baseHeaders.forEach((k, v) {
      if (k.toLowerCase() != 'cookie' && k.toLowerCase() != 'range') {
        out[k] = v;
      }
    });
    if (_cookie.trim().isNotEmpty) {
      out['Cookie'] = _cookie;
    }
    out.addAll(extra);
    return out;
  }

  void absorbSetCookies(List<String>? setCookies) {
    if (setCookies == null || setCookies.isEmpty) return;
    final merged = cupo_http.HttpClient.mergeSetCookieHeaders(
      setCookies,
      existingCookie: _cookie,
    );
    if (merged.isNotEmpty) {
      _cookie = merged;
    }
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    headCache = null;
    _hotBlocks.clear();
    hotCacheBytes = 0;
    _hlsSegCache.clear();
    hlsCacheBytes = 0;
    hlsInFlight.clear();
    hlsSegmentUrls = const [];
    hlsSegmentIndex.clear();
    prefetchStarts.clear();
    probeCancelToken?.cancel();
    if (probeRequests != null) {
      for (final req in probeRequests!.toList()) {
        try {
          req.abort();
        } catch (_) {}
      }
      probeRequests!.clear();
    }
    for (final cancel in passthroughCancels.toList()) {
      cancel();
    }
    passthroughCancels.clear();
    for (final session in sessions.toList()) {
      session.cancel();
    }
    sessions.clear();
    totalInFlight = 0;
  }
}

class _InFlightChunkState {
  _InFlightChunkState({
    required this.index,
    required this.startedMs,
    required this.expectedBytes,
    required this.triggerHedge,
    required this.cancelRacers,
  });

  final int index;
  final int startedMs;
  final int expectedBytes;
  final void Function() triggerHedge;
  final void Function() cancelRacers;
  int receivedBytes = 0;
  bool hasFirstByte = false;
  bool hedged = false;
  bool reclaimed = false;
}

enum _RangeEnd { fatal, clientCancelled, supersededBySeek }

class _RangeSession {
  _RangeSession({
    required this.proxy,
    required this.entry,
    required this.reqStart,
    required this.reqEnd,
    required this.headerOffset,
    required this.isOpenEndedStream,
  }) : _nextScheduleOffset = reqStart;

  static const int _flushThresholdBytes = 4 * 1024 * 1024; // 4 MB batch flush

  final LocalStreamProxy proxy;
  final _RegisteredStream entry;
  final int reqStart;
  final int reqEnd;
  final int headerOffset;
  final bool isOpenEndedStream;

  final _CancellationToken _cancelToken = _CancellationToken();
  final Set<HttpClientRequest> _activeRequests = {};
  final Set<StreamSubscription<List<int>>> _activeSubs = {};
  final Map<int, Uint8List> _completedChunks = {};
  final Map<int, _InFlightChunkState> _inFlightChunks = {};

  int _nextWriteIndex = 0;
  int _nextScheduleIndex = 0;
  int _nextScheduleOffset;
  int inFlightCount = 0;
  int _inFlightBytes = 0;
  int cachedBytes = 0;
  bool _memoryReclaimBlocked = false;
  _RangeEnd? _end;
  Object? _fatalError;
  Completer<void>? _waiter;
  Timer? _headHedgeTimer;
  int? _armedHedgeIndex;

  bool get isCancelled => _cancelToken.isCancelled;
  bool get _allScheduled => _nextScheduleOffset > reqEnd;

  /// Ensures chunk 0 is downloaded and validated before HTTP 200/206 response
  /// headers are committed to `libmpv`.
  Future<void> ensureFirstChunkReady() async {
    _pumpWorkers();
    while (!_cancelToken.isCancelled && !_completedChunks.containsKey(0)) {
      if (_fatalError != null) {
        throw _fatalError!;
      }
      _pumpWorkers();
      if (_completedChunks.containsKey(0)) break;
      _armHeadHedgeTimer(0);
      await _waitForSignal();
    }
    _cancelHeadHedgeTimer();
    if (_end == _RangeEnd.fatal) {
      throw _fatalError!;
    }
  }

  Future<void> pipeTo(HttpResponse response) async {
    _pumpWorkers();
    var unflushedBytes = 0;

    while (!_cancelToken.isCancelled &&
        (!_allScheduled || _nextWriteIndex < _nextScheduleIndex)) {
      final chunk = _completedChunks.remove(_nextWriteIndex);
      if (chunk == null) {
        if (_fatalError != null) {
          throw _fatalError!;
        }
        _resumeAfterReclaimIfReady();
        _pumpWorkers();
        if (_completedChunks.containsKey(_nextWriteIndex)) continue;
        _armHeadHedgeTimer(_nextWriteIndex);
        await _waitForSignal();
        continue;
      }

      if (_armedHedgeIndex == _nextWriteIndex) {
        _cancelHeadHedgeTimer();
      }

      final isFirstChunk = _nextWriteIndex == 0;
      cachedBytes -= chunk.length;
      if (cachedBytes < 0) cachedBytes = 0;
      proxy._recomputeMemoryStats();
      _nextWriteIndex++;

      // Refill sliding window immediately before writing to client.
      _resumeAfterReclaimIfReady();
      _pumpWorkers();

      try {
        response.add(chunk);
        unflushedBytes += chunk.length;
        // Avoid serial per-chunk flush stalls: flush immediately on chunk 0 for
        // instant first-frame delivery, then only every 4 MB for TCP backpressure.
        final isLastChunk =
            _allScheduled && _nextWriteIndex >= _nextScheduleIndex;
        if (isFirstChunk ||
            unflushedBytes >= _flushThresholdBytes ||
            isLastChunk) {
          await response.flush();
          unflushedBytes = 0;
        }
      } catch (_) {
        cancel();
        return;
      }
    }

    _cancelHeadHedgeTimer();
    if (!_cancelToken.isCancelled && unflushedBytes > 0) {
      try {
        await response.flush();
      } catch (_) {}
    }

    if (_end == _RangeEnd.fatal) {
      throw _fatalError!;
    }
  }

  void _armHeadHedgeTimer(int headIndex) {
    if (_cancelToken.isCancelled || entry.disposed) return;
    final state = _inFlightChunks[headIndex];
    if (state == null || state.hedged) return;
    if (_armedHedgeIndex == headIndex && _headHedgeTimer != null) return;

    _cancelHeadHedgeTimer();
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsedMs = max(0, now - state.startedMs);
    final delayMs = max(
      10,
      entry.effectiveHedgeDelay.inMilliseconds - elapsedMs,
    );
    _armedHedgeIndex = headIndex;
    _headHedgeTimer = Timer(Duration(milliseconds: delayMs), () {
      _headHedgeTimer = null;
      _armedHedgeIndex = null;
      if (_cancelToken.isCancelled || entry.disposed) return;
      final current = _inFlightChunks[headIndex];
      if (current == null || current.hedged) return;
      final checkNow = DateTime.now().millisecondsSinceEpoch;
      final totalElapsedMs = max(1, checkNow - current.startedMs);
      final avgBps = current.receivedBytes * 1000.0 / totalElapsedMs;
      final aggBps = entry.speedMeter.bytesPerSecond();
      // Suppress duplicate HoL hedging when the entire stream is clearly inside
      // an account-level UID global-bandwidth bucket (< 750 KB/s across >= 2
      // active workers) and the head chunk is actively making progress. Only
      // hedge on a truly dead/hung socket (0 bytes) or isolated single-socket
      // tail stall while aggregate stream throughput is healthy.
      final inGlobalBucketThrottle =
          current.hasFirstByte &&
          (entry.totalInFlight >= 2 || entry.isNonVipBoost) &&
          aggBps > 0 &&
          aggBps < LocalStreamProxy.accountBucketHedgeSuppressBps;
      if (!current.hasFirstByte ||
          (!inGlobalBucketThrottle && avgBps < entry.effectiveHedgeMinBps)) {
        current.hedged = true;
        entry.hedgeCount++;
        current.triggerHedge();
      }
    });
  }

  void _cancelHeadHedgeTimer() {
    _headHedgeTimer?.cancel();
    _headHedgeTimer = null;
    _armedHedgeIndex = null;
  }

  /// Ramps piece size up from the first chunk, doubling after each full round of
  /// parallel workers. Starting every worker on a full-size piece would split
  /// bandwidth evenly across them and leave the player without contiguous data
  /// until the whole round finishes (e.g. 8 x 4 MB right after a seek).
  int _pieceSizeFor(int index) {
    var size = entry.effectiveFirstChunkSize;
    if (index == 0) return size;
    final full = entry.effectiveChunkSize;
    // Non-VIP pieces are already small and throttled per connection.
    if (entry.isNonVipBoost) return full;
    for (
      var round = index ~/ entry.streamConcurrencyCap;
      round > 0 && size < full;
      round--
    ) {
      size *= 2;
    }
    return min(size, full);
  }

  int reclaimFutureBufferedBytes(int neededBytes) {
    if (neededBytes <= 0 || _nextScheduleIndex <= _nextWriteIndex) return 0;
    var first = _nextScheduleIndex;
    var reclaimed = 0;
    while (first > _nextWriteIndex && reclaimed < neededBytes) {
      final index = first - 1;
      final chunk = _completedChunks.remove(index);
      final inFlight = _inFlightChunks[index];
      if (chunk == null && inFlight == null) break;
      if (chunk != null) {
        cachedBytes = max(0, cachedBytes - chunk.length);
        reclaimed += chunk.length;
      }
      if (inFlight != null) {
        inFlight.reclaimed = true;
        reclaimed += inFlight.expectedBytes;
        inFlight.cancelRacers();
      }
      first = index;
    }
    if (first < _nextScheduleIndex) {
      _nextScheduleIndex = first;
      _nextScheduleOffset = max(reqStart, _nextScheduleOffset - reclaimed);
      _memoryReclaimBlocked = true;
      proxy._recomputeMemoryStats();
    }
    return reclaimed;
  }

  void _pumpWorkers() {
    if (_cancelToken.isCancelled ||
        entry.disposed ||
        _fatalError != null ||
        _memoryReclaimBlocked) {
      return;
    }

    final allowedConcurrency = min(
      entry.streamConcurrencyCap,
      max(1, entry.effectiveConcurrency),
    );
    final windowChunks = proxy.hasCustomMaxBufferedChunks
        ? entry.effectiveMaxBufferedChunks
        : max(entry.effectiveMaxBufferedChunks, allowedConcurrency + 4);

    while (!_cancelToken.isCancelled &&
        !_allScheduled &&
        _nextScheduleIndex < _nextWriteIndex + windowChunks) {
      final idx = _nextScheduleIndex;
      if (_inFlightChunks.containsKey(idx)) break;
      final pieceSize = min(_pieceSizeFor(idx), proxy.maxMemoryBytes);
      final vStart = _nextScheduleOffset;
      final vEnd = min(vStart + pieceSize - 1, reqEnd);
      final len = vEnd - vStart + 1;

      var projected =
          proxy.currentBufferedBytes + proxy._totalActiveInFlightBytes + len;
      if (projected > proxy.maxMemoryBytes) {
        final newest = entry.sessions.lastWhere(
          (session) => session.isOpenEndedStream && !session.isCancelled,
          orElse: () => this,
        );
        if (identical(newest, this)) {
          proxy._reclaimStaleBufferedBytes(
            entry,
            newestSession: this,
            neededBytes: projected - proxy.maxMemoryBytes,
          );
          projected =
              proxy.currentBufferedBytes +
              proxy._totalActiveInFlightBytes +
              len;
        }
        if (projected > proxy.maxMemoryBytes) break;
      }

      // 0ms fast path: check shared cross-session hot block cache first without
      // consuming any network concurrency slot.
      final upStart = vStart + headerOffset;
      final upEnd = vEnd + headerOffset;
      // headCache is already stripped; hot blocks use upstream offsets.
      final head = entry.headCache;
      final hotBytes = head != null && vEnd < head.length
          ? Uint8List.sublistView(head, vStart, vEnd + 1)
          : entry.tryReadHotRange(upStart, upEnd);
      if (hotBytes != null) {
        _nextScheduleIndex++;
        _nextScheduleOffset = vEnd + 1;
        _completedChunks[idx] = hotBytes;
        cachedBytes += hotBytes.length;
        proxy._recomputeMemoryStats();
        _signalWaiter();
        continue;
      }

      // Enforce stream-wide global concurrency cap so dual Range probes never
      // double up and trigger upstream 429 storms. A session whose very next
      // chunk is not even in flight may borrow one extra slot: FFmpeg keeps the
      // old connection open until the new Range response arrives, so after a
      // seek the old session would otherwise starve the request replacing it.
      final slotLimit = idx == _nextWriteIndex
          ? allowedConcurrency + 1
          : allowedConcurrency;
      if (entry.totalInFlight >= slotLimit) {
        break;
      }

      _nextScheduleIndex++;
      _nextScheduleOffset = vEnd + 1;
      inFlightCount++;
      entry.totalInFlight++;
      _inFlightBytes += len;
      proxy._recomputeMemoryStats();
      unawaited(_downloadChunk(idx, upStart, upEnd, len));
    }
  }

  void _finishChunk(
    int index,
    int expectedLen, {
    _InFlightChunkState? tracker,
  }) {
    inFlightCount--;
    if (entry.totalInFlight > 0) entry.totalInFlight--;
    _inFlightBytes -= expectedLen;
    if (tracker == null || identical(_inFlightChunks[index], tracker)) {
      _inFlightChunks.remove(index);
    }
    proxy._recomputeMemoryStats();
  }

  Future<void> _downloadChunk(
    int index,
    int upstreamStart,
    int upstreamEnd,
    int expectedLen,
  ) async {
    final startedMs = DateTime.now().millisecondsSinceEpoch;
    final fetchFuture = _fetchChunkWithHedging(
      index,
      upstreamStart,
      upstreamEnd,
      expectedLen,
    );
    final tracker = _inFlightChunks[index];
    final Uint8List data;
    try {
      data = await fetchFuture;
    } on _CancelledException {
      final reclaimed = tracker?.reclaimed ?? false;
      _finishChunk(index, expectedLen, tracker: tracker);
      if (!reclaimed || !_memoryReclaimBlocked) _signalWaiter();
      entry.notifySessionsToPump();
      return;
    } catch (err) {
      _finishChunk(index, expectedLen, tracker: tracker);
      if (!_cancelToken.isCancelled) {
        _fatalError = err;
        cancel(_RangeEnd.fatal);
      }
      entry.notifySessionsToPump();
      return;
    }
    if (_cancelToken.isCancelled || entry.disposed) {
      _finishChunk(index, expectedLen, tracker: tracker);
      entry.notifySessionsToPump();
      return;
    }

    // A reclaimed request can finish after its cancellation raced the upstream
    // response. Drop it before it can repopulate the window or evict a newer
    // request that reused the same chunk index.
    if (tracker == null ||
        tracker.reclaimed ||
        !identical(_inFlightChunks[index], tracker) ||
        index >= _nextScheduleIndex) {
      _finishChunk(index, expectedLen, tracker: tracker);
      entry.notifySessionsToPump();
      return;
    }

    // Transfer the reservation to the completed window before pumping peers.
    _completedChunks[index] = data;
    cachedBytes += data.length;
    _finishChunk(index, expectedLen, tracker: tracker);
    final elapsedMs = max(1, DateTime.now().millisecondsSinceEpoch - startedMs);

    // Adaptive slow single-connection detection: if VIP tier is unknown and
    // chunk 0 measures < 500 KB/s per connection, automatically switch
    // remaining chunks into non-VIP high-concurrency 512 KB sprint mode!
    if (index == 0 &&
        entry.isVipAccount == null &&
        !entry.isNonVipBoost &&
        data.length >= 64 * 1024 &&
        elapsedMs >= 150) {
      final singleConnBps = data.length * 1000.0 / elapsedMs;
      if (singleConnBps < LocalStreamProxy.adaptiveSlowSingleConnThresholdBps) {
        entry.activateNonVipBoost(
          allowChunkResize: !proxy.hasCustomChunkSize,
          allowConcurrencyBoost: !proxy.hasCustomMaxConcurrency,
          allowWindowBoost: !proxy.hasCustomMaxBufferedChunks,
          allowHedgeRelax: !proxy.hasCustomHedgeConfig,
        );
      }
    }

    entry.putHotBlock(upstreamStart, data);
    entry.recordChunkSuccess(data.length);
    _signalWaiter();
    _pumpWorkers();
    entry.notifySessionsToPump();
  }

  void _resumeAfterReclaimIfReady() {
    if (_memoryReclaimBlocked && _nextWriteIndex >= _nextScheduleIndex) {
      _memoryReclaimBlocked = false;
    }
  }

  /// Wraps [_fetchChunkWithRetry] with Head-of-Line slow/stall hedging: if the
  /// head chunk stalls longer than [LocalStreamProxy.hedgeDelay] at less than
  /// [LocalStreamProxy.hedgeMinBytesPerSecond], races a backup Range request
  /// (preferring an alternate mirror or fresh connection) and cancels the loser.
  Future<Uint8List> _fetchChunkWithHedging(
    int index,
    int upstreamStart,
    int upstreamEnd,
    int expectedLen,
  ) async {
    final race = Completer<Uint8List>();
    final primaryCancel = _CancellationToken();
    _CancellationToken? hedgeCancel;
    var activeRacers = 1;
    Object? lastErr;
    int? primaryMirrorIndex;

    void cancelRacers() {
      primaryCancel.cancel();
      hedgeCancel?.cancel();
    }

    _cancelToken.addListener(cancelRacers);

    late final _InFlightChunkState tracker;
    tracker = _InFlightChunkState(
      index: index,
      startedMs: DateTime.now().millisecondsSinceEpoch,
      expectedBytes: expectedLen,
      cancelRacers: cancelRacers,
      triggerHedge: () {
        if (race.isCompleted || _cancelToken.isCancelled || entry.disposed) {
          return;
        }
        final hc = _CancellationToken();
        hedgeCancel = hc;
        activeRacers++;
        final avoid = primaryMirrorIndex != null ? {primaryMirrorIndex!} : null;
        unawaited(
          _fetchChunkWithRetry(
                upstreamStart,
                upstreamEnd,
                expectedLen,
                racerCancel: hc,
                initialAvoidMirrors: avoid,
              )
              .then((bytes) {
                if (!race.isCompleted) {
                  primaryCancel.cancel();
                  race.complete(bytes);
                }
              })
              .catchError((Object err) {
                activeRacers--;
                if (err is! _CancelledException) {
                  lastErr ??= err;
                }
                if (activeRacers <= 0 && !race.isCompleted) {
                  race.completeError(lastErr ?? const _CancelledException());
                }
              }),
        );
      },
    );
    _inFlightChunks[index] = tracker;

    unawaited(
      _fetchChunkWithRetry(
            upstreamStart,
            upstreamEnd,
            expectedLen,
            racerCancel: primaryCancel,
            onMirrorChosen: (mIdx) => primaryMirrorIndex = mIdx,
            onBytesProgress: (bytes) {
              tracker.hasFirstByte = true;
              tracker.receivedBytes += bytes;
            },
          )
          .then((bytes) {
            if (!race.isCompleted) {
              hedgeCancel?.cancel();
              race.complete(bytes);
            }
          })
          .catchError((Object err) {
            activeRacers--;
            if (err is! _CancelledException) {
              lastErr ??= err;
            }
            if (activeRacers <= 0 && !race.isCompleted) {
              race.completeError(lastErr ?? const _CancelledException());
            }
          }),
    );

    try {
      return await race.future;
    } finally {
      _cancelToken.removeListener(cancelRacers);
      cancelRacers();
    }
  }

  Future<Uint8List> _fetchChunkWithRetry(
    int upstreamStart,
    int upstreamEnd,
    int expectedLen, {
    _CancellationToken? racerCancel,
    Set<int>? initialAvoidMirrors,
    void Function(int mirrorIndex)? onMirrorChosen,
    void Function(int deltaBytes)? onBytesProgress,
  }) async {
    bool isAborted() =>
        _cancelToken.isCancelled ||
        (racerCancel?.isCancelled ?? false) ||
        entry.disposed;

    final effectiveCancel = _CancellationToken();
    void propagateCancel() => effectiveCancel.cancel();
    _cancelToken.addListener(propagateCancel);
    racerCancel?.addListener(propagateCancel);

    Object? lastError;
    final avoidMirrors = <int>{...?initialAvoidMirrors};
    try {
      for (var attempt = 0; attempt <= proxy.maxChunkRetries; attempt++) {
        if (isAborted()) {
          throw const _CancelledException();
        }
        if (attempt > 0) {
          final hasHealthyAlt =
              entry.hasMultipleMirrors && entry.hasHealthyAlternate;
          // Immediate switch if another mirror CDN is healthy; exponential wait otherwise.
          final backoffMs = hasHealthyAlt
              ? min(250, 50 * attempt)
              : min(3000, 250 * (1 << (attempt - 1)));
          await Future<void>.delayed(Duration(milliseconds: backoffMs));
          if (isAborted()) {
            throw const _CancelledException();
          }
        }

        final lease = entry.acquireMirrorForAttempt(avoidIndices: avoidMirrors);
        final mirror = lease.mirror;
        final mirrorIdx = lease.index;
        onMirrorChosen?.call(mirrorIdx);
        final startedMs = DateTime.now().millisecondsSinceEpoch;
        HttpClientRequest? activeReq;
        StreamSubscription<List<int>>? sub;
        Completer<void>? activeDone;

        void onEffectiveCancelled() {
          if (activeDone != null && !activeDone.isCompleted) {
            activeDone.completeError(const _CancelledException());
          }
          if (sub != null) {
            _activeSubs.remove(sub);
            unawaited(sub.cancel());
          }
          if (activeReq != null) {
            _activeRequests.remove(activeReq);
            try {
              activeReq.abort();
            } catch (_) {}
          }
        }

        effectiveCancel.addListener(onEffectiveCancelled);
        try {
          final targetOverride = (attempt == 0 && mirror.resolvedUrl != null)
              ? mirror.resolvedUrl.toString()
              : mirror.url;
          final opened = await proxy._openUpstreamWithRedirects(
            entry,
            extraHeaders: {'Range': 'bytes=$upstreamStart-$upstreamEnd'},
            cancelToken: effectiveCancel,
            activeRequests: _activeRequests,
            preferResolvedUrl: attempt == 0 && entry.resolvedUrl != null,
            targetUrlOverride: targetOverride,
          );
          activeReq = opened.request;
          final res = opened.response;

          // Hard non-retryable auth / missing resource errors.
          if (res.statusCode == HttpStatus.notFound ||
              res.statusCode == HttpStatus.gone ||
              res.statusCode == HttpStatus.unauthorized) {
            LocalStreamProxy._abortSilently(activeReq, res);
            _activeRequests.remove(activeReq);
            if (mirror.resolvedUrl != null && attempt == 0) {
              mirror.resolvedUrl = null;
              lastError = _NonRetryableUpstreamException(res.statusCode);
              continue;
            }
            if (entry.hasMultipleMirrors) {
              mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
              avoidMirrors.add(mirrorIdx);
              if (entry.hasHealthyAlternate) {
                lastError = _NonRetryableUpstreamException(res.statusCode);
                continue;
              }
            }
            throw _NonRetryableUpstreamException(res.statusCode);
          }

          // Concurrency throttle / risk-control responses (403 / 429 / 503 / 502):
          // isolate failing mirror immediately & rate-limit pool backoff (3s cooldown).
          if (res.statusCode == HttpStatus.forbidden ||
              res.statusCode == HttpStatus.tooManyRequests ||
              res.statusCode == HttpStatus.serviceUnavailable ||
              res.statusCode == HttpStatus.badGateway) {
            final status = res.statusCode;
            LocalStreamProxy._abortSilently(activeReq, res);
            _activeRequests.remove(activeReq);
            mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
            avoidMirrors.add(mirrorIdx);
            if (mirror.resolvedUrl != null && status == HttpStatus.forbidden) {
              mirror.resolvedUrl = null;
            }
            if (!entry.hasMultipleMirrors || !entry.hasHealthyAlternate) {
              entry.backOffConcurrency();
            }
            lastError = _NonRetryableUpstreamException(status);
            continue;
          }

          if (res.statusCode != HttpStatus.partialContent &&
              !(res.statusCode == HttpStatus.ok && upstreamStart == 0)) {
            LocalStreamProxy._abortSilently(activeReq, res);
            _activeRequests.remove(activeReq);
            throw HttpException(
              'Unexpected status ${res.statusCode} for range $upstreamStart-$upstreamEnd',
            );
          }

          // Reject text/html or application/json error pages even if upstream returned 200/206.
          final respCt = res.headers.value(HttpHeaders.contentTypeHeader);
          if (LocalStreamProxy._isErrorContentType(respCt)) {
            LocalStreamProxy._abortSilently(activeReq, res);
            _activeRequests.remove(activeReq);
            mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
            avoidMirrors.add(mirrorIdx);
            if (!entry.hasMultipleMirrors || !entry.hasHealthyAlternate) {
              entry.backOffConcurrency();
            }
            throw HttpException(
              'Rejected non-media Content-Type ($respCt) for range $upstreamStart-$upstreamEnd',
            );
          }

          // Verify Content-Range start matches requested upstreamStart when 206.
          if (res.statusCode == HttpStatus.partialContent) {
            final crStart = LocalStreamProxy._parseContentRangeStart(
              res.headers.value(HttpHeaders.contentRangeHeader),
            );
            if (crStart != null && crStart != upstreamStart) {
              LocalStreamProxy._abortSilently(activeReq, res);
              _activeRequests.remove(activeReq);
              throw HttpException(
                'Mismatched Content-Range start $crStart != $upstreamStart',
              );
            }
          }

          if (opened.finalUri.toString() != mirror.url) {
            mirror.resolvedUrl = opened.finalUri;
          }

          final exactContentLength =
              res.contentLength <= expectedLen &&
              (res.contentLength >= 0 ||
                  res.statusCode == HttpStatus.partialContent);
          final buffer = Uint8List(expectedLen);
          var offset = 0;
          var streamEndedNormally = false;
          final done = Completer<void>();
          activeDone = done;
          Timer? idleTimer;

          void resetIdleTimer() {
            idleTimer?.cancel();
            idleTimer = Timer(proxy.idleChunkTimeout, () {
              if (!done.isCompleted) {
                done.completeError(
                  TimeoutException(
                    'Chunk idle stall > ${proxy.idleChunkTimeout.inSeconds}s',
                  ),
                );
              }
            });
          }

          try {
            resetIdleTimer();
            sub = res.listen(
              (piece) {
                if (isAborted()) {
                  if (!done.isCompleted) {
                    done.completeError(const _CancelledException());
                  }
                  return;
                }
                if (piece.isEmpty) return;
                resetIdleTimer();
                entry.speedMeter.record(piece.length);
                onBytesProgress?.call(piece.length);
                final remaining = expectedLen - offset;
                if (remaining > 0) {
                  final toCopy = piece.length <= remaining
                      ? piece.length
                      : remaining;
                  buffer.setRange(offset, offset + toCopy, piece, 0);
                  offset += toCopy;
                }
                // CRITICAL Keep-Alive fix: for exact 206 Range responses
                // (Content-Length == expectedLen), wait for natural `onDone`
                // instead of completing in `onData` + calling `sub.cancel()`,
                // so Dart's HttpClient returns the TLS socket to the Keep-Alive
                // pool instead of destroying and re-handshaking every chunk!
                if (!exactContentLength &&
                    offset >= expectedLen &&
                    !done.isCompleted) {
                  done.complete();
                }
              },
              onDone: () {
                streamEndedNormally = true;
                if (!done.isCompleted) done.complete();
              },
              onError: (Object e) {
                if (!done.isCompleted) done.completeError(e);
              },
              cancelOnError: true,
            );
            _activeSubs.add(sub);

            await done.future.timeout(proxy.chunkTimeout);
          } finally {
            idleTimer?.cancel();
          }

          _activeSubs.remove(sub);
          if (!streamEndedNormally) {
            await sub.cancel();
          }
          _activeRequests.remove(activeReq);

          if (offset < expectedLen) {
            mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
            avoidMirrors.add(mirrorIdx);
            throw HttpException(
              'Truncated chunk $upstreamStart-$upstreamEnd: got $offset/$expectedLen bytes',
            );
          }
          mirror.markSuccess(DateTime.now().millisecondsSinceEpoch - startedMs);
          return buffer;
        } on _CancelledException {
          if (sub != null) {
            _activeSubs.remove(sub);
            unawaited(sub.cancel());
          }
          if (activeReq != null) {
            _activeRequests.remove(activeReq);
            try {
              activeReq.abort();
            } catch (_) {}
          }
          rethrow;
        } on _NonRetryableUpstreamException {
          rethrow;
        } catch (e) {
          if (sub != null) {
            _activeSubs.remove(sub);
            unawaited(sub.cancel());
          }
          if (activeReq != null) {
            _activeRequests.remove(activeReq);
            try {
              activeReq.abort();
            } catch (_) {}
          }
          if (isAborted()) {
            throw const _CancelledException();
          }
          mirror.markFailure(DateTime.now().millisecondsSinceEpoch);
          avoidMirrors.add(mirrorIdx);
          lastError = e;
        } finally {
          effectiveCancel.removeListener(onEffectiveCancelled);
          entry.releaseMirror(mirror);
        }
      }

      throw lastError ?? const HttpException('Failed to download range chunk');
    } finally {
      _cancelToken.removeListener(propagateCancel);
      racerCancel?.removeListener(propagateCancel);
    }
  }

  void cancel([_RangeEnd reason = _RangeEnd.clientCancelled]) {
    if (_cancelToken.isCancelled) return;
    _end = reason;
    _cancelHeadHedgeTimer();
    _cancelToken.cancel();

    for (final sub in _activeSubs.toList()) {
      unawaited(sub.cancel());
    }
    _activeSubs.clear();

    for (final req in _activeRequests.toList()) {
      try {
        req.abort();
      } catch (_) {}
    }
    _activeRequests.clear();

    _inFlightChunks.clear();
    _completedChunks.clear();
    cachedBytes = 0;
    proxy._recomputeMemoryStats();
    _signalWaiter();
  }

  void _signalWaiter() {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete();
    }
  }

  Future<void> _waitForSignal() {
    _waiter ??= Completer<void>();
    return _waiter!.future;
  }
}

class _LanRelay {
  _LanRelay(this.server, this.host, this.token, this.entry, this.ownsStream);

  final HttpServer server;
  final String host, token;
  final _RegisteredStream entry;
  final bool ownsStream;

  // Never accept client-supplied upstream URLs with the stream's private headers.
  final targets = <(String, String), String>{};
  int _nextId = 0;

  // Keep one previous window for in-flight requests as live playlists refresh.
  final _windows = <String, Queue<List<(String, String)>>>{};

  String Function(String, String) beginPlaylist(String playlist) {
    final windows = _windows.putIfAbsent(playlist, Queue.new);
    if (windows.length == 2) {
      for (final key in windows.removeFirst()) {
        targets.remove(key);
      }
    }
    final current = <(String, String)>[];
    windows.add(current);
    return (path, url) {
      final id = (++_nextId).toString();
      current.add((path, id));
      targets[(path, id)] = url;
      return id;
    };
  }

  bool allows(Uri uri) {
    final candidate = switch (uri.pathSegments) {
      ['s', final id] || ['s', final id, _] => id,
      ['hls.m3u8'] ||
      ['hls', 'seg'] ||
      ['stream.mp4'] => uri.queryParameters['token'],
      _ => null,
    };
    if (candidate == null || candidate.length != token.length) return false;
    var difference = 0;
    for (var i = 0; i < token.length; i++) {
      difference |= candidate.codeUnitAt(i) ^ token.codeUnitAt(i);
    }
    return difference == 0;
  }
}
