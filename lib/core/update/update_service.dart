import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueListenable, ValueNotifier, kIsWeb;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Current compiled app version metadata (kept in sync with `pubspec.yaml`).
const String kAppVersion = '1.0.35';
const int kAppBuildNumber = 36;

/// Public community GitHub acceleration mirror or direct origin node.
class UpdateMirrorNode {
  const UpdateMirrorNode({
    required this.id,
    required this.label,
    required this.prefix,
    required this.isMirror,
    this.supportsApi = true,
  });

  final String id;
  final String label;
  final String prefix;
  final bool isMirror;
  final bool supportsApi;

  String wrapUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (prefix.isEmpty) return trimmed;
    return '$prefix$trimmed';
  }
}

class ReleaseAssetInfo {
  const ReleaseAssetInfo({
    required this.name,
    required this.url,
    this.sha256 = '',
    this.size = 0,
  });

  final String name;
  final String url;
  final String sha256;
  final int size;
}

class AppReleaseInfo {
  const AppReleaseInfo({
    required this.version,
    required this.tag,
    required this.releaseUrl,
    this.build = 0,
    this.publishedAt = '',
    this.notes = '',
    this.assets = const [],
    this.sha256SumsUrl = '',
    this.channelLabel = '',
  });

  final String version;
  final int build;
  final String tag;
  final String publishedAt;
  final String releaseUrl;
  final String notes;
  final List<ReleaseAssetInfo> assets;
  final String sha256SumsUrl;
  final String channelLabel;
}

enum UpdateActionStatus {
  idle,
  checking,
  upToDate,
  updateAvailable,
  downloading,
  verifying,
  permissionRequired,
  readyToInstall,
  error,
}

class UpdateInstallOutcome {
  const UpdateInstallOutcome({
    required this.ok,
    required this.status,
    required this.message,
    this.apkPath = '',
    this.channelLabel = '',
  });

  final bool ok;
  final UpdateActionStatus status;
  final String message;
  final String apkPath;
  final String channelLabel;
}

/// Pure-Dart streaming RFC 6234 SHA-256 hasher (zero extra dependencies) used
/// to cryptographically verify every downloaded APK before Android installation.
class CupoSha256 {
  static const List<int> _k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  final Uint32List _h = Uint32List.fromList(const <int>[
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ]);
  final Uint8List _block = Uint8List(64);
  final Uint32List _w = Uint32List(64);
  int _blockPos = 0;
  int _totalBytes = 0;

  void add(List<int> data) {
    final len = data.length;
    var offset = 0;
    _totalBytes += len;

    while (offset < len) {
      final take = (64 - _blockPos) < (len - offset)
          ? (64 - _blockPos)
          : (len - offset);
      for (var i = 0; i < take; i++) {
        _block[_blockPos + i] = data[offset + i] & 0xff;
      }
      _blockPos += take;
      offset += take;
      if (_blockPos == 64) {
        _compress();
        _blockPos = 0;
      }
    }
  }

  String closeHex() {
    final bitLen = _totalBytes * 8;
    _block[_blockPos++] = 0x80;
    if (_blockPos > 56) {
      while (_blockPos < 64) {
        _block[_blockPos++] = 0;
      }
      _compress();
      _blockPos = 0;
    }
    while (_blockPos < 56) {
      _block[_blockPos++] = 0;
    }
    final high = (bitLen ~/ 0x100000000) & 0xffffffff;
    final low = bitLen & 0xffffffff;
    _block[56] = (high >>> 24) & 0xff;
    _block[57] = (high >>> 16) & 0xff;
    _block[58] = (high >>> 8) & 0xff;
    _block[59] = high & 0xff;
    _block[60] = (low >>> 24) & 0xff;
    _block[61] = (low >>> 16) & 0xff;
    _block[62] = (low >>> 8) & 0xff;
    _block[63] = low & 0xff;
    _compress();

    final sb = StringBuffer();
    for (final v in _h) {
      sb.write(v.toRadixString(16).padLeft(8, '0'));
    }
    return sb.toString();
  }

  void _compress() {
    for (var i = 0; i < 16; i++) {
      final j = i * 4;
      _w[i] = ((_block[j] << 24) |
              (_block[j + 1] << 16) |
              (_block[j + 2] << 8) |
              _block[j + 3]) &
          0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final w15 = _w[i - 15];
      final s0 = _rotr(w15, 7) ^ _rotr(w15, 18) ^ (w15 >>> 3);
      final w2 = _w[i - 2];
      final s1 = _rotr(w2, 17) ^ _rotr(w2, 19) ^ (w2 >>> 10);
      _w[i] = (_w[i - 16] + s0 + _w[i - 7] + s1) & 0xffffffff;
    }

    var a = _h[0];
    var b = _h[1];
    var c = _h[2];
    var d = _h[3];
    var e = _h[4];
    var f = _h[5];
    var g = _h[6];
    var h = _h[7];

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _k[i] + _w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }

  static int _rotr(int x, int n) => ((x >>> n) | ((x << (32 - n)) & 0xffffffff));

  static String hashBytes(List<int> bytes) {
    final hasher = CupoSha256()..add(bytes);
    return hasher.closeHex();
  }

  static Future<String> hashFile(File file) async {
    final hasher = CupoSha256();
    await for (final chunk in file.openRead()) {
      hasher.add(chunk);
    }
    return hasher.closeHex();
  }
}

typedef UpdateTextFetcher = Future<String> Function(String url);
typedef UpdateFileDownloader = Future<void> Function(
  String url,
  String savePath,
  void Function(int received, int total) onProgress,
);

/// Cross-platform release checker and Android/TV in-app APK updater with
/// multi-mirror China acceleration failover (`latest.json` first, `api.github.com`
/// fallback) and mandatory end-to-end SHA-256 verification before installation.
class UpdateService extends ChangeNotifier {
  UpdateService({
    this.currentVersion = kAppVersion,
    this.mirrorNodes = defaultMirrorNodes,
    MethodChannel? nativeChannel,
    this.textFetcher,
    this.fileDownloader,
    Dio? dio,
  })  : _channel = nativeChannel ?? defaultChannel,
        _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 8),
                receiveTimeout: const Duration(seconds: 60),
                followRedirects: true,
                headers: const {
                  'User-Agent': 'CupO-X/$kAppVersion',
                  'Accept': 'application/json, text/plain, */*',
                },
              ),
            );

  static const String channelName = 'com.cupo.x/updater';
  static const MethodChannel defaultChannel = MethodChannel(channelName);

  static const String repoOwner = 'kbykb';
  static const String repoName = 'CupO-X';
  static const String latestManifestUrl =
      'https://github.com/$repoOwner/$repoName/releases/latest/download/latest.json';
  static const String githubApiLatestUrl =
      'https://api.github.com/repos/$repoOwner/$repoName/releases/latest';
  static const String releasesPageUrl =
      'https://github.com/$repoOwner/$repoName/releases/latest';

  /// Public open-source community China GitHub mirrors + direct GitHub fallback,
  /// ordered by real China-direct throughput & latency:
  /// 1. `hk.gh-proxy.org` (~751 KB/s, avoids legacy `.com` 302 hop)
  /// 2. `ghfast.top` (fast 1.5s manifest; release files only, skips `api.github.com` 403)
  /// 3. `gh-proxy.org` (reliable global fallback)
  /// 4. GitHub direct fallback.
  /// Strictly zero private domains or personal proxies.
  static const List<UpdateMirrorNode> defaultMirrorNodes = [
    UpdateMirrorNode(
      id: 'hk_gh_proxy_org',
      label: '国内加速通道 (hk-proxy)',
      prefix: 'https://hk.gh-proxy.org/',
      isMirror: true,
      supportsApi: true,
    ),
    UpdateMirrorNode(
      id: 'ghfast_top',
      label: '国内加速通道 (ghfast)',
      prefix: 'https://ghfast.top/',
      isMirror: true,
      supportsApi: false,
    ),
    UpdateMirrorNode(
      id: 'gh_proxy_org',
      label: '国内加速通道 (gh-proxy)',
      prefix: 'https://gh-proxy.org/',
      isMirror: true,
      supportsApi: true,
    ),
    UpdateMirrorNode(
      id: 'github_direct',
      label: 'GitHub 直连',
      prefix: '',
      isMirror: false,
      supportsApi: true,
    ),
  ];

  final String currentVersion;
  final List<UpdateMirrorNode> mirrorNodes;
  final MethodChannel _channel;
  final Dio _dio;
  final UpdateTextFetcher? textFetcher;
  final UpdateFileDownloader? fileDownloader;

  UpdateActionStatus _status = UpdateActionStatus.idle;
  AppReleaseInfo? _latestRelease;
  bool _hasUpdate = false;
  bool _hasCheckedOnce = false;
  bool _isChecking = false;
  bool _isDownloading = false;
  final _progress = ValueNotifier<double>(0);
  ValueListenable<double> get progress => _progress;

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  int _downloadedBytes = 0;
  int _totalBytes = 0;
  String _activeChannelLabel = '';
  String _statusMessage = '';
  String _verifiedApkPath = '';
  String _verifiedApkTag = '';
  UpdateMirrorNode? _preferredMirror;

  UpdateActionStatus get status => _status;
  AppReleaseInfo? get latestRelease => _latestRelease;
  bool get hasUpdate => _hasUpdate;
  bool get hasCheckedOnce => _hasCheckedOnce;
  bool get isBusy =>
      _isChecking ||
      _isDownloading ||
      _status == UpdateActionStatus.checking ||
      _status == UpdateActionStatus.downloading ||
      _status == UpdateActionStatus.verifying;
  double get downloadProgress => _progress.value;
  int get downloadedBytes => _downloadedBytes;
  int get totalBytes => _totalBytes;
  String get activeChannelLabel => _activeChannelLabel;
  String get statusMessage => _statusMessage;

  // ---------------------------------------------------------------------------
  // Pure Helpers (Version Comparison, Manifest Parsing, ABI Matching, SHA-256)
  // ---------------------------------------------------------------------------

  /// Compares two semantic version strings (`v1.0.19`, `1.0.20+21`,
  /// `1.0.19-beta.1`). Returns `< 0` if `a < b`, `0` if equal, `> 0` if `a > b`.
  static int compareVersions(String a, String b) {
    final pa = _parseSemver(a);
    final pb = _parseSemver(b);
    for (var i = 0; i < 3; i++) {
      final diff = pa.core[i].compareTo(pb.core[i]);
      if (diff != 0) return diff;
    }
    if (pa.preRelease.isEmpty && pb.preRelease.isEmpty) return 0;
    if (pa.preRelease.isEmpty) return 1;
    if (pb.preRelease.isEmpty) return -1;

    final maxLen = pa.preRelease.length > pb.preRelease.length
        ? pa.preRelease.length
        : pb.preRelease.length;
    for (var i = 0; i < maxLen; i++) {
      if (i >= pa.preRelease.length) return -1;
      if (i >= pb.preRelease.length) return 1;
      final segA = pa.preRelease[i];
      final segB = pb.preRelease[i];
      final numA = int.tryParse(segA);
      final numB = int.tryParse(segB);
      if (numA != null && numB != null) {
        final d = numA.compareTo(numB);
        if (d != 0) return d;
      } else if (numA != null) {
        return -1;
      } else if (numB != null) {
        return 1;
      } else {
        final d = segA.compareTo(segB);
        if (d != 0) return d;
      }
    }
    return 0;
  }

  static ({List<int> core, List<String> preRelease}) _parseSemver(String raw) {
    var s = raw.trim();
    if (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1);
    }
    final plusIdx = s.indexOf('+');
    if (plusIdx >= 0) {
      s = s.substring(0, plusIdx);
    }
    var pre = const <String>[];
    final dashIdx = s.indexOf('-');
    if (dashIdx >= 0) {
      final preStr = s.substring(dashIdx + 1).trim();
      if (preStr.isNotEmpty) {
        pre = preStr.split('.');
      }
      s = s.substring(0, dashIdx);
    }
    final parts = s.split('.');
    final core = <int>[
      parts.isNotEmpty ? (int.tryParse(parts[0].trim()) ?? 0) : 0,
      parts.length > 1 ? (int.tryParse(parts[1].trim()) ?? 0) : 0,
      parts.length > 2 ? (int.tryParse(parts[2].trim()) ?? 0) : 0,
    ];
    return (core: core, preRelease: pre);
  }

  static bool isNewerVersion(String current, String candidate) =>
      compareVersions(candidate, current) > 0;

  /// Parses our compact `latest.json` release manifest uploaded with each tag.
  static AppReleaseInfo? parseLatestManifest(
    String rawJson, {
    String channelLabel = '',
  }) {
    final dynamic decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    final tag = (decoded['tag'] ?? '').toString().trim();
    final versionRaw = (decoded['version'] ?? tag).toString().trim();
    if (versionRaw.isEmpty) return null;

    final assets = <ReleaseAssetInfo>[];
    var shaSumsUrl = '';
    if (decoded['assets'] is List) {
      for (final item in decoded['assets'] as List) {
        if (item is! Map) continue;
        final name = (item['name'] ?? '').toString().trim();
        final url = (item['url'] ?? '').toString().trim();
        final sha = (item['sha256'] ?? '').toString().trim().toLowerCase();
        final size = item['size'] is num ? (item['size'] as num).toInt() : 0;
        if (name.isEmpty || url.isEmpty) continue;
        if (name.toUpperCase() == 'SHA256SUMS.TXT') {
          shaSumsUrl = url;
        }
        assets.add(
          ReleaseAssetInfo(name: name, url: url, sha256: sha, size: size),
        );
      }
    }

    final resolvedTag = tag.isNotEmpty ? tag : 'v$versionRaw';
    final releaseUrl = (decoded['releaseUrl'] ?? '').toString().trim();
    return AppReleaseInfo(
      version: versionRaw.replaceFirst(RegExp(r'^[vV]'), ''),
      build: decoded['build'] is num ? (decoded['build'] as num).toInt() : 0,
      tag: resolvedTag,
      publishedAt: (decoded['publishedAt'] ?? '').toString().trim(),
      releaseUrl: releaseUrl.isNotEmpty
          ? releaseUrl
          : 'https://github.com/$repoOwner/$repoName/releases/tag/$resolvedTag',
      notes: (decoded['notes'] ?? '').toString().trim(),
      assets: assets,
      sha256SumsUrl: shaSumsUrl.isNotEmpty
          ? shaSumsUrl
          : 'https://github.com/$repoOwner/$repoName/releases/download/$resolvedTag/SHA256SUMS.txt',
      channelLabel: channelLabel,
    );
  }

  /// Parses standard GitHub Releases API JSON (`releases/latest`) as fallback
  /// for older releases that predate `latest.json`.
  static AppReleaseInfo? parseGithubApiRelease(
    String rawJson, {
    String channelLabel = '',
  }) {
    final dynamic decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    final tag = (decoded['tag_name'] ?? '').toString().trim();
    if (tag.isEmpty) return null;

    final assets = <ReleaseAssetInfo>[];
    var shaSumsUrl = '';
    if (decoded['assets'] is List) {
      for (final item in decoded['assets'] as List) {
        if (item is! Map) continue;
        final name = (item['name'] ?? '').toString().trim();
        final url = (item['browser_download_url'] ?? '').toString().trim();
        final size = item['size'] is num ? (item['size'] as num).toInt() : 0;
        if (name.isEmpty || url.isEmpty) continue;
        if (name.toUpperCase() == 'SHA256SUMS.TXT') {
          shaSumsUrl = url;
        }
        assets.add(ReleaseAssetInfo(name: name, url: url, size: size));
      }
    }

    final htmlUrl = (decoded['html_url'] ?? '').toString().trim();
    return AppReleaseInfo(
      version: tag.replaceFirst(RegExp(r'^[vV]'), ''),
      tag: tag,
      publishedAt: (decoded['published_at'] ?? '').toString().trim(),
      releaseUrl: htmlUrl.isNotEmpty ? htmlUrl : releasesPageUrl,
      notes: (decoded['body'] ?? '').toString().trim(),
      assets: assets,
      sha256SumsUrl: shaSumsUrl,
      channelLabel: channelLabel,
    );
  }

  /// Parses standard `sha256sum` text (`<64-hex>  <filename>`) into a map.
  static Map<String, String> parseSha256Sums(String rawText) {
    final result = <String, String>{};
    final reg = RegExp(r'^([a-fA-F0-9]{64})\s+\*?(.+)$');
    for (final rawLine in const LineSplitter().convert(rawText)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final match = reg.firstMatch(line);
      if (match == null) continue;
      final digest = match.group(1)!.toLowerCase();
      final name = match.group(2)!.trim().split('/').last;
      if (name.isNotEmpty) {
        result[name] = digest;
      }
    }
    return result;
  }

  static bool isValidSha256Hex(String value) =>
      RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(value.trim());

  /// Picks the exact matching Android APK asset for [primaryAbi]
  /// (`arm64-v8a` vs `armeabi-v7a`), falling back to a universal APK if needed.
  static ReleaseAssetInfo? selectAndroidApkAsset(
    List<ReleaseAssetInfo> assets,
    String primaryAbi,
  ) {
    final apks = assets
        .where((a) => a.name.toLowerCase().endsWith('.apk'))
        .toList();
    if (apks.isEmpty) return null;

    final abi = primaryAbi.trim().toLowerCase().replaceAll('_', '-');
    if (abi.contains('arm64') || abi.contains('aarch64')) {
      for (final a in apks) {
        final lower = a.name.toLowerCase();
        if (lower.contains('arm64')) return a;
      }
    } else if (abi.contains('armeabi') || abi.contains('v7a')) {
      for (final a in apks) {
        final lower = a.name.toLowerCase();
        if (lower.contains('armeabi') || lower.contains('v7a')) return a;
      }
    } else if (abi.contains('x86-64') || abi.contains('x86_64')) {
      for (final a in apks) {
        final lower = a.name.toLowerCase();
        if (lower.contains('x86_64') || lower.contains('x86-64')) return a;
      }
    }

    // Fallback to universal APK (no arch suffix) before returning null.
    for (final a in apks) {
      final lower = a.name.toLowerCase();
      if (!lower.contains('arm64') &&
          !lower.contains('armeabi') &&
          !lower.contains('v7a') &&
          !lower.contains('x86')) {
        return a;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Network & Multi-Mirror Failover
  // ---------------------------------------------------------------------------

  List<UpdateMirrorNode> get _orderedMirrors {
    final pref = _preferredMirror;
    if (pref == null) return mirrorNodes;
    return [
      pref,
      for (final node in mirrorNodes)
        if (node.id != pref.id) node,
    ];
  }

  Future<String> _fetchTextDirect(String url) async {
    final custom = textFetcher;
    if (custom != null) return custom(url);
    final res = await _dio.get<String>(
      url,
      options: Options(
        responseType: ResponseType.plain,
        sendTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 8),
      ),
    );
    final data = res.data;
    if (data == null || data.trim().isEmpty) {
      throw const FormatException('空响应');
    }
    return data;
  }

  Future<void> _downloadFileDirect(
    String url,
    String savePath,
    void Function(int received, int total) onProgress,
  ) async {
    final custom = fileDownloader;
    if (custom != null) {
      await custom(url, savePath, onProgress);
      return;
    }
    await _dio.download(
      url,
      savePath,
      deleteOnError: true,
      onReceiveProgress: onProgress,
      options: Options(
        receiveTimeout: const Duration(minutes: 5),
      ),
    );
  }

  /// Translates raw Dio / Socket / Format exceptions into concise, readable
  /// Chinese copy so raw English stack traces never surface in the UI.
  static String formatFriendlyError(Object error) {
    if (error is DioException) {
      final code = error.response?.statusCode;
      if (code != null) {
        if (code == 403) return '镜像节点限流或拒绝访问 (HTTP 403)';
        if (code == 404) return '未找到对应版本文件 (HTTP 404)';
        if (code >= 500) return '加速节点暂时不可用 (HTTP $code)';
        return '服务器返回异常状态 (HTTP $code)';
      }
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          return '网络连接超时，请稍后重试';
        case DioExceptionType.connectionError:
          return '无法连接更新服务器，请检查网络连接';
        case DioExceptionType.badCertificate:
          return '安全证书校验失败，请检查设备系统时间或网络环境';
        case DioExceptionType.cancel:
          return '更新请求已取消';
        case DioExceptionType.badResponse:
          return '更新服务器返回了无效响应';
        case DioExceptionType.unknown:
        default:
          break;
      }
    }
    if (error is TimeoutException) {
      return '网络连接超时，请稍后重试';
    }
    if (error is SocketException) {
      return '网络连接中断或无法解析服务器地址';
    }
    if (error is HandshakeException) {
      return 'HTTPS 握手失败，请检查设备时间或网络环境';
    }
    if (error is FormatException) {
      return '更新清单格式异常，正在尝试备用通道';
    }
    if (error is FileSystemException) {
      return '本地存储空间不足或写入失败，请清理设备存储后重试';
    }
    return '网络波动，请稍后重试';
  }

  /// Removes stale downloaded `.apk` and `.part` files from `<cache>/updates/`
  /// so repeated upgrades never accumulate and fill low-storage Android TV flash.
  Future<int> cleanupStaleApks({
    Directory? cacheDirectory,
    String? keepFileName,
  }) async {
    var removed = 0;
    try {
      final baseDir = cacheDirectory ?? await getTemporaryDirectory();
      final updatesDir =
          Directory('${baseDir.path}${Platform.pathSeparator}updates');
      if (!updatesDir.existsSync()) return 0;
      final keepLower = (keepFileName ?? '').trim().toLowerCase();
      for (final entity in updatesDir.listSync()) {
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        final lower = name.toLowerCase();
        if (!lower.endsWith('.apk') && !lower.endsWith('.part')) continue;
        if (keepLower.isNotEmpty && lower == keepLower) continue;
        try {
          entity.deleteSync();
          removed++;
        } catch (_) {
          // Ignore locked/already-deleted cache files.
        }
      }
    } catch (_) {
      // Non-fatal on headless tests or restricted filesystems.
    }
    return removed;
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    try {
      await _channel.invokeMethod<void>(
        'setKeepScreenOn',
        {'enabled': enabled},
      );
    } catch (_) {
      // Safe no-op on desktop or headless tests.
    }
  }

  /// Checks for a newer release.
  /// 1. Tries `latest.json` (<1KB) across public China mirrors first (bypassing
  ///    both GFW and GitHub API 60/hr rate limit).
  /// 2. Falls back to `api.github.com/repos/kbykb/CupO-X/releases/latest` for
  ///    legacy releases predating `latest.json` (skipping mirrors known to
  ///    reject API requests with HTTP 403).
  Future<AppReleaseInfo?> checkForUpdate({bool silent = false}) async {
    if (_isChecking || _isDownloading || isBusy) return _latestRelease;
    _isChecking = true;
    try {
      if (!silent) {
        _status = UpdateActionStatus.checking;
        _statusMessage = '正在检测最新版本...';
        notifyListeners();
      }

      AppReleaseInfo? fetched;
      String lastError = '';

      // Stage 1: Fast `latest.json` across China mirrors -> GitHub direct.
      for (final node in _orderedMirrors) {
        final url = node.wrapUrl(latestManifestUrl);
        try {
          final raw = await _fetchTextDirect(url);
          final parsed = parseLatestManifest(raw, channelLabel: node.label);
          if (parsed != null) {
            fetched = parsed;
            _preferredMirror = node;
            _activeChannelLabel = node.label;
            break;
          }
        } catch (e) {
          lastError = formatFriendlyError(e);
        }
      }

      // Stage 2: Legacy fallback to GitHub Releases API (supports pre-v1.0.19 tags).
      if (fetched == null) {
        for (final node in _orderedMirrors.where((n) => n.supportsApi)) {
          final url = node.wrapUrl(githubApiLatestUrl);
          try {
            final raw = await _fetchTextDirect(url);
            final parsed = parseGithubApiRelease(raw, channelLabel: node.label);
            if (parsed != null) {
              fetched = parsed;
              _preferredMirror = node;
              _activeChannelLabel = node.label;
              break;
            }
          } catch (e) {
            lastError = formatFriendlyError(e);
          }
        }
      }

      _hasCheckedOnce = true;

      if (fetched == null) {
        if (!silent) {
          _status = UpdateActionStatus.error;
          final reason = lastError.isNotEmpty ? lastError : '请检查网络后重试';
          _statusMessage = '检查更新失败：$reason';
          notifyListeners();
        }
        return null;
      }

      _latestRelease = fetched;
      _hasUpdate = isNewerVersion(currentVersion, fetched.version);
      _status = _hasUpdate
          ? UpdateActionStatus.updateAvailable
          : UpdateActionStatus.upToDate;
      _statusMessage = _hasUpdate
          ? '发现新版本 v${fetched.version}（当前 v$currentVersion）'
          : '当前已是最新版本 v$currentVersion';
      notifyListeners();
      return fetched;
    } finally {
      _isChecking = false;
    }
  }

  /// Queries Android's primary CPU ABI (e.g. `arm64-v8a` / `armeabi-v7a`).
  Future<String> getPrimaryAbi() async {
    try {
      final raw = await _channel.invokeMethod<String>('getPrimaryAbi');
      return (raw ?? '').trim();
    } catch (_) {
      return '';
    }
  }

  /// Opens an external release URL on iOS / Android / macOS / Windows.
  Future<bool> openReleasePage([String? url]) async {
    final target = (url ?? _latestRelease?.releaseUrl ?? releasesPageUrl).trim();
    if (target.isEmpty) return false;
    try {
      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
        final ok = await _channel.invokeMethod<bool>('openUrl', {'url': target});
        return ok ?? true;
      }
      if (!kIsWeb && Platform.isMacOS) {
        final res = await Process.run('open', [target]);
        return res.exitCode == 0;
      }
      if (!kIsWeb && Platform.isWindows) {
        final res = await Process.run('cmd', ['/c', 'start', '', target]);
        return res.exitCode == 0;
      }
      if (!kIsWeb && Platform.isLinux) {
        final res = await Process.run('xdg-open', [target]);
        return res.exitCode == 0;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  Future<String> _resolveExpectedSha256(
    AppReleaseInfo release,
    ReleaseAssetInfo asset,
  ) async {
    if (isValidSha256Hex(asset.sha256)) {
      return asset.sha256.toLowerCase();
    }
    if (release.sha256SumsUrl.isEmpty) return '';

    for (final node in _orderedMirrors) {
      try {
        final raw = await _fetchTextDirect(node.wrapUrl(release.sha256SumsUrl));
        final map = parseSha256Sums(raw);
        final digest = map[asset.name] ?? '';
        if (isValidSha256Hex(digest)) {
          return digest.toLowerCase();
        }
      } catch (_) {
        // Fail over to next mirror node.
      }
    }
    return '';
  }

  /// Downloads the ABI-matched Android APK with multi-mirror failover,
  /// enforces strict full-file SHA-256 verification (auto-deleting & switching
  /// mirror on any hash mismatch), cleans up stale old APKs, keeps the screen
  /// awake during download, and invokes native `FileProvider` install.
  Future<UpdateInstallOutcome> downloadAndInstallAndroidUpdate({
    Directory? cacheDirectory,
    String? abiOverride,
  }) async {
    if (_isDownloading) {
      return UpdateInstallOutcome(
        ok: false,
        status: _status,
        message: '正在下载或校验更新包，请稍候...',
      );
    }

    final release = _latestRelease;
    if (release == null) {
      return const UpdateInstallOutcome(
        ok: false,
        status: UpdateActionStatus.error,
        message: '请先检查更新获取最新版本信息',
      );
    }

    // Atomic re-entrancy lock set synchronously BEFORE any `await` (including
    // `getPrimaryAbi()`) so rapid TV remote double-taps can never race on `.part`.
    _isDownloading = true;
    var keepScreenOnEnabled = false;
    try {
      // If we already downloaded & verified this exact tag (e.g. user just
      // returned from granting unknown-sources permission), launch immediately!
      if (_verifiedApkPath.isNotEmpty &&
          _verifiedApkTag == release.tag &&
          File(_verifiedApkPath).existsSync()) {
        return await _launchApkInstaller(_verifiedApkPath, _activeChannelLabel);
      }

      final abi = (abiOverride ?? await getPrimaryAbi()).trim();
      final asset = selectAndroidApkAsset(release.assets, abi);
      if (asset == null) {
        _status = UpdateActionStatus.error;
        _statusMessage =
            '未找到适配当前设备架构 (${abi.isEmpty ? '未知' : abi}) 的安装包';
        notifyListeners();
        return UpdateInstallOutcome(
          ok: false,
          status: UpdateActionStatus.error,
          message: _statusMessage,
        );
      }

      _status = UpdateActionStatus.verifying;
      _statusMessage = '正在获取 SHA-256 校验摘要...';
      _progress.value = 0;
      _downloadedBytes = 0;
      _totalBytes = asset.size;
      notifyListeners();

      final expectedSha = await _resolveExpectedSha256(release, asset);
      if (!isValidSha256Hex(expectedSha)) {
        _status = UpdateActionStatus.error;
        _statusMessage = '无法获取有效的 SHA-256 校验摘要，已终止安装以保障安全';
        notifyListeners();
        return UpdateInstallOutcome(
          ok: false,
          status: UpdateActionStatus.error,
          message: _statusMessage,
        );
      }

      final baseDir = cacheDirectory ?? await getTemporaryDirectory();
      final updatesDir =
          Directory('${baseDir.path}${Platform.pathSeparator}updates');
      if (!updatesDir.existsSync()) {
        updatesDir.createSync(recursive: true);
      }

      // Clean up older version APKs & abandoned `.part` files before downloading
      // so low-storage Android 9 TVs (2GB/8GB flash) never fill up.
      await cleanupStaleApks(
        cacheDirectory: baseDir,
        keepFileName: asset.name,
      );

      final finalFile =
          File('${updatesDir.path}${Platform.pathSeparator}${asset.name}');
      final partFile = File('${finalFile.path}.part');

      await _setKeepScreenOn(true);
      keepScreenOnEnabled = true;

      String lastError = '所有加速节点均下载失败，请稍后重试';
      for (final node in _orderedMirrors) {
        _activeChannelLabel = node.label;
        _status = UpdateActionStatus.downloading;
        _progress.value = 0;
        _downloadedBytes = 0;
        _totalBytes = asset.size;
        _statusMessage = '正在经${node.label}下载 ${asset.name}...';
        notifyListeners();

        if (partFile.existsSync()) {
          try {
            partFile.deleteSync();
          } catch (_) {}
        }

        try {
          await _downloadFileDirect(
            node.wrapUrl(asset.url),
            partFile.path,
            (received, total) {
              _downloadedBytes = received;
              _totalBytes = total > 0 ? total : asset.size;
              _progress.value = _totalBytes > 0
                  ? (received / _totalBytes).clamp(0.0, 1.0)
                  : 0.0;
            },
          );

          _status = UpdateActionStatus.verifying;
          _statusMessage = '下载完成，正在校验 SHA-256 完整性...';
          notifyListeners();

          final actualSha = await CupoSha256.hashFile(partFile);
          if (actualSha.toLowerCase() != expectedSha) {
            // Security invariant: delete tampered/corrupted file immediately and
            // fail over to next mirror!
            try {
              if (partFile.existsSync()) partFile.deleteSync();
            } catch (_) {}
            lastError =
                '${node.label} 安装包 SHA-256 校验失败（已自动删除并切换下一节点）';
            continue;
          }

          if (finalFile.existsSync()) {
            finalFile.deleteSync();
          }
          partFile.renameSync(finalFile.path);
          _preferredMirror = node;
          _verifiedApkPath = finalFile.path;
          _verifiedApkTag = release.tag;
          return await _launchApkInstaller(finalFile.path, node.label);
        } catch (e) {
          try {
            if (partFile.existsSync()) partFile.deleteSync();
          } catch (_) {}
          lastError = '${node.label} 下载失败：${formatFriendlyError(e)}';
        }
      }

      _status = UpdateActionStatus.error;
      _statusMessage = '安装包下载或校验失败：$lastError';
      _isDownloading = false;
      notifyListeners();
      return UpdateInstallOutcome(
        ok: false,
        status: UpdateActionStatus.error,
        message: _statusMessage,
      );
    } catch (e) {
      _status = UpdateActionStatus.error;
      _statusMessage = '更新准备失败：${formatFriendlyError(e)}';
      _isDownloading = false;
      notifyListeners();
      return UpdateInstallOutcome(
        ok: false,
        status: UpdateActionStatus.error,
        message: _statusMessage,
      );
    } finally {
      _isDownloading = false;
      if (keepScreenOnEnabled) {
        await _setKeepScreenOn(false);
      }
    }
  }

  Future<UpdateInstallOutcome> _launchApkInstaller(
    String apkPath,
    String channelLabel,
  ) async {
    try {
      final res = await _channel.invokeMethod<String>(
        'installApk',
        {'path': apkPath},
      );
      if (res == 'permission_required') {
        _status = UpdateActionStatus.permissionRequired;
        _statusMessage = '已跳转系统授权页，请允许安装未知应用后再次点击「立即更新」';
        notifyListeners();
        return UpdateInstallOutcome(
          ok: false,
          status: UpdateActionStatus.permissionRequired,
          message: _statusMessage,
          apkPath: apkPath,
          channelLabel: channelLabel,
        );
      }
      if (res == 'launched') {
        _status = UpdateActionStatus.readyToInstall;
        _statusMessage = 'SHA-256 校验通过，已拉起系统安装器覆盖升级';
        notifyListeners();
        return UpdateInstallOutcome(
          ok: true,
          status: UpdateActionStatus.readyToInstall,
          message: _statusMessage,
          apkPath: apkPath,
          channelLabel: channelLabel,
        );
      }
      _status = UpdateActionStatus.error;
      _statusMessage = '拉起系统安装器失败：${res ?? '未知错误'}';
      notifyListeners();
      return UpdateInstallOutcome(
        ok: false,
        status: UpdateActionStatus.error,
        message: _statusMessage,
        apkPath: apkPath,
        channelLabel: channelLabel,
      );
    } catch (e) {
      _status = UpdateActionStatus.error;
      _statusMessage = '拉起系统安装器异常：$e';
      notifyListeners();
      return UpdateInstallOutcome(
        ok: false,
        status: UpdateActionStatus.error,
        message: _statusMessage,
        apkPath: apkPath,
        channelLabel: channelLabel,
      );
    }
  }
}
