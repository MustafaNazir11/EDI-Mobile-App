import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_discovery_service.dart';
import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/ble/ble_transport_service.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';

import 'fake_frame_link.dart' show bytesOf, testSos;
import 'fake_gatt.dart';

/// Discovery output reaching BlePeerConnector: flutter_blue_plus scan
/// results, mapped by FbpBleScanner, go through the transport's discovery
/// into the directory its connector dials from.
void main() {
  final sos = testSos(descriptionLength: 859);

  void run(void Function(FakeAsync async) body) => fakeAsync(body);

  ({
    BleTransportService transport,
    FakeScanner scanner,
    FakeGattConnector connector,
    FakePeripheral peripheral,
  })
  start(FakeAsync async) {
    final peripheral = FakePeripheral();
    final connector = FakeGattConnector(
      (id, _) => FakeGattConnection(remoteId: id, peripheral: peripheral),
    );
    final scanner = FakeScanner();
    final transport = BleTransportService(
      server: FakeServerPort(),
      scanner: scanner,
      connector: connector,
      store: InMemoryPartialTransferStore(),
      nodeId: () async => nodeA,
    )..start();
    async.flushMicrotasks();
    return (
      transport: transport,
      scanner: scanner,
      connector: connector,
      peripheral: peripheral,
    );
  }

  void discover(
    FakeScanner scanner,
    String remoteId, {
    Duration age = Duration.zero,
  }) {
    final heardAt = DateTime.now().subtract(age);
    scanner.emit([
      FbpBleScanner.toAdvertisement(
        scanResult(nodeB, heardAt, remoteId: remoteId),
      ),
    ]);
  }

  BleSendResult? send(FakeAsync async, BleTransportService transport) {
    BleSendResult? result;
    transport.peers!
        .send(nodeId: nodeB, sosId: sos.id, payload: bytesOf(sos))
        .then((r) => result = r);
    async.elapse(const Duration(seconds: 60));
    return result;
  }

  void finish(FakeAsync async, BleTransportService transport) {
    transport.stop();
    async.flushMicrotasks();
    expect(async.pendingTimers, isEmpty);
  }

  test('a scanned peer is reached at its scanned address by node ID', () {
    run((async) {
      final t = start(async);
      discover(t.scanner, '11:22:33:44:55:01');
      async.flushMicrotasks();

      final result = send(async, t.transport)!;
      expect(result.outcome, TransferOutcome.delivered);
      expect(t.connector.attempts, ['11:22:33:44:55:01']);
      expect(t.peripheral.stored.single.encode(), sos.encode());
      finish(async, t.transport);
    });
  });

  test('after address rotation the connector dials the newest address', () {
    run((async) {
      final t = start(async);
      discover(t.scanner, '11:22:33:44:55:01', age: const Duration(seconds: 5));
      discover(t.scanner, '11:22:33:44:55:02');
      // A stale repeat of the old address must not win it back.
      discover(t.scanner, '11:22:33:44:55:01', age: const Duration(seconds: 5));
      async.flushMicrotasks();

      expect(send(async, t.transport)!.outcome, TransferOutcome.delivered);
      expect(t.connector.attempts, ['11:22:33:44:55:02']);
      finish(async, t.transport);
    });
  });

  test('a peer last heard too long ago is not dialled', () {
    run((async) {
      final t = start(async);
      discover(
        t.scanner,
        '11:22:33:44:55:01',
        age: const Duration(seconds: 31),
      );
      async.flushMicrotasks();

      final result = send(async, t.transport)!;
      expect(result.outcome, TransferOutcome.failed);
      expect(result.error, contains('not in range'));
      expect(t.connector.attempts, isEmpty);
      finish(async, t.transport);
    });
  });
}
