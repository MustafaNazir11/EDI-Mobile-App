import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_gatt_link.dart';
import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_delivery_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/storage/sqlite_partial_transfer_store.dart';
import 'package:herp_mobile/core/transport/ble_sos_peer_transport.dart';
import 'package:herp_mobile/core/transport/sos_relay_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../ble/fake_gatt.dart';
import 'ble_sos_peer_transport_test.dart' show nodeC, sosFromA;

/// This test process is phone B: real SQLite storage, real receiver, real
/// relay. Phone A is a real sender writing into B; phone C is an in-memory
/// HERP peer reached over fake GATT with the real transfer protocol.
void main() {
  late FakePeripheral phoneB;
  late FakePeripheral phoneC;
  late FakeGattConnector toC;
  late List<String> inRange;
  late SosRelayService relay;
  late BleSosPeerTransport transport;
  final deliveries = SosDeliveryService.instance;
  final repository = SosRepository.instance;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await DatabaseService.instance.resetInstance();
    DatabaseService.instance.setTestDatabasePath(inMemoryDatabasePath);
    await DatabaseService.instance.database;

    phoneC = FakePeripheral();
    toC = FakeGattConnector(
      (id, _) => FakeGattConnection(remoteId: id, peripheral: phoneC),
    );
    final directory = BlePeerDirectory(ownNodeId: nodeB)
      ..observe(herpAd(nodeA, remoteId: 'AA:AA'))
      ..observe(herpAd(nodeC, remoteId: 'CC:CC'));
    final peers = BlePeerConnector(directory: directory, connector: toC);
    transport = BleSosPeerTransport(
      peers: () => peers,
      nodeId: () async => nodeB,
    );
    inRange = [nodeA, nodeC];
    relay = SosRelayService(
      transport: transport,
      peerIds: () => inRange,
      nodeId: () async => nodeB,
    );
    phoneB = FakePeripheral(
      store: SqlitePartialTransferStore(),
      onSosStored: relay.onSosStored,
    );
  });

  tearDown(() async {
    await DatabaseService.instance.resetDatabase();
    await DatabaseService.instance.resetInstance();
  });

  /// Phone A sends [sos] to phone B over the real protocol.
  Future<TransferOutcome> sendFromA(SosMessage sos) async {
    final link = GattFrameLink(FakeGattConnection(peripheral: phoneB));
    try {
      return await TransferSender().send(
        link: link,
        sosId: sos.id,
        payload: Uint8List.fromList(utf8.encode(sos.encode())),
      );
    } finally {
      await link.close();
    }
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(done(), isTrue, reason: 'timed out waiting');
  }

  Future<List<Map<String, dynamic>>> deliveriesOf(String sosId) async =>
      (await DatabaseService.instance.database).query(
        'deliveries',
        where: 'sos_id = ?',
        whereArgs: [sosId],
      );

  test('A -> B -> C: B stores, acknowledges, then forwards by itself', () async {
    expect(await sendFromA(sosFromA), TransferOutcome.delivered);
    final stored = await repository.getSosById(sosFromA.id);
    expect(stored?.route, [nodeA], reason: 'persisted on B before ACK');

    await until(() => phoneC.stored.isNotEmpty);
    expect(phoneC.stored.single.route, [nodeA, nodeB]);
    expect(phoneC.stored.single.description, sosFromA.description);

    await relay.pump(); // waits for the run in flight
    final rows = await deliveriesOf(sosFromA.id);
    expect(rows.single['recipient_node_id'], nodeC, reason: 'never back to A');
    expect(rows.single['status'], DeliveryStatus.success);
  });

  test('a duplicate SOS is stored and forwarded once', () async {
    expect(await sendFromA(sosFromA), TransferOutcome.delivered);
    expect(await sendFromA(sosFromA), TransferOutcome.alreadyDelivered);
    await until(() => phoneC.stored.isNotEmpty);
    await relay.pump(); // waits for the run in flight
    expect(phoneB.stored, hasLength(1));
    expect(await deliveriesOf(sosFromA.id), hasLength(1));
    expect(await repository.getAllSos(), hasLength(1));
  });

  test('loop prevention: nodes on the route are never queued', () async {
    final viaC = sosFromA.forwardedBy(nodeC);
    await repository.saveSosIfNotExists(viaC);
    expect(await relay.queue(viaC), 0, reason: 'A and C already handled it');
    expect(await deliveriesOf(viaC.id), isEmpty);
  });

  test('hop limit: an SOS that cannot take another hop is not queued', () async {
    final full = SosMessage(
      id: sosFromA.id,
      originDeviceId: nodeA,
      createdAt: sosFromA.createdAt,
      route: const [nodeA, '44444444-4444-4444-8444-444444444444'],
      maxHops: 1,
    );
    await repository.saveSosIfNotExists(full);
    expect(await relay.queue(full), 0);
  });

  test('failed delivery is kept, retried after backoff, then succeeds', () async {
    toC.onConnect = (_, _) => throw StateError('GATT error 133');
    await repository.saveSosIfNotExists(sosFromA);
    expect(await relay.queue(sosFromA), 1);
    await relay.pump();

    var row = (await deliveriesOf(sosFromA.id)).single;
    expect(row['status'], DeliveryStatus.failed);
    expect(row['attempts'], 1);
    expect(row['next_retry_at'], isNotNull);

    // Before the retry time nothing is sent.
    await relay.pump();
    expect((await deliveriesOf(sosFromA.id)).single['attempts'], 1);

    toC.onConnect = (id, _) =>
        FakeGattConnection(remoteId: id, peripheral: phoneC);
    await deliveries.attemptDelivery(
      row['id'] as int,
      transport,
      DateTime.now().toUtc().add(const Duration(minutes: 1)),
    );
    row = (await deliveriesOf(sosFromA.id)).single;
    expect(row['status'], DeliveryStatus.success);
    expect(row['attempts'], 2);
    expect(phoneC.stored.single.route, [nodeA, nodeB]);
  });

  test('peers out of range are not attempted; tick queues on arrival', () async {
    inRange = [];
    await repository.saveSosIfNotExists(sosFromA);
    await relay.tick();
    expect(await deliveriesOf(sosFromA.id), isEmpty);

    inRange = [nodeA, nodeC]; // C comes into range
    await relay.tick();
    expect((await deliveriesOf(sosFromA.id)).single['status'], 'success');
    expect(phoneC.stored, hasLength(1));
  });
}
