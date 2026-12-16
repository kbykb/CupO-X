import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _payload(int size) {
  final out = Uint8List(size);
  for (var i = 0; i < size; i++) {
    out[i] = (i * 31 + (i >> 8) * 17) & 0xFF;
  }
  return out;
}

({int start, int end}) _rangeOf(HttpRequest req, int total) {
  final m = RegExp(r'bytes=(\d+)-(\d+)')
      .firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '')!;
  return (
    start: int.parse(m.group(1)!),
    end: int.parse(m.group(2)!).clamp(0, total - 1),
  );
}

Future<void> _reply(HttpRequest req, Uint8List payload) async {
  final r = _rangeOf(req, payload.length);
  final res = req.response;
  res.statusCode = HttpStatus.partialContent;
  res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
  res.headers.set(
    HttpHeaders.contentRangeHeader,
    'bytes ${r.start}-${r.end}/${payload.length}',
  );
  res.contentLength = r.end - r.start + 1;
  res.add(Uint8List.sublistView(payload, r.start, r.end + 1));
  await res.close();
}

void main() {
  const kb = 1024;

  test(
    'seek request gets its first chunk while the old session still holds every slot',
    () async {
      const concurrency = 4;
      const seekOffset = 3 * 1024 * kb;
      final payload = _payload(4 * 1024 * kb);
      final release = Completer<void>();
      final saturated = Completer<void>();
      var stalled = 0;
      var active = 0;
      var peakActive = 0;

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      upstream.listen((req) async {
        active++;
        if (active > peakActive) peakActive = active;
        try {
          final start = _rangeOf(req, payload.length).start;
          // Old session: everything after its first chunk never finishes.
          if (start > 0 && start < seekOffset) {
            if (++stalled == concurrency) saturated.complete();
            await release.future;
          }
          await _reply(req, payload);
        } catch (_) {
          // Proxy aborted this request.
        } finally {
          active--;
        }
      });

      final proxy = LocalStreamProxy(
        firstChunkSize: 64 * kb,
        chunkSize: 64 * kb,
        maxConcurrency: concurrency,
        probeReadBytes: 4 * kb,
        idleChunkTimeout: const Duration(seconds: 30),
        hedgeDelay: const Duration(seconds: 30),
      );
      addTearDown(proxy.dispose);
      final uri = await proxy.registerStream(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/movie.mp4',
        headers: const {},
      );

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      final oldReq = await client.getUrl(uri);
      oldReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final oldRes = await oldReq.close();
      final oldSub = oldRes.listen((_) {}, onError: (_) {});
      await saturated.future.timeout(const Duration(seconds: 5));

      // Like FFmpeg: the old connection stays open until the new one answers.
      final newReq = await client.getUrl(uri);
      newReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$seekOffset-');
      final newRes = await newReq.close().timeout(const Duration(seconds: 3));
      expect(newRes.statusCode, HttpStatus.partialContent);
      expect(peakActive, lessThanOrEqualTo(concurrency + 1));

      await oldSub.cancel();
      final body = BytesBuilder(copy: false);
      await newRes.forEach(body.add).timeout(const Duration(seconds: 10));
      expect(
        body.takeBytes(),
        orderedEquals(Uint8List.sublistView(payload, seekOffset)),
      );
    },
  );

  test('chunk size ramps from firstChunkSize to chunkSize per worker round',
      () async {
    const concurrency = 2;
    final payload = _payload(2 * 1024 * kb);
    final sizes = <int, int>{};

    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((req) async {
      final r = _rangeOf(req, payload.length);
      final len = r.end - r.start + 1;
      if (len != 4 * kb) sizes[r.start] = len; // Skip the 4 KB probe.
      try {
        await _reply(req, payload);
      } catch (_) {}
    });

    final proxy = LocalStreamProxy(
      firstChunkSize: 64 * kb,
      chunkSize: 256 * kb,
      maxConcurrency: concurrency,
      probeReadBytes: 4 * kb,
    );
    addTearDown(proxy.dispose);
    final uri = await proxy.registerStream(
      upstreamUrl: 'http://127.0.0.1:${upstream.port}/movie.mp4',
      headers: const {},
      isVip: true,
    );

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final req = await client.getUrl(uri);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final res = await req.close();
    final body = BytesBuilder(copy: false);
    await res.forEach(body.add);

    expect(body.takeBytes(), orderedEquals(payload));
    final ordered = (sizes.keys.toList()..sort()).map((s) => sizes[s]! ~/ kb);
    expect(ordered.take(7), [64, 64, 128, 128, 256, 256, 256]);
  });
}
