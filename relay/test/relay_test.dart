import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import '../bin/relay.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  late HttpServer server;

  setUp(() async {
    sessions.clear();
    fallbackSessions.clear();
    server = await startRelay(0);
  });

  tearDown(() async {
    sessions.clear();
    fallbackSessions.clear();
    await server.close(force: true);
  });

  test('evicts a session after both peers disconnect', () async {
    const code = 'rhr-aaaa-bbbb-cccc';
    final device = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/device',
    );
    final host = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await Future.wait([device.ready, host.ready]);
    expect(sessions, contains(code));

    await device.sink.close(1000, 'test complete');
    await _settle();
    expect(sessions, isNot(contains(code)));
    await host.sink.close().catchError((_) {});
  });

  test('a second host is refused while the first is connected', () async {
    const code = 'rhr-aaaa-bbbb-cccd';
    final first = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await first.ready;
    final second = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await expectLater(second.ready, throwsA(isA<WebSocketChannelException>()));
    expect(first.closeCode, isNull);
    await first.sink.close();
  });

  test('hand-picked codes are refused', () async {
    final client = HttpClient();
    addTearDown(client.close);
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/s/aaaaaaaaaaaaaaaaaaaa/host'),
    );
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, HttpStatus.badRequest);
  });

  test('late host replays info after direct signaling has started', () async {
    const code = 'rhr-aaaa-bbbb-ccce';
    final device = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/device',
    );
    await device.ready;
    device.sink.add('{"t":"info","vm":"http://127.0.0.1:1234/"}');
    device.sink.add('{"v":1,"t":"direct_offer","sdp":"offer"}');

    final host = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await host.ready;
    final replay = await host.stream.first.timeout(const Duration(seconds: 2));

    expect(replay, contains('"t":"info"'));
    await device.sink.close();
    await host.sink.close().catchError((_) {});
  });

  test('rejects binary payloads', () async {
    const code = 'rhr-aaaa-bbbb-cccf';
    final device = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/device',
    );
    final host = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await Future.wait([device.ready, host.ready]);

    device.sink.add([1, 2, 3]);

    await device.stream.drain<void>().timeout(const Duration(seconds: 2));
    expect(device.closeCode, 4002);
    expect(device.closeReason, 'binary payload disabled');
    await host.sink.close().catchError((_) {});
  });

  test('rejects short codes and browser websocket origins', () async {
    final client = HttpClient();
    addTearDown(client.close);

    final shortRequest = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/s/too-short/host'),
    );
    final shortResponse = await shortRequest.close();
    expect(shortResponse.statusCode, HttpStatus.badRequest);

    final browserRequest = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/s/rhr-aaaa-bbbb-cccj/host'),
    );
    browserRequest.headers.set('Origin', 'https://evil.example');
    final browserResponse = await browserRequest.close();
    expect(browserResponse.statusCode, HttpStatus.forbidden);
  });

  test('mints a dedicated binary fallback channel on fallback_request', () async {
    const code = 'rhr-aaaa-bbbb-ccck';
    final device = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/device',
    );
    final host = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}/s/$code/host',
    );
    await Future.wait([device.ready, host.ready]);

    final deviceReadyFuture = device.stream.first.timeout(
      const Duration(seconds: 2),
    );
    final hostReadyFuture = host.stream.first.timeout(
      const Duration(seconds: 2),
    );
    host.sink.add(jsonEncode({'t': 'fallback_request'}));

    final deviceMsg =
        jsonDecode(await deviceReadyFuture as String) as Map<String, dynamic>;
    final hostMsg =
        jsonDecode(await hostReadyFuture as String) as Map<String, dynamic>;
    expect(deviceMsg['t'], 'fallback_ready');
    expect(hostMsg['t'], 'fallback_ready');
    expect(deviceMsg['path'], hostMsg['path']);
    final path = hostMsg['path'] as String;
    expect(path, startsWith('/f/fb-'));

    final fbHost = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}$path/host',
    );
    final fbDevice = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${server.port}$path/device',
    );
    await Future.wait([fbHost.ready, fbDevice.ready]);

    final hostEvents = StreamIterator(fbHost.stream);
    final deviceEvents = StreamIterator(fbDevice.stream);
    expect(await hostEvents.moveNext().timeout(const Duration(seconds: 2)), isTrue);
    expect(jsonDecode(hostEvents.current as String)['t'], 'ready');
    expect(await deviceEvents.moveNext().timeout(const Duration(seconds: 2)), isTrue);
    expect(jsonDecode(deviceEvents.current as String)['t'], 'ready');

    fbHost.sink.add([1, 0, 0, 0, 7, 42, 43]);
    expect(await deviceEvents.moveNext().timeout(const Duration(seconds: 2)), isTrue);
    expect(deviceEvents.current, [1, 0, 0, 0, 7, 42, 43]);
    fbDevice.sink.add([3, 0, 0, 0, 7, 0, 0, 0, 2]);
    expect(await hostEvents.moveNext().timeout(const Duration(seconds: 2)), isTrue);
    expect(hostEvents.current, [3, 0, 0, 0, 7, 0, 0, 0, 2]);

    await fbDevice.sink.close(1000, 'done');
    await _settle();
    expect(fallbackSessions, isEmpty);
    await hostEvents.cancel();
    await deviceEvents.cancel();
    await fbHost.sink.close().catchError((_) {});
    await device.sink.close();
    await host.sink.close();
  });

  test('rejects unminted fallback tokens and accepts HMAC-signed external tokens', () async {
    final client = HttpClient();
    addTearDown(client.close);
    final badReq = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/f/fb-notminted/host'),
    );
    final badRes = await badReq.close();
    await badRes.drain<void>();
    expect(badRes.statusCode, HttpStatus.unauthorized);

    const secret = 'test-fallback-hmac-secret';
    final externalServer = await startRelay(0, fallbackKey: secret);
    addTearDown(() => externalServer.close(force: true));
    final payload = base64UrlEncode(
      utf8.encode(
        jsonEncode({
          's': 'external-id',
          'e': DateTime.now().add(const Duration(minutes: 2)).millisecondsSinceEpoch,
        }),
      ),
    ).replaceAll('=', '');
    final sig = base64UrlEncode(
      Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(payload)).bytes,
    ).replaceAll('=', '');
    final token = 'fb-$payload.$sig';

    final fbHost = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${externalServer.port}/f/$token/host',
    );
    final fbDevice = IOWebSocketChannel.connect(
      'ws://127.0.0.1:${externalServer.port}/f/$token/device',
    );
    await Future.wait([fbHost.ready, fbDevice.ready]);
    expect(
      jsonDecode(await fbHost.stream.first.timeout(const Duration(seconds: 2)) as String)['t'],
      'ready',
    );
    await fbHost.sink.close();
    await fbDevice.sink.close();
  });
}
