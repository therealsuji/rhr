// Device-side bridge. Call RhrBridge.start() early in main() (guard with
// kDebugMode in Flutter apps). Discovers the local Dart VM Service, dials out
// to the relay, and serves TCP tunnel channels pointed at the VM service.
//
// Pure Dart on purpose - no Flutter dependency, so it can be exercised in a
// desktop `dart run` during development.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:developer' show Service;
import 'dart:io';

import 'package:web_socket_channel/io.dart';
import 'package:webrtc_dart/webrtc_dart.dart';

import 'direct_signaling.dart';
import 'direct_webrtc.dart';
import 'session_link.dart';
import 'tunnel.dart';
import 'update_handler.dart';

export 'update_handler.dart';

class RhrBridge {
  RhrBridge._(
    this.relayUrl,
    this.sessionCode,
    this.assetStoreId,
    this.compatibility,
    this.preferDirect, [
    this.externalVmUri,
    this.host,
  ]);

  final String relayUrl;
  final String sessionCode;
  final String? assetStoreId;
  final Map<String, dynamic>? compatibility;
  final bool preferDirect;

  /// Top-level kind announced in the hello: "player" | "app" | "connector"
  /// (the CLI's gate routes on this).
  final String? host;

  /// When set, this bridge tunnels a DIFFERENT app's VM service (the M3
  /// connector mode: the target app's debug door was discovered out of
  /// band, e.g. via mDNS) instead of this isolate's own Service.getInfo().
  final Uri? externalVmUri;
  final _sockets = <int, Socket>{};
  final _subs = <int, StreamSubscription<Uint8List>>{};
  final _flow = FlowControl();
  // Data frames can arrive while the VM-service TCP connect for their channel
  // is still in flight; they buffer here until the socket is ready.
  final _pending = <int, List<int>>{};
  IOWebSocketChannel? _ws;
  bool _stopped = false;
  Completer<void>? _wake;

  static RhrBridge? _instance;

  /// The running bridge, if [start] has been called.
  static RhrBridge? get instance => _instance;

  /// Host-provided hook for over-the-wire APK updates, matching the Android
  /// player's `RhrSessionService.updateHandlerFactory`. Left null, update
  /// frames are ignored and the CLI surfaces its "did not acknowledge"
  /// timeout, which is the correct behaviour for a host that ships no
  /// updater.
  static RhrUpdateHandlerFactory? updateHandlerFactory;

  /// The handler for the current session, built on the first update message.
  RhrUpdateHandler? _updater;

  /// Notified whenever the CLI reports a progress phase.
  ///
  /// On a phone the equivalent state drives the overlay's progress card. A
  /// desktop host can use it to assert the sequence the CLI really sends,
  /// which is how the banner wording is checked without a phone in hand.
  static void Function({
    required String phase,
    required int done,
    required int total,
    required String message,
  })?
  onProgress;

  /// Gracefully closes the relay connection and stops reconnecting. Used by
  /// the desktop fake device on SIGTERM so the relay sees a clean close
  /// (equivalent to a phone process dying, minus the abrupt TCP drop).
  Future<void> dispose() async {
    _stopped = true;
    try {
      await _ws?.sink.close(1000, 'dispose');
    } catch (_) {}
    if (identical(_instance, this)) _instance = null;
  }

  /// Starts the bridge and keeps it connected (with backoff) forever.
  /// [relayUrl] like `ws://relay.example.com:8123`.
  /// [assetStoreId] and [compatibility] are announced in the info message so
  /// the CLI's compatibility gate can pass on desktop/testing devices
  /// (the Android player supplies these from BuildConfig).
  static RhrBridge start({
    required String relayUrl,
    required String sessionCode,
    String? assetStoreId,
    Map<String, dynamic>? compatibility,
    bool preferDirect = false,
  }) {
    final existing = _instance;
    if (existing != null && !existing._stopped) return existing;
    final b = RhrBridge._(
      relayUrl,
      sessionCode,
      assetStoreId,
      compatibility,
      preferDirect,
    );
    _instance = b;
    unawaited(b._run());
    return b;
  }

  /// Connector mode: tunnel a DIFFERENT app's VM service (discovered out of
  /// band — the target app contains no rhr code at all). [vmUri] points at
  /// the target's debug door, e.g. http://127.0.0.1:42595/<auth>/.
  static RhrBridge startExternal({
    required String relayUrl,
    required String sessionCode,
    required Uri vmUri,
    String? assetStoreId,
    Map<String, dynamic>? compatibility,
    bool preferDirect = false,
    String host = 'connector',
  }) {
    final existing = _instance;
    if (existing != null && !existing._stopped) return existing;
    final b = RhrBridge._(
      relayUrl,
      sessionCode,
      assetStoreId,
      compatibility,
      preferDirect,
      vmUri,
      host,
    );
    _instance = b;
    unawaited(b._run());
    return b;
  }

  Future<void> _run() async {
    // The VM service can take a moment to come up in a freshly launched app.
    Uri? vm;
    while (vm == null) {
      vm = externalVmUri ?? (await Service.getInfo()).serverUri;
      if (vm == null) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }
    final vmUri = vm;
    var backoff = const Duration(seconds: 1);

    while (!_stopped) {
      try {
        final ws = IOWebSocketChannel.connect(
          '$relayUrl/s/$sessionCode/device',
          pingInterval: const Duration(seconds: 20),
        );
        _ws = ws;
        await ws.ready;
        backoff = const Duration(seconds: 1);
        _log('connected to relay, vm=$vmUri');

        DirectWebRtcPeer? direct;
        WebSocket? fallbackSocket;
        StreamSubscription<Object?>? fallbackSub;
        var directReady = false;
        var fallbackReady = false;
        var directStarted = false;
        var directFailed = false;
        var sessionEnded = false;

        Future<void> closeFallback() async {
          fallbackReady = false;
          final sub = fallbackSub;
          fallbackSub = null;
          await sub?.cancel();
          final sock = fallbackSocket;
          fallbackSocket = null;
          try {
            await sock?.close(1000, 'fallback closed');
          } catch (_) {}
        }

        void failDirect(String reason, {bool notifyPeer = true}) {
          if (!preferDirect || directFailed || sessionEnded) return;
          directFailed = true;
          directReady = false;
          _log('direct WebRTC session failed: $reason');
          if (notifyPeer) {
            try {
              ws.sink.add(DirectErrorSignal(reason).encode());
            } catch (_) {}
          }
          // Keep signaling open when direct failed before opening so the host
          // can negotiate a relay fallback channel on this same session.
          if (fallbackReady) {
            unawaited(closeFallback());
            unawaited(ws.sink.close(4004, 'relay fallback failed'));
          }
        }

        Future<void> sendFrame(Uint8List frame) async {
          if (!preferDirect) {
            ws.sink.add(frame);
            return;
          }
          final fb = fallbackSocket;
          if (fallbackReady && fb != null) {
            try {
              fb.add(frame);
            } catch (error) {
              failDirect('relay fallback payload send failed: $error');
            }
            return;
          }
          final peer = direct;
          if (!directReady || peer == null) {
            const reason = 'tunnel payload produced before WebRTC was ready';
            failDirect(reason);
            return;
          }
          try {
            await peer.send(frame);
          } catch (error) {
            final reason = 'direct WebRTC payload send failed: $error';
            failDirect(reason);
          }
        }

        void handleFrame(Object raw) {
          final ({int op, int channel, Uint8List payload}) f;
          try {
            f = decodeFrame(raw as List<int>);
            if (f.op == opAck) decodeAckCount(f.payload);
          } on FormatException catch (error) {
            // A frame the protocol cannot produce. Dropping the session is
            // the developer's problem; crashing the app over it is not.
            failDirect('malformed tunnel frame: $error');
            return;
          }
          switch (f.op) {
            case opOpen when f.payload.isNotEmpty:
              // Device control and native logs live in the Android player;
              // a pure-Dart host has neither, and says so.
              final why = targetRefusal(
                f.payload.first,
                'This host is the pure-Dart RHR bridge, which has no device '
                'control or native log. Use the RHR player on an Android phone.',
              );
              unawaited(() async {
                await sendFrame(encodeFrame(opData, f.channel, why));
                await sendFrame(encodeFrame(opClose, f.channel));
              }());
            case opOpen:
              _pending[f.channel] = [];
              unawaited(_openChannel(ws, f.channel, vmUri, sendFrame));
            case opData:
              final sock = _sockets[f.channel];
              if (sock != null) {
                sock.add(f.payload);
              } else {
                final pending = _pending[f.channel];
                // An honest developer stays inside one flow-control window
                // until the VM socket opens; one that does not gets the
                // channel closed rather than this process's memory.
                if (pending != null &&
                    pending.length + f.payload.length > windowBytes) {
                  _pending.remove(f.channel);
                  unawaited(sendFrame(encodeFrame(opClose, f.channel)));
                  return;
                }
                pending?.addAll(f.payload);
              }
              // Ack on receipt: buffered bytes are bounded by the window.
              unawaited(sendFrame(encodeAck(f.channel, f.payload.length)));
            case opUpdateData:
              // The payload of an APK transfer, not tunnel traffic. Ack it
              // here rather than in the handler: the CLI's flow-control
              // window is what keeps a ~60 MB stream from outrunning the
              // device, and it must not depend on an implementation
              // remembering to open it.
              _updater?.handleData(f.payload);
              unawaited(sendFrame(encodeAck(f.channel, f.payload.length)));
            case opAck:
              _flow.acked(f.channel, decodeAckCount(f.payload));
            case opClose:
              _pending.remove(f.channel);
              _flow.forget(f.channel);
              _subs.remove(f.channel)?.cancel();
              _sockets.remove(f.channel)?.destroy();
          }
        }

        // [answers] names the CLI hello this info replies to. The relay
        // replays the last info to every CLI that connects, so an attaching
        // CLI waits for one addressed to it.
        void announce({String? answers}) => ws.sink.add(
          jsonEncode({
            't': 'info',
            'vm': vmUri.toString(),
            'host': host,
            if (assetStoreId != null) 'assetStoreId': assetStoreId,
            if (compatibility != null) 'compatibility': compatibility,
            if (answers != null) 'answers': answers,
          }),
        );
        announce();

        if (preferDirect) {
          direct = DirectWebRtcPeer(
            onSignal: (signal) {
              try {
                ws.sink.add(signal.encode());
              } on StateError {
                // Relay shutdown is handled by the outer reconnect loop.
              }
            },
          );
          direct.messages.listen(
            handleFrame,
            onError: (Object error) {
              failDirect('direct WebRTC receive failed: $error');
            },
          );
          // Not disconnected: one unanswered consent check reports it, and
          // it recovers on its own (see direct_session_transport.dart).
          // Tearing down on it aborted handshakes a busy machine was about
          // to finish. ICE reports failed after six misses in a row.
          direct.connectionStates.listen((state) {
            if (state == PeerConnectionState.failed ||
                state == PeerConnectionState.closed) {
              failDirect('direct WebRTC connection ${state.name}');
            }
          });
        }

        Future<void> startFallback(String? path, String? url) async {
          final target = resolveFallbackEndpoint(
            relayUrl,
            path: path,
            url: url,
            role: 'device',
          );
          if (target == null) {
            _log('ignoring invalid fallback endpoint');
            return;
          }
          await closeFallback();
          directReady = false;
          final oldPeer = direct;
          direct = null;
          if (oldPeer != null) unawaited(oldPeer.close());
          directFailed = false;
          try {
            final sock = await WebSocket.connect(
              target,
              compression: CompressionOptions.compressionOff,
            ).timeout(const Duration(seconds: 15));
            if (sessionEnded) {
              await sock.close(1000, 'session ended');
              return;
            }
            sock.pingInterval = const Duration(seconds: 20);
            fallbackSocket = sock;
            fallbackSub = sock.listen(
              (data) {
                if (data is String) {
                  if (!fallbackReady && _isFallbackBarrierReady(data)) {
                    fallbackReady = true;
                    _log('relay fallback payload path is ready');
                  }
                  return;
                }
                if (data is List<int>) {
                  handleFrame(data);
                }
              },
              onDone: () {
                if (!sessionEnded && identical(fallbackSocket, sock)) {
                  failDirect('relay fallback closed', notifyPeer: false);
                }
              },
              onError: (Object error) {
                if (!sessionEnded && identical(fallbackSocket, sock)) {
                  failDirect('relay fallback error: $error', notifyPeer: false);
                }
              },
            );
          } catch (error) {
            failDirect('relay fallback connect failed: $error');
          }
        }

        await for (final msg in ws.stream) {
          if (msg is String) {
            final fallback = _parseFallbackReady(msg);
            if (preferDirect && fallback != null) {
              unawaited(startFallback(fallback.path, fallback.url));
              continue;
            }
            final hello = _helloConnection(msg);
            if (hello != null) announce(answers: hello);
            final offerPeer = direct;
            if (preferDirect &&
                offerPeer != null &&
                !directStarted &&
                _isHello(msg)) {
              directStarted = true;
              unawaited(
                offerPeer
                    .startOffer()
                    .then<void>((_) async {
                      try {
                        await offerPeer.waitUntilOpen(
                          timeout: const Duration(seconds: 20),
                        );
                        if (directFailed || sessionEnded || fallbackReady) {
                          return;
                        }
                        directReady = true;
                        _log('direct WebRTC/STUN path is ready');
                      } catch (error) {
                        if (!fallbackReady) {
                          failDirect('direct WebRTC path unavailable: $error');
                        }
                      }
                    })
                    .catchError((error) {
                      if (!fallbackReady) {
                        failDirect('direct WebRTC offer failed: $error');
                      }
                    }),
              );
            }
            final signalPeer = direct;
            if (signalPeer != null) {
              try {
                final signal = DirectSignal.decode(msg);
                switch (signal) {
                  case DirectDescriptionSignal(:final type):
                    if (type == 'answer') {
                      unawaited(
                        signalPeer.acceptAnswer(signal).catchError((
                          Object error,
                        ) {
                          failDirect('direct WebRTC answer failed: $error');
                        }),
                      );
                    }
                  case DirectCandidateSignal():
                    unawaited(
                      signalPeer.addCandidate(signal).catchError((
                        Object error,
                      ) {
                        failDirect('direct ICE candidate failed: $error');
                      }),
                    );
                  case DirectEndSignal():
                    break;
                  case DirectErrorSignal(:final message):
                    failDirect(message, notifyPeer: false);
                }
              } on FormatException {
                // Other text is the normal application-level control channel.
              }
            }
            _handleUpdateControl(msg, ws, sendFrame);
            continue;
          }
          if (preferDirect) {
            const reason = 'relay sent binary payload in direct-only mode';
            failDirect(reason);
            throw StateError(reason);
          }
          handleFrame(msg);
        }
        sessionEnded = true;
        await closeFallback();
        await direct?.close();
        direct = null;
        directReady = false;
      } catch (e) {
        _log('relay connection error: $e');
      }
      // Snapshot: destroy() fires onDone handlers that remove entries from
      // _sockets, which would be concurrent modification mid-iteration.
      for (final s in _sockets.values.toList()) {
        s.destroy();
      }
      _sockets.clear();
      _pending.clear();
      for (final s in _subs.values.toList()) {
        s.cancel();
      }
      _subs.clear();
      _flow.clear();
      // The handler holds this session's send functions and half a transfer.
      // A reconnect starts a new one.
      _updater = null;
      if (_stopped) break;
      // Backoff, but let kick() cut it short (e.g. app came back to
      // foreground after Android froze us — reconnect immediately).
      final wake = _wake = Completer<void>();
      await Future.any([Future<void>.delayed(backoff), wake.future]);
      _wake = null;
      backoff *= 2;
      if (backoff > const Duration(seconds: 30)) {
        backoff = const Duration(seconds: 30);
      }
    }
  }

  /// Routes `update_begin` / `update_commit` to the host's update handler,
  /// building one on the first message of a transfer.
  ///
  /// Anything else — hello, ping, progress, host_gone — is not ours; the
  /// session's other machinery handles it and this returns quietly. A host
  /// with no [updateHandlerFactory] ignores update messages entirely, which
  /// the CLI reports as an update the device did not acknowledge.
  void _handleUpdateControl(
    String message,
    IOWebSocketChannel ws,
    Future<void> Function(Uint8List frame) sendFrame,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(message);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    final kind = decoded['t'];
    // The phase the CLI wants shown. The bridge has no screen, but a
    // host does — on Android this is what draws the progress card — and a
    // desktop stand-in can assert the sequence, which is the only way the
    // banner wording gets checked without someone holding a phone.
    if (kind == 'progress') {
      onProgress?.call(
        phase: decoded['phase'] as String? ?? '',
        done: decoded['done'] as int? ?? 0,
        total: decoded['total'] as int? ?? 0,
        message: decoded['message'] as String? ?? '',
      );
      return;
    }
    if (kind != 'update_begin' && kind != 'update_commit') return;

    final updater =
        _updater ??= updateHandlerFactory?.call(
          sendText: (text) {
            try {
              ws.sink.add(text);
            } on StateError {
              // The socket closed under us; the reconnect loop owns this.
            }
          },
          sendBinary: (frame) => unawaited(sendFrame(frame)),
        );
    if (updater == null) return;
    try {
      if (kind == 'update_begin') {
        updater.handleBegin(decoded);
      } else {
        updater.handleCommit(decoded);
      }
    } catch (error) {
      _log('update message failed: $error');
    }
  }

  Future<void> _openChannel(
    IOWebSocketChannel ws,
    int channel,
    Uri vm,
    Future<void> Function(Uint8List frame) sendFrame,
  ) async {
    try {
      final sock = await Socket.connect(vm.host, vm.port);
      final buffered = _pending.remove(channel);
      if (buffered == null) {
        // Channel was closed while we were connecting.
        sock.destroy();
        return;
      }
      sock.done.catchError((_) {});
      if (buffered.isNotEmpty) sock.add(buffered);
      _sockets[channel] = sock;
      late final StreamSubscription<Uint8List> sub;
      sub = sock.listen(
        (data) {
          unawaited(sendFrame(encodeFrame(opData, channel, data)));
          if (_flow.sent(channel, data.length)) {
            sub.pause();
            _flow.onWindowOpen(channel, sub.resume);
          }
        },
        onDone: () {
          _subs.remove(channel);
          _flow.forget(channel);
          if (_sockets.remove(channel) != null) {
            unawaited(sendFrame(encodeFrame(opClose, channel)));
          }
        },
        onError: (_) {
          _subs.remove(channel);
          _flow.forget(channel);
          if (_sockets.remove(channel) != null) {
            unawaited(sendFrame(encodeFrame(opClose, channel)));
          }
        },
      );
      _subs[channel] = sub;
    } catch (e) {
      _log('channel $channel: VM service connect failed: $e');
      unawaited(sendFrame(encodeFrame(opClose, channel)));
    }
  }

  /// Skips any pending reconnect backoff. Call on app resume.
  void kick() {
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void stop() {
    _stopped = true;
    _ws?.sink.close();
    if (identical(_instance, this)) _instance = null;
  }

  void _log(String m) => print('[rhr_bridge] $m');

  static bool _isHello(String message) {
    try {
      final decoded = jsonDecode(message);
      return decoded is Map<String, dynamic> && decoded['t'] == 'hello';
    } on FormatException {
      return false;
    }
  }

  /// The connection id of a CLI hello, or null for anything else.
  static String? _helloConnection(String message) {
    if (!_isHello(message)) return null;
    final id = (jsonDecode(message) as Map<String, dynamic>)['connectionId'];
    return id is String ? id : null;
  }

  static ({String? path, String? url})? _parseFallbackReady(String message) {
    if (!message.contains('"fallback_ready"')) return null;
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map<String, dynamic> ||
          decoded['t'] != 'fallback_ready') {
        return null;
      }
      final path = decoded['path'];
      final url = decoded['url'];
      return (
        path: path is String ? path : null,
        url: url is String ? url : null,
      );
    } on FormatException {
      return null;
    }
  }

  static bool _isFallbackBarrierReady(String message) {
    try {
      final decoded = jsonDecode(message);
      return decoded is Map<String, dynamic> && decoded['t'] == 'ready';
    } on FormatException {
      return false;
    }
  }
}
