import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../utils/doh_resolver.dart';
import '../utils/http_client.dart' as cupo_http;

/// Live telemetry snapshot for a registered [LocalStreamProxy] stream.
class ProxyStreamStats {
  const ProxyStreamStats({
    required this.bytesPerSecond,
    required this.activeWorkers,
    required this.bufferedBytes,
    required this.totalBytes,
    this.effectiveConcurrency = 0,
    this.maxConcurrency = 0,
    this.hotCacheBytes = 0,
    this.hotCacheHits = 0,
    this.hlsCacheBytes = 0,
    this.hlsCacheHits = 0,
    this.isNonVipBoost = false,
    this.strippedPrefixBytes = 0,
    this.doviProfile,
    this.container,
  });

  final double bytesPerSecond;
  final int activeWorkers;
  final int bufferedBytes;
  final int totalBytes;
  final int effectiveConcurrency;
  final int maxConcurrency;
  final int hotCacheBytes;
  final int hotCacheHits;
  final int hlsCacheBytes;
  final int hlsCacheHits;
  final bool isNonVipBoost;
  final int strippedPrefixBytes;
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
    int? maxBufferedChunks,
    int? maxMemoryBytes,
    int? hotCacheMaxBytes,
    int? hlsCacheMaxBytes,
    this.hlsPrefetchCount = defaultHlsPrefetchCount,
    this.backoffCooldown = defaultBackoffCooldown,
    this.aimdRecoveryChunks = defaultAimdRecoveryChunks,
    Duration? hedgeDelay,
    double? hedgeMinBytesPerSecond,
    this.maxRedirects = 6,
    this.maxChunkRetries = 4,
    this.connectTimeout = const Duration(seconds: 12),
    this.idleChunkTimeout = defaultIdleChunkTimeout,
    this.chunkTimeout = defaultMaxChunkWallTimeout,
    this.probeReadBytes = defaultProbeReadBytes,
    DohResolver? dohResolver,
  })  : hasCustomFirstChunkSize = firstChunkSize != null,
        hasCustomChunkSize = chunkSize != null,
        hasCustomMaxConcurrency = maxConcurrency != null,
        hasCustomMaxBufferedChunks = maxBufferedChunks != null,
        hasCustomHedgeConfig =
            hedgeDelay != null || hedgeMinBytesPerSecond != null,
        firstChunkSize = firstChunkSize ?? defaultFirstChunkSize,
        chunkSize = chunkSize ??
            (_isDesktopPlatform ? desktopDefaultChunkSize : defaultChunkSize),
        maxConcurrency = maxConcurrency ?? defaultMaxConcurrency,
        nonVipConcurrency = nonVipConcurrency ??
            (_isDesktopPlatform
                ? defaultNonVipDesktopConcurrency
                : defaultNonVipMobileConcurrency),
        maxBufferedChunks = maxBufferedChunks ?? defaultMaxBufferedChunks,
        maxMemoryBytes = maxMemoryBytes ??
            (_isDesktopPlatform
                ? desktopDefaultMaxMemoryBytes
                : defaultMaxMemoryBytes),
        hotCacheMaxBytes = hotCacheMaxBytes ??
            (_isDesktopPlatform
                ? desktopHotCacheMaxBytes
                : defaultHotCacheMaxBytes),
        hlsCacheMaxBytes = hlsCacheMaxBytes ??
            (_isDesktopPlatform
                ? desktopHlsCacheMaxBytes
                : defaultHlsCacheMaxBytes),
        hedgeDelay = hedgeDelay ?? defaultHedgeDelay,
        hedgeMinBytesPerSecond =
            hedgeMinBytesPerSecond ?? defaultHedgeMinBytesPerSecond,
        dohResolver = dohResolver ?? DohResolver(),
        assert(multiMirrorConcurrency > 0),
        assert(probeReadBytes > 0),
        assert(aimdRecoveryChunks > 0),
        assert(hlsPrefetchCount >= 0) {
    assert(this.firstChunkSize > 0);
    assert(this.chunkSize > 0);
    assert(this.maxConcurrency > 0);
    assert(this.nonVipConcurrency > 0);
    assert(this.maxBufferedChunks > 0);
    assert(this.maxMemoryBytes > 0);
    assert(this.hotCacheMaxBytes >= 0);
    assert(this.hlsCacheMaxBytes >= 0);
  }

  static bool get _isDesktopPlatform =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  static const int defaultFirstChunkSize = 512 * 1024; // 512 KB VIP first-frame sprint
  static const int defaultChunkSize = 2 * 1024 * 1024; // 2 MB VIP piece (mobile)
  static const int desktopDefaultChunkSize = 4 * 1024 * 1024; // 4 MB VIP piece (desktop)
  static const int defaultMaxConcurrency = 8; // 8 parallel TCP connections (VIP single host)
  static const int defaultMultiMirrorConcurrency = 16; // 16 parallel across CDN mirrors
  static const int defaultMaxBufferedChunks = 24; // sliding-window chunks (VIP)
  static const int defaultMaxMemoryBytes = 32 * 1024 * 1024; // 32 MB mobile cap
  static const int desktopDefaultMaxMemoryBytes = 64 * 1024 * 1024; // 64 MB desktop cap
  static const int defaultHotCacheMaxBytes = 16 * 1024 * 1024; // 16 MB shared hot cache (mobile)
  static const int desktopHotCacheMaxBytes = 24 * 1024 * 1024; // 24 MB shared hot cache (desktop)
  static const int defaultHlsCacheMaxBytes = 16 * 1024 * 1024; // 16 MB HLS TS cache (mobile)
  static const int desktopHlsCacheMaxBytes = 24 * 1024 * 1024; // 24 MB HLS TS cache (desktop)
  static const int defaultHlsPrefetchCount = 4; // 4 parallel look-ahead TS segments
  static const int defaultProbeReadBytes = 64 * 1024; // 64 KB initial probe + camouflage scan
  static const Duration defaultBackoffCooldown = Duration(seconds: 3);
  static const int defaultAimdRecoveryChunks = 4;
  static const Duration defaultHedgeDelay = Duration(milliseconds: 2800);
  static const double defaultHedgeMinBytesPerSecond = 180 * 1024.0; // 180 KB/s (VIP)
  static const Duration defaultIdleChunkTimeout = Duration(seconds: 8);
  static const Duration defaultMaxChunkWallTimeout = Duration(seconds: 60);

  // Non-VIP high-concurrency small-chunk sprint tier (aligned with PG/TVBox):
  // beats per-connection 100-200 KB/s throttling without tripping chunk timeouts.
  static const int defaultNonVipFirstChunkSize = 256 * 1024; // 256 KB instant first frame
  static const int defaultNonVipChunkSize = 512 * 1024; // 512 KB (~3.4s @ 150 KB/s)
  static const int defaultNonVipDesktopConcurrency = 24; // 24 parallel workers on PC
  static const int defaultNonVipMobileConcurrency = 16; // 16 parallel workers on mobile
  static const int defaultNonVipMaxBufferedChunks = 56; // 56-chunk sliding window
  static const Duration defaultNonVipHedgeDelay = Duration(milliseconds: 3000);
  static const double defaultNonVipHedgeMinBytesPerSecond = 45 * 1024.0; // 45 KB/s
  static const double adaptiveSlowSingleConnThresholdBps = 500 * 1024.0; // <500 KB/s -> auto boost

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
  final int maxBufferedChunks;
  final int maxMemoryBytes;
  final int hotCacheMaxBytes;
  final int hlsCacheMaxBytes;
  final int hlsPrefetchCount;
  final Duration backoffCooldown;
  final int aimdRecoveryChunks;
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

  HttpServer? _server;
  Future<HttpServer>? _startFuture;
  HttpClient? _client;
  bool _disposed = false;

  int _currentBufferedBytes = 0;
  int _peakBufferedBytes = 0;

  bool get isRunning => _server != null && !_disposed;
  int? get port => _server?.port;
  int get currentBufferedBytes => _currentBufferedBytes;
  int get peakBufferedBytes => _peakBufferedBytes;

  /// Returns true when [url] points to an HLS / DASH playlist (including
  /// Baidu Netdisk `/api/streaming?...&type=M3U8_*`) that should never be
  /// split into fixed byte-range segments.
  static bool isPlaylistUrl(String url) {
    final uri = Uri.tryParse(url);
    final path = (uri?.path ?? url).toLowerCase();
    if (path.endsWith('.m3u8') || path.endsWith('.mpd')) return true;
    if (path.contains('/api/streaming') &&
        url.toLowerCase().contains('m3u8')) {
      return true;
    }
    return false;
  }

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
    List<String>? outSegmentUrls,
  }) {
    final rawLines = content.replaceAll('\r\n', '\n').split('\n');
    final lines = _stripLeadingAdBlock(rawLines);
    final out = <String>[];
    var nextLineIsSubPlaylist = false;

    String buildLocalUrl(String path, String targetUrl) {
      final encoded = base64Url.encode(utf8.encode(targetUrl));
      return Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: path,
        queryParameters: {'token': token, 'u': encoded},
      ).toString();
    }

    String resolveTarget(String rawRef) =>
        baseUri.resolve(rawRef.trim()).toString();

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        out.add(rawLine);
        continue;
      }

      if (line.startsWith('#')) {
        if (line.startsWith('#EXT-X-STREAM-INF')) {
          nextLineIsSubPlaylist = true;
          out.add(rawLine);
          continue;
        }
        if (line.startsWith('#EXT-X-KEY') ||
            line.startsWith('#EXT-X-MAP') ||
            line.startsWith('#EXT-X-MEDIA')) {
          final isMediaPlaylistAttr = line.startsWith('#EXT-X-MEDIA');
          final rewrittenTag = line.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'),
            (m) {
              final ref = m.group(1) ?? '';
              if (ref.isEmpty) return m.group(0)!;
              final abs = resolveTarget(ref);
              final route =
                  (isMediaPlaylistAttr || isPlaylistUrl(abs)) ? '/hls.m3u8' : '/hls/seg';
              return 'URI="${buildLocalUrl(route, abs)}"';
            },
          );
          out.add(rewrittenTag);
          continue;
        }
        out.add(rawLine);
        continue;
      }

      final absUrl = resolveTarget(line);
      final isSub = nextLineIsSubPlaylist || isPlaylistUrl(absUrl);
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
    final discIdx =
        lines.indexWhere((l) => l.trim() == '#EXT-X-DISCONTINUITY');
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
          if (t.startsWith('#EXTINF') ||
              t.startsWith('#EXT-X-BYTERANGE') ||
              !t.startsWith('#')) {
            skipping = true;
            continue;
          }
          if (skipping) continue;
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
        final boxSize = (bytes[i] << 24) |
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
    if (bytes.length < 16) return null;

    int? codecEntryFallback;

    // 1. Scan ISO BMFF `dvcC` / `dvvC` boxes and `dvh1` / `dvhe` sample entries.
    final boxLimit = bytes.length - 12;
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
        final boxSize = (bytes[i] << 24) |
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
            return profile;
          }
        }
      }

      // `dvh1` (0x64 76 68 31) or `dvhe` (0x64 76 68 65) sample entry fallback
      if (codecEntryFallback == null &&
          b4 == 0x64 &&
          b5 == 0x76 &&
          b6 == 0x68 &&
          (b7 == 0x31 || b7 == 0x65)) {
        final boxSize = (bytes[i] << 24) |
            (bytes[i + 1] << 16) |
            (bytes[i + 2] << 8) |
            bytes[i + 3];
        if (boxSize >= 86 && boxSize <= 2048) {
          codecEntryFallback = 5;
        }
      }

      // 2. Matroska BlockAddIDExtraData (`0x41 0xED`) holding DOVIDecoderConfigurationRecord
      if (bytes[i] == 0x41 && bytes[i + 1] == 0xED && i + 8 <= bytes.length) {
        final vint = bytes[i + 2];
        if ((vint & 0x80) != 0) {
          final len = vint & 0x7F;
          final rec = i + 3;
          if (len >= 5 &&
              len <= 36 &&
              rec + 4 <= bytes.length &&
              bytes[rec] == 1 &&
              bytes[rec + 1] == 0) {
            final profile = (bytes[rec + 2] >> 1) & 0x7F;
            if (profile >= 4 && profile <= 20) {
              return profile;
            }
          }
        }
      }
    }

    return codecEntryFallback;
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
      bytes.sublist(start + 4, scanEnd).map((c) => (c >= 32 && c < 127) ? c : 0),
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

  Future<HttpServer> _startServer() async {
    final maxNeededConn = max(
      max(maxConcurrency, multiMirrorConcurrency),
      nonVipConcurrency,
    );
    final client = HttpClient()
      ..autoUncompress = false
      ..maxConnectionsPerHost = max(maxNeededConn * 2, 64)
      ..connectionTimeout = connectTimeout
      ..idleTimeout = const Duration(seconds: 30);
    dohResolver.configureDirectHttpClient(client, directAll: true);
    _client = client;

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
    final isBaiduPcs = lowerPrimary.contains('baidupcs.com') ||
        lowerPrimary.contains('pcs.baidu.com');
    final isMultiMirror = uniqueMirrors.length > 1;
    final startNonVipBoost = isVip == false && !isPlaylistUrl(upstreamUrl);

    final baseCap = (isMultiMirror || isBaiduPcs)
        ? max(maxConcurrency, multiMirrorConcurrency)
        : maxConcurrency;
    final targetCap = startNonVipBoost
        ? max(baseCap, nonVipConcurrency)
        : baseCap;
    final streamFirstChunk = (startNonVipBoost && !hasCustomFirstChunkSize)
        ? defaultNonVipFirstChunkSize
        : firstChunkSize;
    final streamChunkSize = (startNonVipBoost && !hasCustomChunkSize)
        ? defaultNonVipChunkSize
        : chunkSize;
    final streamWindowChunks = (startNonVipBoost && !hasCustomMaxBufferedChunks)
        ? max(maxBufferedChunks, defaultNonVipMaxBufferedChunks)
        : maxBufferedChunks;
    final streamHedgeDelay = (startNonVipBoost && !hasCustomHedgeConfig)
        ? defaultNonVipHedgeDelay
        : hedgeDelay;
    final streamHedgeMinBps = (startNonVipBoost && !hasCustomHedgeConfig)
        ? defaultNonVipHedgeMinBytesPerSecond
        : hedgeMinBytesPerSecond;

    _streams[token] = _RegisteredStream(
      token: token,
      upstreamUrl: upstreamUrl,
      mirrorUrls: uniqueMirrors,
      initialHeaders: headers,
      streamConcurrencyCap: targetCap,
      nonVipTargetConcurrency: max(baseCap, nonVipConcurrency),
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
    );
    if (isPlaylistUrl(upstreamUrl) &&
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

  /// Ensures the loopback server is listening and wraps an upstream image URL
  /// behind `/img` so `CachedNetworkImage` transparently benefits from
  /// [dohResolver] Fake-IP/WAF bypass and custom Referer headers.
  Future<String> registerImageUrl(
    String upstreamUrl, {
    String? referer,
  }) async {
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
      hotCacheBytes: entry.hotCacheBytes,
      hotCacheHits: entry.hotCacheHits,
      hlsCacheBytes: entry.hlsCacheBytes,
      hlsCacheHits: entry.hlsCacheHits,
      isNonVipBoost: entry.isNonVipBoost,
      strippedPrefixBytes: entry.meta?.headerOffset ?? 0,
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
    final entries = _streams.values.toList();
    _streams.clear();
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
    var total = 0;
    for (final entry in _streams.values) {
      for (final session in entry.sessions) {
        total += session.cachedBytes;
      }
    }
    _currentBufferedBytes = total;
    if (total > _peakBufferedBytes) {
      _peakBufferedBytes = total;
    }
  }

  // ---------------------------------------------------------------------------
  // Request Routing
  // ---------------------------------------------------------------------------

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    response.bufferOutput = false;

    try {
      final segments = request.uri.pathSegments;
      if (segments.length == 1 && segments[0] == 'img') {
        await _handleImagePassthrough(request);
        return;
      }

      if (segments.length == 1 && segments[0] == 'hls.m3u8') {
        final token = (request.uri.queryParameters['token'] ?? '').trim();
        final entry = token.isEmpty ? null : _streams[token];
        if (entry == null || entry.disposed) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        final encodedTarget = (request.uri.queryParameters['u'] ?? '').trim();
        final targetUrl = encodedTarget.isNotEmpty
            ? _decodeBase64Url(encodedTarget)
            : entry.upstreamUrl;
        if (targetUrl == null) {
          response.statusCode = HttpStatus.badRequest;
          await response.close();
          return;
        }
        await _serveHlsPlaylist(request, entry, targetUrl);
        return;
      }

      if (segments.length == 2 && segments[0] == 'hls' && segments[1] == 'seg') {
        final token = (request.uri.queryParameters['token'] ?? '').trim();
        final entry = token.isEmpty ? null : _streams[token];
        final encodedSeg = (request.uri.queryParameters['u'] ?? '').trim();
        final segUrl = encodedSeg.isEmpty ? null : _decodeBase64Url(encodedSeg);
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

      final entry = _streams[token];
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

      final meta = await _probeUpstream(entry);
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
      if (meta.contentType.toLowerCase().contains('mpegurl') ||
          isPlaylistUrl(entry.upstreamUrl)) {
        await _serveHlsPlaylist(request, entry, entry.upstreamUrl);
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

  // ---------------------------------------------------------------------------
  // Upstream Probe (Range: bytes=0-65535) + Camouflage Prefix Detection
  // ---------------------------------------------------------------------------

  Future<_UpstreamMeta> _probeUpstream(_RegisteredStream entry) {
    final cached = entry.meta;
    if (cached != null) return Future.value(cached);
    return entry.probeFuture ??= _doProbeUpstream(entry).then((meta) {
      // Only cache successful metadata; transient upstream errors should re-probe.
      if (meta.probeErrorStatus == null) {
        entry.meta = meta;
      }
      entry.probeFuture = null;
      return meta;
    }).catchError((Object err) {
      entry.probeFuture = null;
      throw err;
    });
  }

  Future<_UpstreamMeta> _doProbeUpstream(_RegisteredStream entry) async {
    if (isPlaylistUrl(entry.upstreamUrl)) {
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

          if (lowerCt.contains('mpegurl') ||
              isPlaylistUrl(opened.finalUri.toString())) {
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
            final contentRange =
                res.headers.value(HttpHeaders.contentRangeHeader);
            final total = _parseContentRangeTotal(contentRange);
            final sampleBytes = await _readUpTo(res, probeReadBytes);

            if (total != null && total > 0) {
              if (opened.finalUri.toString() != entry.upstreamUrl) {
                entry.resolvedUrl = opened.finalUri;
              }
              if (opened.finalUri.toString() != mirror.url) {
                mirror.resolvedUrl = opened.finalUri;
              }

              final detected = detectCamouflageHeader(sampleBytes);
              final safeOffset = (detected.headerOffset > 0 &&
                      total > detected.headerOffset + 1024)
                  ? detected.headerOffset
                  : 0;
              var effectiveCt = detected.contentType ??
                  (rawCt.toLowerCase().startsWith('image/')
                      ? 'application/octet-stream'
                      : rawCt);

              String? container;
              if (sampleBytes.length > safeOffset) {
                final netView = Uint8List.sublistView(sampleBytes, safeOffset);
                entry.headCache = Uint8List.fromList(netView);
                container = detectContainerFromNetBytes(netView);
              }
              if (container == 'mp4') {
                effectiveCt = 'video/mp4';
              } else if (container == 'mkv' &&
                  effectiveCt == 'application/octet-stream') {
                effectiveCt = 'video/x-matroska';
              }
              if (container != null) {
                entry.container ??= container;
              }

              final detectedDovi = detectDoviProfileFromBytes(sampleBytes);
              if (detectedDovi != null) {
                entry.doviProfile ??= detectedDovi;
              }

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

      return _OpenedUpstream(
        request: req,
        response: res,
        finalUri: currentUri,
      );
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

  Future<void> _serveHlsPlaylist(
    HttpRequest request,
    _RegisteredStream entry,
    String targetUrl,
  ) async {
    final response = request.response;
    final server = _server;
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
      final outputText = entry.needsHlsRewrite
          ? rewriteM3u8Playlist(
              body,
              opened.finalUri,
              token: entry.token,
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
    final isPlainGet = request.method.toUpperCase() == 'GET' &&
        (rangeHeader == null || rangeHeader.trim().isEmpty);

    // Proactively prefetch the next `hlsPrefetchCount` (default 4) TS segments
    // in parallel immediately whenever the player touches segment N.
    if (hlsPrefetchCount > 0 && entry.hlsCacheMaxBytes > 0) {
      _scheduleHlsLookahead(entry, segUrl);
    }

    if (!isPlainGet || entry.hlsCacheMaxBytes <= 0) {
      await _servePassthrough(request, entry, targetUrlOverride: segUrl);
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
          response.headers.set(HttpHeaders.contentTypeHeader, fetched.contentType);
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

    await _servePassthrough(request, entry, targetUrlOverride: segUrl);
  }

  void _scheduleHlsLookahead(_RegisteredStream entry, String currentSegUrl) {
    if (entry.disposed || hlsPrefetchCount <= 0 || entry.hlsCacheMaxBytes <= 0) {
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
              TimeoutException('HLS segment idle stall > ${idleChunkTimeout.inSeconds}s'),
            );
          }
        });
      }

      resetIdle();
      sub = res.listen(
        (piece) {
          if (cancelToken.isCancelled || entry.disposed) {
            if (!done.isCompleted) done.completeError(const _CancelledException());
            return;
          }
          if (piece.isEmpty) return;
          resetIdle();
          entry.speedMeter.record(piece.length);
          if (builder.length + piece.length > maxSegBytes) {
            if (!done.isCompleted) done.completeError(const _CancelledException());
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
      final seg = _CachedHlsSegment(
        bytes: bytes,
        contentType: (ct != null && ct.isNotEmpty) ? ct : 'video/mp2t',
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

      final done = Completer<void>();
      sub = upRes.listen(
        (chunk) {
          if (cancelToken.isCancelled) return;
          entry.speedMeter.record(chunk.length);
          try {
            response.add(chunk);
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
      response.statusCode = isPartial ? HttpStatus.partialContent : HttpStatus.ok;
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
      response.statusCode = isPartial ? HttpStatus.partialContent : HttpStatus.ok;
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
      if (reqEnd + 1 < virtualTotal && requestedBytes >= 64 * 1024) {
        _scheduleHotLookahead(
          entry,
          nextUpstreamStart: upstreamReqEnd + 1,
          upstreamTotal: meta.upstreamContentLength ?? (virtualTotal + meta.headerOffset),
        );
      }
      return;
    }

    final isOpenEndedStream = rawRange == null ||
        rawRange.trim().endsWith('-') ||
        requestedBytes > chunkSize * 2;

    // Allow up to 2 simultaneous open-ended sessions so concurrent header (0-)
    // + EOF moov/Cues probes never cancel each other; only evict stale excess
    // sessions if rapid seeking piles up >= 2 existing open-ended sessions.
    if (isOpenEndedStream) {
      final openEnded =
          entry.sessions.where((s) => s.isOpenEndedStream && !s.isCancelled).toList();
      while (openEnded.length >= 2) {
        final oldest = openEnded.removeAt(0);
        oldest.cancel();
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
    try {
      // Wait for chunk 0 to succeed and pass validation BEFORE committing
      // HTTP 200/206 headers, so upstream failures never send a 0-byte 200 OK.
      await session.ensureFirstChunkReady();
      if (session.isCancelled) {
        return;
      }

      response.statusCode = isPartial ? HttpStatus.partialContent : HttpStatus.ok;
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
      if (!session.isCancelled) {
        await response.close();
      }
    } catch (err) {
      session.cancel();
      if (!headersCommitted) {
        try {
          response.statusCode = (err is _NonRetryableUpstreamException)
              ? err.statusCode
              : HttpStatus.badGateway;
          await response.close();
        } catch (_) {}
      } else {
        try {
          await response.close();
        } catch (_) {}
      }
    } finally {
      session.cancel();
      entry.sessions.remove(session);
      _recomputeMemoryStats();
      entry.notifySessionsToPump();
      // For sequential short Range consumers (e.g. Apple AVPlayer fetching 512KB–2MB
      // slices), proactively warm the next 2 chunks into the shared hot cache so
      // subsequent short Range requests hit memory in <1ms.
      if (!entry.disposed &&
          !isOpenEndedStream &&
          requestedBytes >= 64 * 1024 &&
          reqEnd + 1 < virtualTotal) {
        _scheduleHotLookahead(
          entry,
          nextUpstreamStart: reqEnd + 1 + meta.headerOffset,
          upstreamTotal: meta.upstreamContentLength ??
              (virtualTotal + meta.headerOffset),
        );
      }
    }
  }

  void _scheduleHotLookahead(
    _RegisteredStream entry, {
    required int nextUpstreamStart,
    required int upstreamTotal,
  }) {
    if (entry.disposed || entry.hotCacheMaxBytes <= 0 || hotCacheMaxBytes <= 0) {
      return;
    }
    final firstMissing =
        entry.firstUncoveredOffset(nextUpstreamStart, upstreamTotal - 1);
    if (firstMissing == null || firstMissing >= upstreamTotal) return;
    final prefetchPieceSize =
        min(chunkSize, max(256 * 1024, entry.hotCacheMaxBytes ~/ 4));
    const maxLookaheadPieces = 2;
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
      final exactContentLength =
          res.contentLength >= 0 && res.contentLength <= expectedLen;
      final buffer = Uint8List(expectedLen);
      var offset = 0;
      var streamEndedNormally = false;
      final done = Completer<void>();

      sub = res.listen(
        (piece) {
          if (cancelToken.isCancelled || entry.disposed) {
            if (!done.isCompleted) done.completeError(const _CancelledException());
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
          if (!exactContentLength && offset >= expectedLen && !done.isCompleted) {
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
      if (!cancelToken.isCancelled && !entry.disposed && offset == expectedLen) {
        entry.putHotBlock(upstreamStart, buffer);
        entry.recordChunkSuccess();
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
    final match = RegExp(r'bytes\s+\d+-\d+/(\d+)', caseSensitive: false)
        .firstMatch(header);
    if (match == null) return null;
    return int.tryParse(match.group(1) ?? '');
  }

  static int? _parseContentRangeStart(String? header) {
    if (header == null || header.isEmpty) return null;
    final match = RegExp(r'bytes\s+(\d+)-\d+/(?:\d+|\*)', caseSensitive: false)
        .firstMatch(header);
    if (match == null) return null;
    return int.tryParse(match.group(1) ?? '');
  }

  static ({int start, int end})? _parseByteRange(String header, int total) {
    final match = RegExp(r'bytes\s*=\s*(\d*)\s*-\s*(\d*)', caseSensitive: false)
        .firstMatch(header);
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

  static Future<Uint8List> _readUpTo(
    HttpClientResponse res,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    final exactContentLength =
        res.contentLength >= 0 && res.contentLength <= maxBytes;
    var streamEndedNormally = false;
    final done = Completer<void>();
    late StreamSubscription<List<int>> sub;
    sub = res.listen(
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
      await done.future;
    } finally {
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
  _MirrorState(this.url)
      : host = (Uri.tryParse(url)?.host ?? '').toLowerCase();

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
    ewmaLatencyMs = ewmaLatencyMs == 0 ? sample : (ewmaLatencyMs * 0.7 + sample * 0.3);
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
  _HotBlock({
    required this.start,
    required this.bytes,
    required this.accessSeq,
  }) : end = start + bytes.length - 1;

  final int start;
  final int end;
  final Uint8List bytes;
  int accessSeq;
}

class _CachedHlsSegment {
  const _CachedHlsSegment({
    required this.bytes,
    required this.contentType,
  });

  final Uint8List bytes;
  final String contentType;
}

class _RegisteredStream {
  _RegisteredStream({
    required this.token,
    required this.upstreamUrl,
    required List<String> mirrorUrls,
    required Map<String, String> initialHeaders,
    required this.streamConcurrencyCap,
    required this.nonVipTargetConcurrency,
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
  })  : mirrors = [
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

  final String token;
  final String upstreamUrl;
  final List<_MirrorState> mirrors;
  int streamConcurrencyCap;
  final int nonVipTargetConcurrency;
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
  int hotCacheBytes = 0;
  int hotCacheHits = 0;
  int hlsCacheBytes = 0;
  int hlsCacheHits = 0;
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
      effectiveFirstChunkSize =
          min(effectiveFirstChunkSize, LocalStreamProxy.defaultNonVipFirstChunkSize);
      effectiveChunkSize = LocalStreamProxy.defaultNonVipChunkSize;
    }
    if (allowConcurrencyBoost && nonVipTargetConcurrency > streamConcurrencyCap) {
      streamConcurrencyCap = nonVipTargetConcurrency;
      if (effectiveConcurrency < streamConcurrencyCap) {
        effectiveConcurrency = streamConcurrencyCap;
      }
    }
    if (allowWindowBoost) {
      effectiveMaxBufferedChunks = max(
        effectiveMaxBufferedChunks,
        LocalStreamProxy.defaultNonVipMaxBufferedChunks,
      );
    }
    if (allowHedgeRelax) {
      effectiveHedgeDelay = LocalStreamProxy.defaultNonVipHedgeDelay;
      effectiveHedgeMinBps = LocalStreamProxy.defaultNonVipHedgeMinBytesPerSecond;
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
        if (respectAvoid && avoidIndices != null && avoidIndices.contains(idx)) {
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
  _UpstreamMeta? meta;
  Future<_UpstreamMeta>? probeFuture;
  _CancellationToken? probeCancelToken;
  Set<HttpClientRequest>? probeRequests;
  bool disposed = false;

  /// Rate-limited multiplicative decrease: collapses simultaneous 429/503 burst
  /// errors within [backoffCooldown] (default 3s) into a single step and keeps
  /// a 2-worker floor unless multiple independent cooldown windows still fail.
  void backOffConcurrency({int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (_lastBackoffMs > 0 &&
        (now - _lastBackoffMs) < backoffCooldown.inMilliseconds) {
      return;
    }
    _lastBackoffMs = now;
    _consecutiveCleanChunks = 0;
    _consecutiveCooldownBackoffs++;

    final floor = (streamConcurrencyCap >= 2 && _consecutiveCooldownBackoffs < 3)
        ? 2
        : 1;
    if (effectiveConcurrency > floor) {
      effectiveConcurrency = max(floor, effectiveConcurrency ~/ 2);
    }
  }

  /// Additive increase recovery (AIMD): after [aimdRecoveryChunks] consecutive
  /// clean chunk completions, gradually climbs [effectiveConcurrency] back to
  /// [streamConcurrencyCap] so a transient burst never locks playback at 1 worker.
  void recordChunkSuccess() {
    if (effectiveConcurrency >= streamConcurrencyCap) {
      _consecutiveCooldownBackoffs = 0;
      _consecutiveCleanChunks = 0;
      return;
    }
    _consecutiveCleanChunks++;
    if (_consecutiveCleanChunks >= aimdRecoveryChunks) {
      _consecutiveCleanChunks = 0;
      effectiveConcurrency = min(streamConcurrencyCap, effectiveConcurrency + 1);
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
    if (disposed || hotCacheMaxBytes <= 0 || bytes.isEmpty) return;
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
      _HotBlock(
        start: upstreamStart,
        bytes: bytes,
        accessSeq: ++_hotAccessSeq,
      ),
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
        return Uint8List.fromList(Uint8List.sublistView(b.bytes, off, off + wanted));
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
    required this.triggerHedge,
  });

  final int index;
  final int startedMs;
  final void Function() triggerHedge;
  int receivedBytes = 0;
  bool hasFirstByte = false;
  bool hedged = false;
}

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
      _armHeadHedgeTimer(0);
      await _waitForSignal();
    }
    _cancelHeadHedgeTimer();
    if (!_cancelToken.isCancelled && _fatalError != null) {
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
        _pumpWorkers();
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
      _pumpWorkers();

      try {
        response.add(chunk);
        unflushedBytes += chunk.length;
        // Avoid serial per-chunk flush stalls: flush immediately on chunk 0 for
        // instant first-frame delivery, then only every 4 MB for TCP backpressure.
        final isLastChunk = _allScheduled && _nextWriteIndex >= _nextScheduleIndex;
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

    if (!_cancelToken.isCancelled && _fatalError != null) {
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
    final delayMs =
        max(10, entry.effectiveHedgeDelay.inMilliseconds - elapsedMs);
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
      if (!current.hasFirstByte || avgBps < entry.effectiveHedgeMinBps) {
        current.hedged = true;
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
    for (var round = index ~/ entry.streamConcurrencyCap;
        round > 0 && size < full;
        round--) {
      size *= 2;
    }
    return min(size, full);
  }

  void _pumpWorkers() {
    if (_cancelToken.isCancelled || entry.disposed || _fatalError != null) {
      return;
    }

    final allowedConcurrency =
        min(entry.streamConcurrencyCap, max(1, entry.effectiveConcurrency));
    final windowChunks = max(
      entry.effectiveMaxBufferedChunks,
      allowedConcurrency + 4,
    );

    while (!_cancelToken.isCancelled &&
        !_allScheduled &&
        _nextScheduleIndex < _nextWriteIndex + windowChunks) {
      final idx = _nextScheduleIndex;
      final pieceSize = _pieceSizeFor(idx);
      final vStart = _nextScheduleOffset;
      final vEnd = min(vStart + pieceSize - 1, reqEnd);
      final len = vEnd - vStart + 1;

      final projected = proxy.currentBufferedBytes + _inFlightBytes + len;
      if (projected > proxy.maxMemoryBytes && idx > _nextWriteIndex) {
        break;
      }

      // 0ms fast path: check shared cross-session hot block cache first without
      // consuming any network concurrency slot.
      final upStart = vStart + headerOffset;
      final upEnd = vEnd + headerOffset;
      final hotBytes = entry.tryReadHotRange(upStart, upEnd);
      if (hotBytes != null) {
        _nextScheduleIndex++;
        _nextScheduleOffset = vEnd + 1;
        if (entry.doviProfile == null) {
          final found = LocalStreamProxy.detectDoviProfileFromBytes(hotBytes);
          if (found != null) entry.doviProfile = found;
        }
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
      unawaited(
        _downloadChunk(
          idx,
          upStart,
          upEnd,
          len,
        ),
      );
    }
  }

  Future<void> _downloadChunk(
    int index,
    int upstreamStart,
    int upstreamEnd,
    int expectedLen,
  ) async {
    final startedMs = DateTime.now().millisecondsSinceEpoch;
    try {
      final data = await _fetchChunkWithHedging(
        index,
        upstreamStart,
        upstreamEnd,
        expectedLen,
      );
      final elapsedMs = max(1, DateTime.now().millisecondsSinceEpoch - startedMs);
      inFlightCount--;
      if (entry.totalInFlight > 0) entry.totalInFlight--;
      _inFlightBytes = max(0, _inFlightBytes - expectedLen);
      _inFlightChunks.remove(index);

      if (_cancelToken.isCancelled || entry.disposed) {
        entry.notifySessionsToPump();
        return;
      }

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
      entry.recordChunkSuccess();

      if (entry.doviProfile == null) {
        final found = LocalStreamProxy.detectDoviProfileFromBytes(data);
        if (found != null) {
          entry.doviProfile = found;
        }
      }

      _completedChunks[index] = data;
      cachedBytes += data.length;
      proxy._recomputeMemoryStats();
      _signalWaiter();
      _pumpWorkers();
      entry.notifySessionsToPump();
    } on _CancelledException {
      inFlightCount--;
      if (entry.totalInFlight > 0) entry.totalInFlight--;
      _inFlightBytes = max(0, _inFlightBytes - expectedLen);
      _inFlightChunks.remove(index);
      entry.notifySessionsToPump();
    } catch (err) {
      inFlightCount--;
      if (entry.totalInFlight > 0) entry.totalInFlight--;
      _inFlightBytes = max(0, _inFlightBytes - expectedLen);
      _inFlightChunks.remove(index);
      if (!_cancelToken.isCancelled) {
        _fatalError ??= err;
        cancel();
      }
      entry.notifySessionsToPump();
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
          ).then((bytes) {
            if (!race.isCompleted) {
              primaryCancel.cancel();
              race.complete(bytes);
            }
          }).catchError((Object err) {
            activeRacers--;
            if (err is! _CancelledException) {
              lastErr ??= err;
            }
            if (activeRacers <= 0 && !race.isCompleted) {
              race.completeError(
                lastErr ?? const _CancelledException(),
              );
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
      ).then((bytes) {
        if (!race.isCompleted) {
          hedgeCancel?.cancel();
          race.complete(bytes);
        }
      }).catchError((Object err) {
        activeRacers--;
        if (err is! _CancelledException) {
          lastErr ??= err;
        }
        if (activeRacers <= 0 && !race.isCompleted) {
          race.completeError(
            lastErr ?? const _CancelledException(),
          );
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
              res.contentLength >= 0 && res.contentLength <= expectedLen;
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
                  final toCopy =
                      piece.length <= remaining ? piece.length : remaining;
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

  void cancel() {
    if (_cancelToken.isCancelled) return;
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
