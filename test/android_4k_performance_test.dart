import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/player/mpv_error_classifier.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Android 4K playback configuration', () {
    test('selects Android zero-copy hwdec and lightweight GPU options', () {
      final android = MpvNativeConfig.buildProperties(
        cacheSecs: 20,
        demuxerMaxBytes: 32,
        demuxerBackBytes: 8,
        streamBufferBytes: 512,
        hardwareDecode: true,
        isAndroid: true,
        aspectOverride: 'no',
        keepAspect: 'yes',
        panscan: '0',
      );
      expect(android['hwdec'], 'mediacodec,mediacodec-copy');
      expect(android['scale'], 'bilinear');
      expect(android['dscale'], 'bilinear');
      expect(android['cscale'], 'bilinear');
      expect(android['dither-depth'], 'no');
      expect(android['framedrop'], 'vo');
      expect(
        MpvNativeConfig.preferredHwdec(hardwareDecode: false, isAndroid: true),
        'no',
      );
      final other = MpvNativeConfig.buildProperties(
        cacheSecs: 20,
        demuxerMaxBytes: 32,
        demuxerBackBytes: 8,
        streamBufferBytes: 512,
        hardwareDecode: true,
        aspectOverride: 'no',
        keepAspect: 'yes',
        panscan: '0',
      );
      expect(other['hwdec'], 'auto-safe');
      expect(other.containsKey('scale'), isFalse);
      expect(other.containsKey('framedrop'), isFalse);
    });
  });

  test('proxy memory profile keeps device classes within their budgets', () {
    final pad = CupoDeviceProfile.recommendedProxyMemoryProfile(
      isDesktop: false,
      isAndroid: true,
      isAndroidTv: false,
      isLowRamDevice: false,
      totalRamMb: 4096,
    );
    final tv = CupoDeviceProfile.recommendedProxyMemoryProfile(
      isDesktop: false,
      isAndroid: true,
      isAndroidTv: true,
      isLowRamDevice: false,
      totalRamMb: 4096,
    );
    final low = CupoDeviceProfile.recommendedProxyMemoryProfile(
      isDesktop: false,
      isAndroid: true,
      isAndroidTv: true,
      isLowRamDevice: false,
      totalRamMb: 2048,
    );
    final mobile = CupoDeviceProfile.recommendedProxyMemoryProfile(
      isDesktop: false,
      isAndroid: false,
      isAndroidTv: false,
      isLowRamDevice: false,
      totalRamMb: null,
    );
    final desktop = CupoDeviceProfile.recommendedProxyMemoryProfile(
      isDesktop: true,
      isAndroid: false,
      isAndroidTv: false,
      isLowRamDevice: false,
      totalRamMb: null,
    );
    expect(pad.maxMemoryBytes, 64 * 1024 * 1024);
    expect(pad.maxConcurrency, 8);
    expect(tv.maxMemoryBytes, 32 * 1024 * 1024);
    expect(tv.maxConcurrency, 8);
    expect(low.maxMemoryBytes, lessThanOrEqualTo(24 * 1024 * 1024));
    expect(desktop.maxMemoryBytes, 64 * 1024 * 1024);
    expect(desktop.nonVipConcurrency, 24);
    expect(desktop.quarkNonVipConcurrency, 32);
    expect(desktop.quarkNonVipPeakConcurrency, 16);
    expect(pad.nonVipConcurrency, 16);
    expect(pad.quarkNonVipConcurrency, 24);
    expect(pad.quarkNonVipPeakConcurrency, 16);
    expect(mobile.nonVipConcurrency, 16);
    expect(mobile.quarkNonVipConcurrency, 24);
    expect(mobile.quarkNonVipPeakConcurrency, 16);
  });

  test(
    'badge labels full-buffer backpressure without hiding real throttling',
    () {
      String label({
        required int active,
        required int effective,
        int ahead = 0,
        int buffered = 0,
        double speed = 0,
      }) => ProxyTelemetryBadge.formatTopLabel(
        isResolving: false,
        isBuffering: false,
        bufferingPercent: 0,
        isProxyAccelerated: true,
        activeWorkers: active,
        effectiveWorkers: effective,
        maxWorkers: 8,
        proxyBufferedBytes: buffered,
        proxyMaxMemoryBytes: 1024,
        speedBps: speed,
        bufferedAheadSeconds: ahead,
        isLiveMode: false,
      );
      expect(label(active: 1, effective: 8, ahead: 20), '已缓冲 +20s');
      expect(label(active: 1, effective: 8, buffered: 800), '缓冲已满');
      expect(label(active: 8, effective: 8), '8/8路加速');
      expect(label(active: 1, effective: 1), '1/8路加速');
      expect(
        label(active: 9, effective: 8, speed: 1024 * 1024),
        '8/8路加速 · 1.0 MB/s',
      );
      expect(
        label(active: 0, effective: 0, speed: 1024 * 1024),
        '8/8路加速 · 1.0 MB/s',
      );
    },
  );

  test('proxy recycles a paused session for nearby and distant seeks without byte loss', () async {
    const payloadLength = 8 * 1024 * 1024;
    const memoryLimit = 1024 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(payloadLength, (index) => index % 251),
    );
    var trackedUpstream = 0;
    var peakUpstream = 0;
    var upstreamGeneration = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final requestGeneration = upstreamGeneration;
      trackedUpstream++;
      if (trackedUpstream > peakUpstream) {
        peakUpstream = trackedUpstream;
      }
      final match = RegExp(r'bytes=(\d+)-(\d*)')
          .firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
      final start = int.parse(match?.group(1) ?? '0');
      final endText = match?.group(2) ?? '';
      final end = endText.isEmpty
          ? payloadLength - 1
          : int.parse(endText).clamp(start, payloadLength - 1);
      final response = request.response;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
      response.headers.set(
        HttpHeaders.contentLengthHeader,
        '${end - start + 1}',
      );
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$payloadLength',
      );
      try {
        for (var offset = start; offset <= end; offset += 32 * 1024) {
          final next = (offset + 32 * 1024).clamp(0, end + 1);
          response.add(Uint8List.sublistView(payload, offset, next));
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        await response.close();
      } catch (_) {
        // Superseded or reclaimed upstream ranges are expected to be aborted.
      } finally {
        if (requestGeneration == upstreamGeneration) trackedUpstream--;
      }
    });

    Future<void> runSeekScenario({required int seekOffset}) async {
      final proxy = LocalStreamProxy(
        firstChunkSize: 64 * 1024,
        chunkSize: 128 * 1024,
        maxConcurrency: 6,
        maxBufferedChunks: 12,
        maxMemoryBytes: memoryLimit,
        hotCacheMaxBytes: 0,
        hlsCacheMaxBytes: 0,
      );
      addTearDown(proxy.dispose);
      final uri = await proxy.registerStream(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/seek-$seekOffset.mkv',
        headers: const {},
      );
      final token = LocalStreamProxy.tokenFromUrl(uri.toString());
      final client = HttpClient()..autoUncompress = false;
      addTearDown(() => client.close(force: true));

      final oldRequest = await client.getUrl(uri);
      oldRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final oldResponse = await oldRequest.close();
      final oldBytes = BytesBuilder(copy: false);
      final oldDone = Completer<void>();
      final oldSubscription = oldResponse.listen(
        oldBytes.add,
        onDone: () {
          if (!oldDone.isCompleted) oldDone.complete();
        },
        onError: (Object _) {
          if (!oldDone.isCompleted) oldDone.complete();
        },
      )..pause();

      for (
        var attempt = 0;
        attempt < 200 && proxy.currentBufferedBytes < memoryLimit ~/ 2;
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final staleBuffered = proxy.currentBufferedBytes;
      expect(staleBuffered, greaterThanOrEqualTo(memoryLimit ~/ 2));
      expect(staleBuffered, lessThanOrEqualTo(memoryLimit));
      upstreamGeneration++;
      trackedUpstream = 0;
      peakUpstream = 0;

      final seekRequest = await client.getUrl(uri);
      seekRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=$seekOffset-');
      final seekResponse = await seekRequest.close();
      var activeWorkerPeak = proxy.getStats(token).activeWorkers;
      final seekBytes = BytesBuilder(copy: false);
      final workerSampler = Timer.periodic(
        const Duration(milliseconds: 1),
        (_) => activeWorkerPeak = max(
          activeWorkerPeak,
          proxy.getStats(token).activeWorkers,
        ),
      );
      await for (final chunk in seekResponse) {
        seekBytes.add(chunk);
      }
      workerSampler.cancel();
      expect(
        seekBytes.takeBytes(),
        orderedEquals(Uint8List.sublistView(payload, seekOffset)),
      );
      expect(activeWorkerPeak, greaterThanOrEqualTo(3));
      expect(peakUpstream, greaterThanOrEqualTo(3));
      expect(proxy.currentTotalMemoryBytes, lessThanOrEqualTo(memoryLimit));
      if (seekOffset > 0) {
        expect(proxy.currentBufferedBytes, lessThan(staleBuffered));
        oldSubscription.resume();
        await oldDone.future.timeout(const Duration(seconds: 5));
        expect(oldBytes.takeBytes(), orderedEquals(payload));
      } else {
        await oldSubscription.cancel();
      }
      await oldSubscription.cancel();
      expect(proxy.peakTotalMemoryBytes, lessThanOrEqualTo(memoryLimit));
    }

    await runSeekScenario(seekOffset: 0);
    await runSeekScenario(seekOffset: 6 * 1024 * 1024);
  });
}
