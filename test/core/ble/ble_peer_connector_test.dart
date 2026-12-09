import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_gatt_link.dart';
import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';

import 'fake_frame_link.dart' show bytesOf, testSos;
import 'fake_gatt.dart';

final sos = testSos(descriptionLength: 859);

void main() {
  late FakeAsync async;
  late FakePeripheral peripheral;
  late BlePeerDirectory directory;

  // Inside each fakeAsync zone, so the receiver runs on fake microtasks.
  BlePeerConnector init(FakeGattConnector connector) {
    peripheral = FakePeripheral();
    directory = BlePeerDirectory(ownNodeId: nodeA);
    directory.observe(herpAd(nodeB));
    return BlePeerConnector(directory: directory, connector: connector);
  }

  BleSendResult? run(Future<BleSendResult> future) {
    BleSendResult? result;
    future.then((value) => result = value);
    async.elapse(const Duration(seconds: 120));
    expect(async.pendingTimers, isEmpty, reason: 'no timer may outlive send');
    return result;
  }

  Future<BleSendResult> sendTo(BlePeerConnector peers, [String node = nodeB]) =>
      peers.send(nodeId: node, sosId: sos.id, payload: bytesOf(sos));

  for (final mtu in [23, 247]) {
    test('delivers an SOS over a GATT link at MTU $mtu, then disconnects', () {
      fakeAsync((a) {
        async = a;
        final connector = FakeGattConnector(
          (id, _) => FakeGattConnection(
            remoteId: id,
            mtu: mtu,
            peripheral: peripheral,
          ),
        );
        final peers = init(connector);
        final result = run(sendTo(peers))!;
        expect(result.outcome, TransferOutcome.delivered);
        expect(result.error, isNull);
        expect(peripheral.stored.single.encode(), sos.encode());
        final connection = connector.opened.single;
        expect(connection.remoteId, 'AA:BB:CC:DD:EE:01');
        expect(connection.disconnectCalls, 1);
        expect(connection.hasNotificationListener, isFalse);
        expect(connection.maxConcurrentWrites, 1);
      });
    });
  }

  test('a peer that is not in range fails without connecting', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector((_, _) => throw StateError('x'));
      final peers = init(connector);
      final unknown = run(sendTo(peers, nodeA))!;
      expect(unknown.outcome, TransferOutcome.failed);
      expect(unknown.error, contains('not in range'));
      expect(connector.attempts, isEmpty);
    });
  });

  test('a stale peer is not in range', () {
    fakeAsync((a) {
      async = a;
      var now = DateTime.utc(2026, 12, 8);
      peripheral = FakePeripheral();
      directory = BlePeerDirectory(ownNodeId: nodeA, now: () => now)
        ..observe(herpAd(nodeB));
      final connector = FakeGattConnector((_, _) => throw StateError('x'));
      final peers = BlePeerConnector(
        directory: directory,
        connector: connector,
      );
      now = now.add(const Duration(minutes: 1));
      expect(run(sendTo(peers))!.error, contains('not in range'));
      expect(connector.attempts, isEmpty);
    });
  });

  test('a failed connection attempt is retried once', () {
    fakeAsync((a) {
      async = a;
      late FakeGattConnector connector;
      connector = FakeGattConnector((id, attempt) {
        if (attempt == 1) throw StateError('GATT error 133');
        return FakeGattConnection(remoteId: id, peripheral: peripheral);
      });
      final peers = init(connector);
      expect(run(sendTo(peers))!.outcome, TransferOutcome.delivered);
      expect(connector.attempts, hasLength(2));
    });
  });

  test('gives up with an error after the connection attempts', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector(
        (_, _) => throw StateError('GATT error 133'),
      );
      final peers = init(connector);
      final result = run(sendTo(peers))!;
      expect(result.outcome, TransferOutcome.failed);
      expect(result.error, contains('Could not connect'));
      expect(connector.attempts, hasLength(2));
    });
  });

  test('a device without the HERP service is not retried', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector(
        (id, _) => throw NotHerpPeerException(id),
      );
      final peers = init(connector);
      final result = run(sendTo(peers))!;
      expect(result.outcome, TransferOutcome.failed);
      expect(result.error, contains('does not serve the HERP service'));
      expect(connector.attempts, hasLength(1));
    });
  });

  test('one connection at a time, and the send queue is bounded', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector(
        (id, _) => FakeGattConnection(remoteId: id, peripheral: peripheral),
      );
      final peers = init(connector);
      final results = <BleSendResult>[];
      for (var i = 0; i < 6; i++) {
        final s = testSos(id: 'sos-$i');
        peers
            .send(nodeId: nodeB, sosId: s.id, payload: bytesOf(s))
            .then(results.add);
      }
      expect(peers.queued, 4);
      async.elapse(const Duration(seconds: 120));
      expect(results, hasLength(6));
      final full = results.where((r) => r.error?.contains('full') ?? false);
      expect(full, hasLength(2));
      expect(
        results.where((r) => r.outcome == TransferOutcome.delivered),
        hasLength(4),
      );
      expect(peripheral.stored, hasLength(4));
      expect(connector.maxOpenAtOnce, 1);
      expect(peers.queued, 0);
    });
  });

  test('a disconnect mid-transfer resumes with only the missing frames', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector(
        (id, attempt) =>
            FakeGattConnection(remoteId: id, mtu: 23, peripheral: peripheral)
              ..dropAfterWrites = attempt == 1 ? 6 : null,
      );
      final peers = init(connector);

      final first = run(sendTo(peers))!;
      expect(first.outcome, TransferOutcome.failed);
      expect(peripheral.stored, isEmpty);
      final sentBefore = connector.opened.first.dataFrames
          .map((f) => f.index)
          .toSet();
      expect(sentBefore, isNotEmpty);

      final second = run(sendTo(peers))!;
      expect(second.outcome, TransferOutcome.delivered);
      expect(peripheral.stored.single.encode(), sos.encode());
      final resent = connector.opened.last.dataFrames.map((f) => f.index);
      expect(
        resent.toSet().intersection(sentBefore),
        isEmpty,
        reason: 'stored frames are not sent again',
      );
    });
  });

  test('successful GATT writes without a MESSAGE_ACK are not delivery', () {
    fakeAsync((a) {
      async = a;
      final connector = FakeGattConnector(
        (id, _) => FakeGattConnection(remoteId: id, peripheral: peripheral),
      );
      final peers = init(connector);
      // MESSAGE_ACK and every later reply are lost on the air.
      var lost = false;
      peripheral.dropReply = (reply) => lost = lost || reply is MessageAckFrame;

      final result = run(sendTo(peers))!;
      expect(result.outcome, TransferOutcome.failed);
      expect(connector.opened.first.dataFrames, isNotEmpty);
      // The peer did store it; the sender just cannot know that.
      expect(peripheral.stored, hasLength(1));

      // On the next attempt the peer says it already has it.
      peripheral.dropReply = null;
      expect(
        run(sendTo(peers))!.outcome,
        isIn([TransferOutcome.alreadyDelivered, TransferOutcome.delivered]),
      );
      expect(peripheral.stored, hasLength(1));
    });
  });

  test('a peer that never answers is not delivery', () {
    fakeAsync((a) {
      async = a;
      // Writes succeed at the GATT layer, but no app reply ever comes.
      final connector = FakeGattConnector((id, _) => FakeGattConnection());
      final peers = init(connector);
      final result = run(sendTo(peers))!;
      expect(result.outcome, TransferOutcome.failed);
      expect(connector.opened.single.writes, isNotEmpty);
      expect(connector.opened.single.disconnectCalls, 1);
    });
  });
}
