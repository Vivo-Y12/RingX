import 'package:flutter_test/flutter_test.dart';
import 'package:ringx/core/phone_proto.dart';
import 'package:ringx/core/templates.dart';

void main() {
  group('PhoneMsg.tryDecode', () {
    test('decodes a state frame and clamps values', () {
      final msg = PhoneMsg.tryDecode(
          '{"t":"state","s":2.5,"th":-1,"br":0.7,"bt":[3,1,3,999,0,"x"]}');
      expect(msg, isA<PhoneStateMsg>());
      final s = msg! as PhoneStateMsg;
      expect(s.steer, 1.0); // clamped
      expect(s.throttle, 0.0); // clamped
      expect(s.brake, 0.7);
      // 0 dropped (below 1), 999 dropped (above 128), dup 3 collapsed.
      expect(s.buttons, {1, 3});
    });

    test('toggle and stat frames', () {
      expect(PhoneMsg.tryDecode('{"t":"toggle"}'), isA<ToggleMsg>());
      final stat = PhoneMsg.tryDecode('{"t":"stat","enabled":true}');
      expect(stat, isA<StatMsg>());
      expect((stat as StatMsg).enabled, isTrue);
      // Non-bool enabled is dropped like junk.
      expect(PhoneMsg.tryDecode('{"t":"stat","enabled":"yes"}'), isNull);
    });

    test('hello frame with long name', () {
      final msg =
          PhoneMsg.tryDecode('{"t":"hello","name":"${'x' * 90}"}');
      final h = msg! as HelloMsg;
      expect(h.name.length, 40);
      expect(PhoneMsg.tryDecode('{"t":"hello"}'), isNull);
    });

    test('template frame passes raw json through', () {
      final msg = PhoneMsg.tryDecode(
          '{"t":"tpl","tpl":{"name":"Racing","pages":[{"name":"P1","elements":[]}]}}');
      final t = msg! as TemplateMsg;
      final parsed = Template.tryParse(t.template);
      expect(parsed, isNotNull);
      expect(parsed!.name, 'Racing');
      expect(parsed.pages.first.name, 'P1');
    });

    test('junk is dropped silently (python parity)', () {
      expect(PhoneMsg.tryDecode('not json'), isNull);
      expect(PhoneMsg.tryDecode('[1,2,3]'), isNull);
      expect(PhoneMsg.tryDecode('"string"'), isNull);
      expect(PhoneMsg.tryDecode('{"t":"nope"}'), isNull);
      expect(PhoneMsg.tryDecode('{"t":"state"}'), isA<PhoneStateMsg>());
    });

    test('net frame carries the UDP channel endpoint', () {
      final msg = PhoneMsg.tryDecode(
          '{"t":"net","udp":19870,"tk":"a1b2c3d4e5f60718"}')!;
      expect(msg, isA<NetMsg>());
      final net = msg as NetMsg;
      expect(net.udpPort, 19870);
      expect(net.token, 'a1b2c3d4e5f60718');
      expect(net.encode(), contains('"udp":19870'));
      expect(net.encode(), contains('"tk":"a1b2c3d4e5f60718"'));
    });

    test('bogus net frames are dropped', () {
      expect(PhoneMsg.tryDecode('{"t":"net"}'), isNull); // missing pieces
      expect(PhoneMsg.tryDecode('{"t":"net","udp":0,"tk":"x"}'), isNull);
      expect(PhoneMsg.tryDecode('{"t":"net","udp":70000,"tk":"x"}'), isNull);
      expect(PhoneMsg.tryDecode('{"t":"net","udp":1234}'), isNull);
      expect(PhoneMsg.tryDecode('{"t":"net","udp":1234,"tk":""}'), isNull);
      expect(
          PhoneMsg
              .tryDecode('{"t":"net","udp":1234,"tk":"${'x' * 65}"}'),
          isNull);
      // 1e999 parses to double infinity; toInt() throws on that, so the
      // guard must reject it before conversion (issue #3 round 4 (i)1).
      expect(
          PhoneMsg.tryDecode('{"t":"net","udp":1e999,"tk":"x"}'), isNull);
    });

    test('infinite button values are skipped, not thrown (1e999)', () {
      // bt:[1e999] decodes to [double.infinity] — a bare toInt() in the
      // filter would throw UnsupportedError straight out of tryDecode
      // (issue #3 round 4 (i)1).
      final msg = PhoneMsg.tryDecode(
          '{"t":"state","s":0,"th":0,"br":0,"bt":[1e999,5,-1e999]}');
      expect(msg, isA<PhoneStateMsg>());
      expect((msg! as PhoneStateMsg).buttons, {5});
    });

    test('state frames may carry the UDP session token', () {
      final msg = PhoneMsg.tryDecode(
          '{"t":"state","s":0.1,"th":0,"br":0,"bt":[],"tk":"feed"}')!
          as PhoneStateMsg;
      expect(msg.token, 'feed');
      expect(msg.encode(), contains('"tk":"feed"'));
      // Plain WebSocket states carry no token and stay identical to the
      // original protocol (old receivers parse them unchanged).
      const plain = PhoneStateMsg(
          steer: 0.1, throttle: 0, brake: 0, buttons: {});
      expect(plain.encode(), isNot(contains('"tk"')));
      expect((PhoneMsg.tryDecode(plain.encode())! as PhoneStateMsg).token,
          '');
    });

    test('state frames may carry custom axes', () {
      final msg = PhoneMsg.tryDecode(
          '{"t":"state","s":0,"th":0,"br":0,"bt":[],"ax":[0.5,1,0.25,9]}')!
          as PhoneStateMsg;
      expect(msg.aux, [0.5, 1.0, 0.25, 1.0]); // clamped to 0..1
      expect(msg.encode(), contains('"ax":[0.5,1.0,0.25,1.0]'));
      // Plain frames carry no ax field: receivers without custom-axis
      // support keep seeing the exact frames they always did.
      const plain = PhoneStateMsg(
          steer: 0, throttle: 0, brake: 0, buttons: {});
      expect(plain.encode(), isNot(contains('"ax"')));
      // Junk entries keep their index (read as 0.0) and over-long lists
      // are cut to four — skipping would shift ax3's value onto ax1
      // (issue #3 round 3 (ii)5).
      final junk = PhoneMsg.tryDecode(
              '{"t":"state","s":0,"th":0,"br":0,"bt":[],"ax":["a",null,5,0.2,7]}')!
          as PhoneStateMsg;
      expect(junk.aux, [0.0, 0.0, 1.0, 0.2]);
      // A non-list ax field reads as no custom axes at all.
      final notList = PhoneMsg.tryDecode(
          '{"t":"state","s":0,"th":0,"br":0,"bt":[],"ax":"junk"}')!
          as PhoneStateMsg;
      expect(notList.aux, isEmpty);
    });
  });

  group('PhoneStateMsg roundtrip', () {
    test('encode -> decode is lossless', () {
      const msg = PhoneStateMsg(
          steer: -0.42, throttle: 0.5, brake: 1.0, buttons: {7, 2});
      final back = PhoneMsg.tryDecode(msg.encode())! as PhoneStateMsg;
      expect(back.steer, msg.steer);
      expect(back.throttle, msg.throttle);
      expect(back.brake, msg.brake);
      expect(back.buttons, msg.buttons);
    });

    test('infinite values decode clamped (1e999 overflow)', () {
      // 1e999 is valid JSON that parses to a double infinity.
      final msg = PhoneMsg.tryDecode(
          '{"t":"state","s":1e999,"th":-1e999,"br":1e999}');
      final s = msg! as PhoneStateMsg;
      expect(s.steer, 1.0);
      expect(s.throttle, 0.0);
      expect(s.brake, 1.0);
    });

    test('custom axes survive encode -> decode', () {
      const msg = PhoneStateMsg(
          steer: 0, throttle: 0, brake: 0, buttons: {}, aux: [0.1, 0.9]);
      final back = PhoneMsg.tryDecode(msg.encode())! as PhoneStateMsg;
      expect(back.aux, [0.1, 0.9]);
    });
  });
}
