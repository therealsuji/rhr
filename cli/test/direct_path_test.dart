import 'package:rhr_cli/direct_path.dart';
import 'package:test/test.dart';

void main() {
  test('describes the route the phone selected', () {
    expect(
      describeDirectPath({
        't': 'path',
        'network': 'cellular',
        'family': 'ipv6',
        'protocol': 'udp',
        'local': 'host',
        'remote': 'srflx',
      }),
      'direct path: phone on cellular, IPv6/UDP, '
      'phone local address to computer public address (STUN)',
    );
  });

  test('describes the relayed WSS fallback route', () {
    expect(
      describeDirectPath({
        't': 'path',
        'network': 'cellular',
        'family': 'relay',
        'protocol': 'wss',
        'local': 'relay',
        'remote': 'relay',
      }),
      'relayed path: phone on cellular, WSS relay',
    );
  });

  test('ignores other messages and malformed paths', () {
    expect(describeDirectPath({'t': 'info'}), isNull);
    expect(describeDirectPath({'t': 'path', 'network': 'wifi'}), isNull);
  });
}
