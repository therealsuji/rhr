import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rhr_bridge/direct_signaling.dart';
import 'package:rhr_bridge/direct_webrtc.dart';
import 'package:rhr_bridge/session_link.dart';
import 'package:webrtc_dart/webrtc_dart.dart';

import 'relay_race.dart';

final class DirectTransportFailure implements Exception {
  const DirectTransportFailure(
    this.message, {
    this.transient = false,
    this.noPath = false,
  });

  final String message;

  /// Whether retrying could plausibly succeed.
  ///
  /// Network and data-channel failures can recover with a new connection.
  /// Protocol violations remain fatal.
  final bool transient;

  /// Signaling finished and both ends had each other's candidates, but no
  /// candidate pair ever connected. Repeated, this means the two networks
  /// cannot reach each other directly (strict NATs, blocked UDP), which no
  /// retry fixes.
  final bool noPath;

  @override
  String toString() => message;
}

/// Uses the relay for text control messages and WebRTC for tunnel payloads,
/// automatically falling back to a dedicated binary-WS relay channel (`/f/...`)
/// when direct ICE cannot connect (e.g. symmetric cellular CGNAT).
/// Binary frames on the signaling socket remain protocol errors.
final class DirectSessionTransport implements SessionTransport {
  DirectSessionTransport(
    this._relay, {
    this.offerTimeout = const Duration(seconds: 20),
    this.connectionTimeout = const Duration(seconds: 20),
    this.fallbackTimeout = const Duration(seconds: 15),
    this.fallbackBaseUrl,
    this.allowRelayFallback = true,
  }) {
    _payloadReady.future.ignore();
    unawaited(
      _relay.selectedRelay.then<void>(
        (relay) => _selectedRelayUrl = relay,
        onError: (_, _) {},
      ),
    );
    _directZone = Zone.current.fork(
      specification: ZoneSpecification(
        handleUncaughtError: (self, parent, zone, error, stack) {
          if (_fallbackAttempted) return;
          _fail('direct WebRTC runtime failure: $error', stack: stack);
        },
      ),
    );
    _directZone.run(() {
      _peer = DirectWebRtcPeer(
        onSignal: (signal) {
          if (_fallbackAttempted) return;
          try {
            _relay.sendControl(signal.encode());
          } on Object catch (error, stack) {
            _fail('direct signaling failed: $error', stack: stack);
          }
        },
      );
      _peer.messages.listen(
        (frame) {
          if (_fallbackAttempted) return;
          if (!_directReady) {
            _fail('direct payload arrived before WebRTC became ready');
            return;
          }
          if (!_events.isClosed) _events.add(frame);
        },
        onError: (Object error, StackTrace stack) {
          if (_fallbackAttempted) return;
          _fail('direct WebRTC receive failed: $error', stack: stack);
        },
      );
      _peer.connectionStates.listen((state) {
        if (_closed || _failure != null || _fallbackAttempted) return;
        // `disconnected` is transient by definition: the ICE layer raises it on
        // a SINGLE missed consent check — one STUN binding request with a 2s
        // wait and no retransmit — and clears it again on the next success.
        // During a 50MB asset push a 2s blip is ordinary, so treating it as
        // fatal tore down healthy sessions. Real loss still arrives as
        // `failed`, which the ICE layer raises only after six consecutive
        // misses, roughly the 30s RFC 7675 allows before consent expires.
        // `closed` is the device tearing its peer down on purpose: it does
        // that when it replaces the session (connector mode adopting a new
        // target VM), when the user taps Disconnect, or when its own relay
        // socket drops — and in all but the second case it redials within a
        // second. That is a reason to re-dial and renegotiate, not to quit.
        // No direct_error goes back either: it would land on the device's
        // replacement session and fail that one too.
        if (state == PeerConnectionState.closed) {
          _fail(
            'direct WebRTC connection closed by the device',
            notifyPeer: false,
            transient: true,
          );
        } else if (state == PeerConnectionState.failed) {
          // An established path can also recover after a network interruption.
          _fail(
            'direct WebRTC connection failed',
            transient: true,
            unreachable: true,
          );
        }
      });
      _relaySubscription = _relay.controlStream.listen(
        _onRelayControl,
        onDone: _relayClosed,
        onError: (Object error, StackTrace stack) {
          _fail('direct-only relay protocol failed: $error', stack: stack);
        },
      );
    });
  }

  final RelayControlTransport _relay;
  final Duration offerTimeout;
  final Duration connectionTimeout;
  final Duration fallbackTimeout;
  final String? fallbackBaseUrl;
  final bool allowRelayFallback;
  final _events = StreamController<Object>();
  final _payloadReady = Completer<void>();
  late final Zone _directZone;
  late final DirectWebRtcPeer _peer;
  late final StreamSubscription<String> _relaySubscription;
  Timer? _offerTimer;
  Timer? _candidateTimer;
  Timer? _fallbackTimer;
  DirectDescriptionSignal? _pendingOffer;
  Future<void>? _negotiation;
  String? _selectedRelayUrl;
  WebSocket? _fallbackSocket;
  StreamSubscription<Object?>? _fallbackSubscription;
  var _remoteCandidatesComplete = false;
  var _directReady = false;
  var _fallbackAttempted = false;
  var _fallbackReady = false;

  /// How far direct negotiation got. A direct path that dies silently is the
  /// hardest failure here to act on — "direct WebRTC connection failed" says
  /// nothing about whether the offer never arrived, candidates never
  /// finished gathering, or DTLS never completed — so every failure names
  /// the last stage reached.
  var _stage = 'waiting for the device to announce itself';
  var _closed = false;
  DirectTransportFailure? _failure;

  @override
  Stream<Object> get stream => _events.stream;

  @override
  Future<String> get selectedRelay => _relay.selectedRelay;

  @override
  Future<void> get payloadReady => _payloadReady.future;

  @override
  String? get closeReason => _relay.closeReason;

  @override
  void sendControl(String message) {
    // Deliberately NOT gated on _failure, unlike sendPayload below. Control
    // text rides the relay and never touches WebRTC, so a dead payload path
    // says nothing about whether this can be delivered — _fail itself sends
    // its peer notification through _relay.sendControl for that reason.
    //
    // Gating it here meant a WebRTC failure silently took out the farewell
    // (host_gone), the presence heartbeat (ping) and the re-signaling that
    // would have rebuilt the very channel that died.
    if (_closed) throw StateError('direct session transport is closed');
    _relay.sendControl(message);
  }

  @override
  Future<void> sendPayload(Uint8List message) async {
    final failure = _failure;
    if (failure != null) throw failure;
    if (_closed) throw StateError('direct session transport is closed');
    if (_fallbackReady) {
      final socket = _fallbackSocket;
      if (socket == null) {
        throw const DirectTransportFailure(
          'relay fallback payload path is closed',
          transient: true,
        );
      }
      try {
        socket.add(message);
      } on Object catch (error, stack) {
        final failure = DirectTransportFailure(
          'relay fallback payload send failed: $error',
          transient: true,
        );
        _fail(failure.message, stack: stack, transient: true);
        throw failure;
      }
      return;
    }
    if (!_directReady) {
      throw const DirectTransportFailure(
        'direct WebRTC payload path is not ready',
      );
    }
    try {
      // No deadline here: the peer fails a send only when the phone stops
      // acknowledging data, which is what separates a dead path from a
      // slow cellular link still moving the backlog.
      await _peer.send(message);
    } on Object catch (error, stack) {
      final failure = DirectTransportFailure(
        'direct WebRTC payload send failed: $error',
        transient: true,
      );
      _fail(failure.message, stack: stack, transient: true);
      throw failure;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _offerTimer?.cancel();
    _candidateTimer?.cancel();
    _fallbackTimer?.cancel();
    if (!_payloadReady.isCompleted) {
      _payloadReady.completeError(
        const DirectTransportFailure(
          'session closed before the direct WebRTC payload path was ready',
        ),
      );
    }
    await _relaySubscription.cancel();
    await _fallbackSubscription?.cancel();
    try {
      await _fallbackSocket?.close(1000, 'session closed');
    } catch (_) {}
    _fallbackSocket = null;
    await _peer.close();
    if (!_events.isClosed) await _events.close();
    await _relay.close();
  }

  void _onRelayControl(String message) {
    final decoded = _decodeControl(message);
    switch (decoded) {
      case DirectSignal signal:
        if (_fallbackAttempted) return;
        unawaited(
          _handleSignal(signal).catchError((Object error, StackTrace stack) {
            if (_fallbackAttempted) return;
            _fail(
              'direct WebRTC negotiation failed: $error',
              stack: stack,
              transient: error is TimeoutException,
              unreachable: error is TimeoutException,
            );
          }),
        );
      case _FallbackReady():
        if (!_fallbackAttempted || _fallbackReady || _closed || _failure != null) {
          return;
        }
        unawaited(_connectFallback(decoded));
      case _DeviceInfo():
        if (_pendingOffer == null && !_directReady && !_fallbackAttempted)
          _offerTimer ??= Timer(
            offerTimeout,
            () => _fail(
              'device did not offer a direct WebRTC payload path',
              transient: true,
            ),
          );
        if (!_events.isClosed) _events.add(message);
      case _ApplicationControl():
        if (!_events.isClosed) _events.add(message);
      case _InvalidDirectControl(:final error):
        if (!_fallbackAttempted) {
          _fail('invalid direct signaling message: $error');
        }
    }
  }

  Future<void> _handleSignal(DirectSignal signal) async {
    switch (signal) {
      case DirectDescriptionSignal(:final type):
        if (type != 'offer') {
          throw const FormatException(
            'device sent an unexpected direct answer',
          );
        }
        _offerTimer?.cancel();
        _stage = 'offer received, gathering remote ICE candidates';
        _pendingOffer = signal;
        _candidateTimer ??= Timer(
          connectionTimeout,
          () => _fail(
            'device did not finish gathering direct ICE candidates',
            transient: true,
          ),
        );
        await _startNegotiationWhenReady();
      case DirectCandidateSignal():
        await _peer.addCandidate(signal);
      case DirectEndSignal():
        _stage = 'remote candidates complete, negotiating';
        _remoteCandidatesComplete = true;
        _candidateTimer?.cancel();
        await _startNegotiationWhenReady();
      case DirectErrorSignal(:final message):
        // Recreate the channel after a failure reported by the phone.
        _fail(
          'device direct transport failed: $message',
          notifyPeer: false,
          transient: true,
          unreachable: true,
        );
    }
  }

  Future<void> _startNegotiationWhenReady() async {
    final offer = _pendingOffer;
    if (offer == null || !_remoteCandidatesComplete) return;
    final negotiation = _negotiation ??= _negotiate(offer);
    await negotiation;
  }

  Future<void> _negotiate(DirectDescriptionSignal offer) async {
    await _peer.acceptOffer(offer);
    if (_closed || _failure != null || _fallbackAttempted) return;
    _stage = _connectingStage;
    await _peer.waitUntilOpen(timeout: connectionTimeout);
    if (_closed || _failure != null || _fallbackAttempted) return;
    _directReady = true;
    _stage = 'open';
    if (!_payloadReady.isCompleted) _payloadReady.complete();
    stderr.writeln('[rhr] direct WebRTC/STUN payload path is ready');
  }

  static const _connectingStage =
      'offer accepted, waiting for the data channel to open';
  static const _fallbackStage =
      'direct path unavailable, opening relay fallback';

  String? _effectiveFallbackBase() {
    final candidate = fallbackBaseUrl ?? _selectedRelayUrl;
    if (candidate == null) return null;
    final parsed = Uri.tryParse(candidate);
    if (parsed == null || !isAllowedRelay(parsed)) return null;
    return candidate;
  }

  bool _beginFallback(String reason) {
    if (!allowRelayFallback || _fallbackAttempted || _closed) return false;
    if (_effectiveFallbackBase() == null) return false;
    _fallbackAttempted = true;
    _stage = _fallbackStage;
    _offerTimer?.cancel();
    _candidateTimer?.cancel();
    unawaited(_peer.close());
    stderr.writeln(
      '[rhr] direct WebRTC path unavailable ($reason); falling back to relay',
    );
    try {
      _relay.sendControl(jsonEncode(const {'t': 'fallback_request'}));
    } on Object catch (error, stack) {
      _fail(
        'could not request relay fallback: $error',
        stack: stack,
        transient: true,
        unreachable: true,
      );
      return true;
    }
    _fallbackTimer = Timer(
      fallbackTimeout,
      () => _fail(
        'relay fallback did not become ready',
        transient: true,
        unreachable: true,
      ),
    );
    return true;
  }

  Future<void> _connectFallback(_FallbackReady ready) async {
    final base = _effectiveFallbackBase();
    final target = base == null
        ? null
        : resolveFallbackEndpoint(
            base,
            path: ready.path,
            url: ready.url,
            role: 'host',
          );
    if (target == null) {
      _fail(
        'relay offered an invalid fallback endpoint',
        transient: true,
        unreachable: true,
      );
      return;
    }
    try {
      final socket = await WebSocket.connect(
        target,
        compression: CompressionOptions.compressionOff,
      ).timeout(fallbackTimeout);
      if (_closed || _failure != null) {
        await socket.close(1000, 'session closed');
        return;
      }
      socket.pingInterval = const Duration(seconds: 20);
      _fallbackSocket = socket;
      _fallbackSubscription = socket.listen(
        (message) {
          if (_closed || _failure != null) return;
          if (message is String) {
            if (!_fallbackReady && _isFallbackBarrierReady(message)) {
              _fallbackReady = true;
              _stage = 'open';
              _fallbackTimer?.cancel();
              if (!_payloadReady.isCompleted) _payloadReady.complete();
              stderr.writeln('[rhr] relay fallback payload path is ready');
            }
            return;
          }
          if (message is List<int>) {
            if (!_fallbackReady) {
              _fail(
                'relay fallback payload arrived before ready',
                transient: true,
              );
              return;
            }
            if (!_events.isClosed) {
              _events.add(
                message is Uint8List ? message : Uint8List.fromList(message),
              );
            }
          }
        },
        onDone: () {
          if (!_closed && identical(_fallbackSocket, socket)) {
            _fail(
              'relay fallback connection closed',
              notifyPeer: false,
              transient: true,
              unreachable: !_fallbackReady,
            );
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!_closed && identical(_fallbackSocket, socket)) {
            _fail(
              'relay fallback connection failed: $error',
              stack: stack,
              notifyPeer: false,
              transient: true,
              unreachable: !_fallbackReady,
            );
          }
        },
      );
    } on Object catch (error, stack) {
      _fail(
        'relay fallback connect failed: $error',
        stack: stack,
        transient: true,
        unreachable: true,
      );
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

  /// [unreachable] marks a failure that, while ICE was still connecting,
  /// means no candidate pair worked (see [DirectTransportFailure.noPath]).
  void _fail(
    String message, {
    StackTrace? stack,
    bool notifyPeer = true,
    bool transient = false,
    bool unreachable = false,
  }) {
    if (_closed || _failure != null) return;
    if (unreachable &&
        _stage == _connectingStage &&
        _beginFallback(message)) {
      return;
    }
    final failure = _failure = DirectTransportFailure(
      _stage == 'open' ? message : '$message (stage: $_stage)',
      transient: transient,
      noPath:
          unreachable &&
          (_stage == _connectingStage || _stage == _fallbackStage),
    );
    _directReady = false;
    _fallbackReady = false;
    _offerTimer?.cancel();
    _candidateTimer?.cancel();
    _fallbackTimer?.cancel();
    if (!_payloadReady.isCompleted) {
      _payloadReady.completeError(failure, stack ?? StackTrace.current);
    }
    if (notifyPeer) {
      try {
        _relay.sendControl(DirectErrorSignal(message).encode());
      } catch (_) {}
    }
    if (!_events.isClosed) {
      _events.addError(failure, stack ?? StackTrace.current);
    }
    unawaited(_peer.close());
    final socket = _fallbackSocket;
    _fallbackSocket = null;
    if (socket != null) {
      unawaited(socket.close(1000, 'session failed').catchError((_) {}));
    }
  }

  void _relayClosed() {
    final failure = _failure ??= const DirectTransportFailure(
      'signaling relay closed; reconnect to the phone',
      transient: true,
    );
    _directReady = false;
    _fallbackReady = false;
    _fallbackTimer?.cancel();
    final socket = _fallbackSocket;
    _fallbackSocket = null;
    if (socket != null) {
      unawaited(socket.close(1000, 'signaling closed').catchError((_) {}));
    }
    if (!_payloadReady.isCompleted) _payloadReady.completeError(failure);
    if (!_events.isClosed) unawaited(_events.close());
  }

  static Object _decodeControl(String message) {
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map<String, dynamic>) return const _ApplicationControl();
      final type = decoded['t'];
      if (type == 'info') return const _DeviceInfo();
      if (type == 'fallback_ready') {
        final path = decoded['path'];
        final url = decoded['url'];
        return _FallbackReady(
          path: path is String ? path : null,
          url: url is String ? url : null,
        );
      }
      if (type is! String || !type.startsWith('direct_')) {
        return const _ApplicationControl();
      }
      try {
        return DirectSignal.decode(decoded);
      } on FormatException catch (error) {
        return _InvalidDirectControl(error);
      }
    } on FormatException {
      return const _ApplicationControl();
    }
  }
}

final class _DeviceInfo {
  const _DeviceInfo();
}

final class _FallbackReady {
  const _FallbackReady({this.path, this.url});

  final String? path;
  final String? url;
}

final class _ApplicationControl {
  const _ApplicationControl();
}

final class _InvalidDirectControl {
  const _InvalidDirectControl(this.error);

  final FormatException error;
}
