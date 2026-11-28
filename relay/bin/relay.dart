// rhr relay: pairs a device bridge and a host CLI by session code and pipes
// text control messages between them. Binary tunnel payloads are rejected:
// they belong on the direct WebRTC data channel.
//
// Endpoints:
//   GET /s/<code>/device   — device bridge dials out here
//   GET /s/<code>/host     — host CLI connects here
//   GET /healthz
//
// The relay never parses tunnel frames. The one exception: the most recent
// TEXT frame from the device (the bridge's "info" hello carrying the VM
// service URI) is cached and replayed to a host that connects later, so
// connection order doesn't matter.
//
// It speaks plain ws and binds loopback by default. A session code grants the
// phone's VM service, so off this machine it must sit behind a TLS proxy;
// RHR_RELAY_BIND=0.0.0.0 opens it to the network for exactly that setup.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

final sessions = <String, Session>{};
final fallbackSessions = <String, FallbackSession>{};
const maxControlMessageBytes = 64 * 1024;
const maxFallbackBinaryBytes = 1024 * 1024;
const fallbackTokenTtl = Duration(minutes: 5);

/// The shape the CLI mints (bridge/lib/session_code.dart). Anything shorter
/// or hand-picked is guessable, and a session code is a bearer credential.
final sessionCodePattern = RegExp(
  r'^rhr-[2-9a-hjkmnp-z]{4}-[2-9a-hjkmnp-z]{4}-[2-9a-hjkmnp-z]{4}$',
);

/// A paired binary WebSocket channel minted on demand when direct WebRTC
/// fails (e.g. symmetric cellular CGNAT). Kept separate from signaling so
/// `/s/<code>` stays text-only unless `RHR_ALLOW_BINARY_PAYLOADS=1`.
class FallbackSession {
  FallbackSession({required this.expiresAt, this.onEmpty});

  final DateTime expiresAt;
  final void Function()? onEmpty;
  WebSocketChannel? device;
  WebSocketChannel? host;
  bool _readySent = false;

  bool get isEmpty => device == null && host == null;
  bool get isExpired => isEmpty && DateTime.now().isAfter(expiresAt);

  void attach(String role, WebSocketChannel ch) {
    if (role == 'device') {
      device?.sink.close(4001, 'replaced by new connection');
      device = ch;
    } else {
      host?.sink.close(4001, 'replaced by new connection');
      host = ch;
    }
    ch.stream.listen(
      (msg) {
        if (msg is List<int> && msg.length > maxFallbackBinaryBytes) {
          ch.sink.close(4003, 'fallback frame too large');
          return;
        }
        if (msg is String && utf8.encode(msg).length > maxControlMessageBytes) {
          ch.sink.close(4003, 'control message too large');
          return;
        }
        final peer = role == 'device' ? host : device;
        peer?.sink.add(msg);
      },
      onDone: () => _closed(role, ch),
      onError: (_) => _closed(role, ch),
    );
    if (!_readySent && device != null && host != null) {
      _readySent = true;
      const ready = '{"t":"ready"}';
      device!.sink.add(ready);
      host!.sink.add(ready);
    }
  }

  void _closed(String role, WebSocketChannel ch) {
    if (role == 'device' && identical(device, ch)) {
      device = null;
      host?.sink.close(4000, 'fallback peer disconnected');
      host = null;
      onEmpty?.call();
    } else if (role == 'host' && identical(host, ch)) {
      host = null;
      device?.sink.close(4000, 'fallback peer disconnected');
      device = null;
      onEmpty?.call();
    }
  }
}

String _mintFallbackToken() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  return 'fb-${base64UrlEncode(bytes).replaceAll('=', '')}';
}

bool _verifySignedFallbackToken(String token, String secret) {
  if (!token.startsWith('fb-')) return false;
  final parts = token.substring(3).split('.');
  if (parts.length != 2) return false;
  final payload = parts[0];
  final sigPart = parts[1];
  try {
    final expected = Hmac(sha256, utf8.encode(secret))
        .convert(utf8.encode(payload))
        .bytes;
    final actual = base64Url.decode(base64Url.normalize(sigPart));
    if (expected.length != actual.length) return false;
    var diff = 0;
    for (var i = 0; i < expected.length; i++) {
      diff |= expected[i] ^ actual[i];
    }
    if (diff != 0) return false;
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(payload))),
    );
    if (decoded is! Map<String, dynamic>) return false;
    final exp = decoded['e'];
    return exp is int && DateTime.now().millisecondsSinceEpoch < exp;
  } on Object {
    return false;
  }
}

void _sweepExpiredFallbacks() {
  fallbackSessions.removeWhere((_, session) => session.isExpired);
}

class Session {
  Session({
    this.onEmpty,
    this.allowBinaryPayloads = false,
    this.onFallbackRequest,
  });

  final void Function()? onEmpty;
  final bool allowBinaryPayloads;
  final String Function()? onFallbackRequest;
  WebSocketChannel? device;
  WebSocketChannel? host;
  String? lastDeviceInfo;

  void pipeDevice(WebSocketChannel ch) {
    device?.sink.close(4001, 'replaced by new connection');
    device = ch;
    ch.stream.listen(
      (msg) {
        if (!allowBinaryPayloads && msg is! String) {
          stderr.writeln('[relay] rejected binary payload from device');
          ch.sink.close(4002, 'binary payload disabled');
          return;
        }
        if (msg is String && utf8.encode(msg).length > maxControlMessageBytes) {
          stderr.writeln(
            '[relay] rejected oversized control message from device',
          );
          ch.sink.close(4003, 'control message too large');
          return;
        }
        if (_isInfoMessage(msg)) lastDeviceInfo = msg;
        host?.sink.add(msg);
      },
      onDone: () => _deviceClosed(ch),
      onError: (_) => _deviceClosed(ch),
    );
    final info = lastDeviceInfo;
    if (info != null && host != null) host!.sink.add(info);
  }

  void pipeHost(WebSocketChannel ch) {
    host = ch;
    ch.stream.listen(
      (msg) {
        if (!allowBinaryPayloads && msg is! String) {
          stderr.writeln('[relay] rejected binary payload from host');
          ch.sink.close(4002, 'binary payload disabled');
          return;
        }
        if (msg is String && utf8.encode(msg).length > maxControlMessageBytes) {
          stderr.writeln(
            '[relay] rejected oversized control message from host',
          );
          ch.sink.close(4003, 'control message too large');
          return;
        }
        if (msg is String && _isFallbackRequest(msg)) {
          final token = onFallbackRequest?.call();
          if (token != null) {
            final ready = jsonEncode({'t': 'fallback_ready', 'path': '/f/$token'});
            ch.sink.add(ready);
            device?.sink.add(ready);
            stderr.writeln('[relay] minted fallback channel');
            return;
          }
        }
        device?.sink.add(msg);
      },
      onDone: () => _hostClosed(ch),
      onError: (_) => _hostClosed(ch),
    );
    final info = lastDeviceInfo;
    if (info != null) ch.sink.add(info);
  }

  void _deviceClosed(WebSocketChannel ch) {
    stderr.writeln(
      '[relay] device channel done (code=${ch.closeCode} '
      'reason=${ch.closeReason})',
    );
    // A dead device's info is worse than none: a host attaching later would
    // tunnel to a VM service port that no longer exists.
    if (device == ch) {
      device = null;
      lastDeviceInfo = null;
      // The session is dead without a device: drop the host too so the
      // CLI's recovery loop re-dials and re-pairs when the device returns.
      host?.sink.close(4000, 'device disconnected');
      host = null;
      _maybeEvict();
    }
  }

  void _hostClosed(WebSocketChannel ch) {
    stderr.writeln(
      '[relay] host channel done (code=${ch.closeCode} '
      'reason=${ch.closeReason})',
    );
    if (host == ch) {
      host = null;
      _maybeEvict();
    }
  }

  void _maybeEvict() {
    if (device == null && host == null && lastDeviceInfo == null)
      onEmpty?.call();
  }
}

bool _isInfoMessage(Object message) {
  if (message is! String) return false;
  try {
    final decoded = jsonDecode(message);
    return decoded is Map && decoded['t'] == 'info';
  } on FormatException {
    return false;
  }
}

bool _isFallbackRequest(String message) {
  try {
    final decoded = jsonDecode(message);
    return decoded is Map && decoded['t'] == 'fallback_request';
  } on FormatException {
    return false;
  }
}

String _mintFallbackForRelay() {
  _sweepExpiredFallbacks();
  final token = _mintFallbackToken();
  late final FallbackSession created;
  created = FallbackSession(
    expiresAt: DateTime.now().add(fallbackTokenTtl),
    onEmpty: () {
      if (identical(fallbackSessions[token], created)) {
        fallbackSessions.remove(token);
      }
    },
  );
  fallbackSessions[token] = created;
  return token;
}

Session _sessionFor(
  String code, {
  bool allowBinaryPayloads = false,
  bool allowFallback = true,
}) {
  final existing = sessions[code];
  if (existing != null) return existing;
  late final Session created;
  created = Session(
    allowBinaryPayloads: allowBinaryPayloads,
    onFallbackRequest: allowFallback ? _mintFallbackForRelay : null,
    onEmpty: () {
      if (identical(sessions[code], created)) sessions.remove(code);
    },
  );
  sessions[code] = created;
  return created;
}

Future<HttpServer> startRelay(
  int port, {
  bool allowBinaryPayloads = false,
  bool allowFallback = true,
  String? fallbackKey,
  Object address = '127.0.0.1',
}) async {
  final handler = (Request req) {
    final seg = req.url.pathSegments;
    if (seg.length == 1 && seg[0] == 'healthz') return Response.ok('ok');
    if (seg.length == 3 && seg[0] == 'f') {
      final token = seg[1];
      final role = seg[2];
      if (role != 'device' && role != 'host') {
        return Response.notFound('bad role');
      }
      if (req.headers['origin'] != null) {
        return Response.forbidden('browser clients not allowed');
      }
      _sweepExpiredFallbacks();
      var fallback = fallbackSessions[token];
      if (fallback == null &&
          fallbackKey != null &&
          fallbackKey.isNotEmpty &&
          _verifySignedFallbackToken(token, fallbackKey)) {
        late final FallbackSession created;
        created = FallbackSession(
          expiresAt: DateTime.now().add(fallbackTokenTtl),
          onEmpty: () {
            if (identical(fallbackSessions[token], created)) {
              fallbackSessions.remove(token);
            }
          },
        );
        fallback = fallbackSessions[token] = created;
      }
      if (fallback == null) {
        return Response(HttpStatus.unauthorized, body: 'invalid fallback token');
      }
      final target = fallback;
      return webSocketHandler((WebSocketChannel ws, _) {
        stderr.writeln('[relay] fallback $role connected');
        target.attach(role, ws);
      })(req);
    }
    if (seg.length == 3 && seg[0] == 's') {
      final code = seg[1];
      final role = seg[2];
      if (role != 'device' && role != 'host')
        return Response.notFound('bad role');
      if (!sessionCodePattern.hasMatch(code)) {
        return Response(HttpStatus.badRequest, body: 'not a session code');
      }
      if (req.headers['origin'] != null) {
        return Response.forbidden('browser clients not allowed');
      }
      // One host per phone: a second is refused rather than allowed to
      // evict the first, as on the hosted relay.
      if (role == 'host' && sessions[code]?.host != null) {
        return Response(
          HttpStatus.conflict,
          body: 'busy: another host is connected to this device',
        );
      }
      return webSocketHandler((WebSocketChannel ws, _) {
        final s = _sessionFor(
          code,
          allowBinaryPayloads: allowBinaryPayloads,
          allowFallback: allowFallback,
        );
        stderr.writeln('[relay] $role connected');
        role == 'device' ? s.pipeDevice(ws) : s.pipeHost(ws);
      })(req);
    }
    return Response.notFound('not found');
  };

  return shelf_io.serve(handler, address, port);
}

Future<void> main(List<String> args) async {
  final port = int.parse(
    args.isNotEmpty ? args[0] : Platform.environment['PORT'] ?? '8123',
  );
  final address = Platform.environment['RHR_RELAY_BIND'] ?? '127.0.0.1';
  final server = await startRelay(
    port,
    allowBinaryPayloads:
        Platform.environment['RHR_ALLOW_BINARY_PAYLOADS'] == '1',
    fallbackKey: Platform.environment['RHR_FALLBACK_KEY'],
    address: address,
  );
  stderr.writeln('[relay] listening on $address:${server.port}');
}
