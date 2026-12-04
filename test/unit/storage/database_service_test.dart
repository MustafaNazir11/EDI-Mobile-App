import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  late DatabaseService databaseService;

  setUp(() {
    databaseService = DatabaseService.instance;
  });

  tearDown(() async {
    await databaseService.resetDatabase();
  });

  // ==================== Database Initialization ====================

  test('database initializes successfully', () async {
    final db = await databaseService.database;
    expect(db, isNotNull);
  });

  test('tables are created on initialization', () async {
    final db = await databaseService.database;

    // Check sos table exists by querying it
    final sosTable = await db.query('sos');
    expect(sosTable, isNotEmpty); // Query succeeds if table exists

    // Check seen_ids table exists
    final seenIdsTable = await db.query('seen_ids');
    expect(seenIdsTable, isNotEmpty);

    // Check deliveries table exists
    final deliveriesTable = await db.query('deliveries');
    expect(deliveriesTable, isNotEmpty);
  });

  // ==================== SOS Operations ====================

  test('save and retrieve SOS record', () async {
    final sos = SosMessage(
      id: 'test-sos-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      latitude: 12.3456,
      longitude: 78.9012,
      route: ['device-1', 'device-2'],
    );

    final payload = sos.encode();
    await databaseService.insertSos(sos.id, payload, SosStatus.pending);

    final retrieved = await databaseService.getSosById(sos.id);
    expect(retrieved, isNotNull);
    expect(retrieved!['id'], sos.id);
    expect(retrieved['payload'], payload);
    expect(retrieved['status'], SosStatus.pending);
  });

  test('insert duplicate SOS fails with conflict', () async {
    final sos = SosMessage(
      id: 'test-sos-duplicate',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final payload = sos.encode();
    await databaseService.insertSos(sos.id, payload, SosStatus.pending);

    // Try to insert same SOS again
    var threwException = false;
    try {
      await databaseService.insertSos(sos.id, payload, SosStatus.pending);
    } catch (e) {
      threwException = true;
    }
    expect(threwException, true);
  });

  test('insertSosIfNotExists returns false for duplicate', () async {
    final sos = SosMessage(
      id: 'test-sos-unique',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final payload = sos.encode();
    final firstInsert = await databaseService.insertSosIfNotExists(sos.id, payload);
    expect(firstInsert, true);

    final secondInsert = await databaseService.insertSosIfNotExists(sos.id, payload);
    expect(secondInsert, false);
  });

  test('update SOS status', () async {
    final sos = SosMessage(
      id: 'test-sos-status',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final payload = sos.encode();
    await databaseService.insertSos(sos.id, payload, SosStatus.pending);

    await databaseService.updateSosStatus(sos.id, SosStatus.forwarded);

    final retrieved = await databaseService.getSosById(sos.id);
    expect(retrieved!['status'], SosStatus.forwarded);
    expect(retrieved['payload'], payload); // Original payload preserved
  });

  test('get SOS by status', () async {
    final sos1 = SosMessage(
      id: 'test-sos-pending-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-sos-pending-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await databaseService.insertSos(sos1.id, sos1.encode(), SosStatus.pending);
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);

    final pendingSos = await databaseService.getSosByStatus(SosStatus.pending);
    expect(pendingSos.length, 2);
  });

  test('delete SOS record', () async {
    final sos = SosMessage(
      id: 'test-sos-delete',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.deleteSos(sos.id);

    final retrieved = await databaseService.getSosById(sos.id);
    expect(retrieved, isNull);
  });

  // ==================== Duplicate Prevention ====================

  test('check if SOS ID has been processed', () async {
    final sosId = 'test-sos-seen';
    await databaseService.markSosIdAsProcessed(sosId);

    final isSeen = await databaseService.isSosIdSeen(sosId);
    expect(isSeen, true);
  });

  test('mark duplicate SOS IDs as duplicates', () async {
    final sos1 = SosMessage(
      id: 'test-dup-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-dup-1', // Same ID
      originDeviceId: 'device-2',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await databaseService.markSosIdAsProcessed(sos1.id);

    // Try to insert duplicate SOS
    final inserted = await databaseService.insertSosIfNotExists(sos2.id, sos2.encode());
    expect(inserted, false);

    // Should still only count as one seen ID
    final isSeen = await databaseService.isSosIdSeen(sos1.id);
    expect(isSeen, true);
  });

  test('remove processed ID', () async {
    final sosId = 'test-sos-remove';
    await databaseService.markSosIdAsProcessed(sosId);

    await databaseService.removeProcessedId(sosId);

    final isSeen = await databaseService.isSosIdSeen(sosId);
    expect(isSeen, false);
  });

  // ==================== Delivery Tracking ====================

  test('insert and retrieve delivery record', () async {
    final sos = SosMessage(
      id: 'test-sos-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    final pending = await databaseService.getDeliveriesByStatus(DeliveryStatus.pending);
    final delivery = pending.firstWhere((d) => d['id'] == deliveryId);

    expect(delivery, isNotNull);
    expect(delivery['sos_id'], sos.id);
    expect(delivery['recipient_node_id'], 'device-2');
    expect(delivery['status'], DeliveryStatus.pending);
  });

  test('update delivery record', () async {
    final sos = SosMessage(
      id: 'test-sos-update-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.failed,
      attempts: 3,
    );

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['status'], DeliveryStatus.failed);
    expect(updated.first['attempts'], 3);
  });

  test('increment delivery attempts', () async {
    final sos = SosMessage(
      id: 'test-sos-attempts',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.incrementDeliveryAttempts(deliveryId);
    await databaseService.incrementDeliveryAttempts(deliveryId);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['attempts'], 2);
  });

  test('get pending deliveries', () async {
    final sos = SosMessage(
      id: 'test-sos-pending-deliveries',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.success,
    );

    final pending = await databaseService.getPendingDeliveries();
    expect(pending.length, 1);
    expect(pending.first['recipient_node_id'], 'device-2');
  });

  test('delete delivery record', () async {
    final sos = SosMessage(
      id: 'test-sos-delete-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.deleteDelivery(deliveryId);

    final db = await databaseService.database;
    final deliveries = await db.query('deliveries');
    expect(deliveries.where((d) => d['id'] == deliveryId).isEmpty, true);
  });

  // ==================== Foreign Key Cascade ====================

  test('delete SOS also deletes related deliveries', () async {
    final sos = SosMessage(
      id: 'test-cascade-sos',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.deleteSos(sos.id);

    final db = await databaseService.database;
    final deliveries = await db.query('deliveries');
    expect(deliveries.where((d) => d['sos_id'] == sos.id).isEmpty, true);
  });

  // ==================== Data Persistence ====================

  test('data persists after reopening database', () async {
    final sos = SosMessage(
      id: 'test-persistence',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final payload = sos.encode();
    await databaseService.insertSos(sos.id, payload, SosStatus.pending);

    // Close and reopen database
    await databaseService.resetDatabase();

    // Verify data persists
    final retrieved = await databaseService.getSosById(sos.id);
    expect(retrieved, isNotNull);
    expect(retrieved!['payload'], payload);
  });

  // ==================== Transaction Operations ====================

  test('save SOS in transaction', () async {
    final sos = SosMessage(
      id: 'test-transaction-sos',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.saveSosInTransaction(sos.id, sos.encode());

    final retrieved = await databaseService.getSosById(sos.id);
    expect(retrieved, isNotNull);
    expect(retrieved!['payload'], sos.encode());
  });

  test('forward SOS in transaction creates deliveries', () async {
    final sos = SosMessage(
      id: 'test-transaction-forward',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      route: ['device-1'],
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    await databaseService.forwardSosInTransaction(sos.id, ['device-2', 'device-3']);

    final updatedSos = await databaseService.getSosById(sos.id);
    expect(updatedSos!['status'], SosStatus.forwarded);

    final deliveries = await databaseService.getDeliveriesByStatus(DeliveryStatus.pending);
    expect(deliveries.length, 2);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-2'), true);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-3'), true);
  });

  // ==================== Count Operations ====================

  test('count SOS by status', () async {
    for (int i = 0; i < 3; i++) {
      final sos = SosMessage(
        id: 'test-count-$i',
        originDeviceId: 'device-1',
        createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      );
      await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    }

    final count = await databaseService.countSosByStatus(SosStatus.pending);
    expect(count, 3);
  });

  test('count pending deliveries', () async {
    final sos = SosMessage(
      id: 'test-count-deliveries',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);

    for (int i = 0; i < 2; i++) {
      await databaseService.insertDelivery(
        sosId: sos.id,
        recipientNodeId: 'device-${i + 2}',
        status: DeliveryStatus.pending,
      );
    }

    final count = await databaseService.countPendingDeliveries(sos.id);
    expect(count, 2);
  });
}
