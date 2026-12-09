import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/transport/ble_sos_peer_transport.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

import '../ble/fake_gatt.dart';

const nodeC = '33333333-3333-4333-8333-333333333333';

/// Created on phone A; this phone is B, sending to C.
final sosFromA = SosMessage(
  id: 'e1d2c3b4-a596-4877-8899-aabbccddeeff',
  originDeviceId: nodeA,
  createdAt: DateTime.utc(2026, 12, 9, 10),
  category: 'Medical',
  description: 'Injured person near the library',
  route: const [nodeA],
);

void main() {
  late FakeAsync async;
  late FakePeripheral phoneC;
  late FakeGattConnector connector;

  BleSosPeerTransport transport({String own = nodeB, bool running = true}) {
    phoneC = FakePeripheral();
    final directory = BlePeerDirectory(ownNodeId: own)
      ..observe(herpAd(nodeC, remoteId: 'CC:CC'));
    connector = FakeGattConnector(
      (id, _) => FakeGattConnection(remoteId: id, peripheral: phoneC),
    );
    final peers = BlePeerConnector(directory: directory, connector: connector);
    return BleSosPeerTransport(
      peers: () => running ? peers : null,
      nodeId: () async => own,
    );
  }

  SendResult run(Future<SendResult> future) {
    SendResult? result;
    future.then((value) => result = value);
    async.elapse(const Duration(seconds: 120));
    return result!;
  }

  test('success after MESSAGE_ACK; a relay adds itself to the route', () {
    fakeAsync((a) {
      async = a;
      final result = run(transport().sendSos(sosFromA, nodeC));
      expect(result.success, isTrue);
      expect(phoneC.replies.map(decodeFrame), contains(isA<MessageAckFrame>()));
      final received = phoneC.stored.single;
      expect(received.id, sosFromA.id);
      expect(received.route, [nodeA, nodeB]);
      expect(received.description, sosFromA.description);
    });
  });

  test('the origin sends its SOS unchanged', () {
    fakeAsync((a) {
      async = a;
      expect(run(transport(own: nodeA).sendSos(sosFromA, nodeC)).success, true);
      expect(phoneC.stored.single.encode(), sosFromA.encode());
    });
  });

  test('no success without an acknowledgement, even if the peer stored it', () {
    fakeAsync((a) {
      async = a;
      final t = transport();
      phoneC.dropReply = (reply) =>
          reply is MessageAckFrame ||
          (reply is StartAckFrame &&
              reply.status == StartAckStatus.alreadyComplete);
      final result = run(t.sendSos(sosFromA, nodeC));
      expect(result.success, isFalse);
      expect(result.error, isNotNull);
      expect(phoneC.stored, hasLength(1));
    });
  });

  test('a peer that already has the SOS counts as delivered', () {
    fakeAsync((a) {
      async = a;
      final t = transport();
      expect(run(t.sendSos(sosFromA, nodeC)).success, isTrue);
      expect(run(t.sendSos(sosFromA, nodeC)).success, isTrue);
      expect(phoneC.stored, hasLength(1), reason: 'stored once');
    });
  });

  test('connection failures and dropped links fail', () {
    fakeAsync((a) {
      async = a;
      final t = transport();
      connector.onConnect = (_, _) => throw StateError('GATT error 133');
      final refused = run(t.sendSos(sosFromA, nodeC));
      expect(refused.success, isFalse);
      expect(refused.error, contains('Could not connect'));

      connector.onConnect = (id, _) => FakeGattConnection(
        remoteId: id,
        peripheral: phoneC,
      )..dropAfterWrites = 2;
      expect(run(t.sendSos(sosFromA, nodeC)).success, isFalse);
      expect(phoneC.stored, isEmpty);
    });
  });

  test('refuses without connecting: stopped BLE, visited peer, hop limit', () {
    fakeAsync((a) {
      async = a;
      expect(
        run(transport(running: false).sendSos(sosFromA, nodeC)).error,
        'BLE is not running.',
      );

      final t = transport();
      expect(run(t.sendSos(sosFromA, nodeA)).success, isFalse);

      final exhausted = SosMessage(
        id: sosFromA.id,
        originDeviceId: nodeA,
        createdAt: sosFromA.createdAt,
        route: const [nodeA, nodeC],
        maxHops: 1,
      );
      final result = run(t.sendSos(exhausted, nodeC));
      expect(result.success, isFalse);
      final full = SosMessage(
        id: sosFromA.id,
        originDeviceId: nodeA,
        createdAt: sosFromA.createdAt,
        route: const [nodeA, '44444444-4444-4444-8444-444444444444'],
        maxHops: 1,
      );
      expect(run(t.sendSos(full, nodeC)).error, contains('Maximum'));
      expect(connector.attempts, isEmpty);
    });
  });
}
