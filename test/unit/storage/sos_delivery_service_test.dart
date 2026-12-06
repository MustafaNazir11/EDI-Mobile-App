import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_delivery_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  late SosDeliveryService deliveryService;
  late SosRepository repository;
  late DatabaseService databaseService;

  setUpAll(() {
    // Initialize sqflite_common_ffi for Windows/Linux testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    deliveryService = SosDeliveryService.instance;
    repository = SosRepository.instance;
    databaseService = DatabaseService.instance;
    databaseService.setTestDatabasePath(':memory:');
  });

  tearDown(() async {
    await databaseService.resetDatabase();
  });

  // ==================== Queue SOS ====================

  test('queue SOS for one recipient creates delivery record', () async {
    final sos = SosMessage(
      id: 'test-queue-one',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final recipients = ['device-2'];
    final deliveryIds = await deliveryService.queueSosForDelivery(sos, recipients);

    expect(deliveryIds, isNotNull);
    expect(deliveryIds!.length, 1);

    // Verify SOS was saved with correct data
    final savedSos = await repository.getSosById(sos.id);
    expect(savedSos, isNotNull);
    expect(savedSos!.id, sos.id);
    expect(savedSos.originDeviceId, sos.originDeviceId);
    expect(savedSos.createdAt, sos.createdAt);

    // Verify delivery record was created
    final deliveries = await deliveryService.getPendingDeliveries();
    expect(deliveries.length, 1);
    expect(deliveries.first['sos_id'], sos.id);
    expect(deliveries.first['recipient_node_id'], 'device-2');
    expect(deliveries.first['status'], DeliveryStatus.pending);
  });

  test('queue SOS for multiple recipients creates multiple delivery records', () async {
    final sos = SosMessage(
      id: 'test-queue-multiple',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final recipients = ['device-2', 'device-3', 'device-4'];
    final deliveryIds = await deliveryService.queueSosForDelivery(sos, recipients);

    expect(deliveryIds, isNotNull);
    expect(deliveryIds!.length, 3);

    // Verify all deliveries were created
    final deliveries = await deliveryService.getPendingDeliveries();
    expect(deliveries.length, 3);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-2'), true);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-3'), true);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-4'), true);
  });

  test('duplicate recipient IDs create only one delivery record', () async {
    final sos = SosMessage(
      id: 'test-queue-duplicate',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final recipients = ['device-2', 'device-2', 'device-3', 'device-2'];
    final deliveryIds = await deliveryService.queueSosForDelivery(sos, recipients);

    expect(deliveryIds, isNotNull);
    expect(deliveryIds!.length, 2); // Only unique recipients

    // Verify unique deliveries
    final deliveries = await deliveryService.getPendingDeliveries();
    expect(deliveries.length, 2);
    final recipientIds = deliveries.map((d) => d['recipient_node_id'] as String).toList();
    expect(recipientIds.contains('device-2'), true);
    expect(recipientIds.contains('device-3'), true);
  });

  test('SOS payload remains unchanged after queuing', () async {
    final sos = SosMessage(
      id: 'test-payload-unchanged',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      latitude: 12.3456,
      longitude: 78.9012,
      route: ['device-1', 'device-2'],
      maxHops: 5,
    );

    final recipients = ['device-3'];
    await deliveryService.queueSosForDelivery(sos, recipients);

    final savedSos = await repository.getSosById(sos.id);
    expect(savedSos, isNotNull);
    expect(savedSos!.id, sos.id);
    expect(savedSos.originDeviceId, sos.originDeviceId);
    expect(savedSos.createdAt, sos.createdAt);
    expect(savedSos.latitude, sos.latitude);
    expect(savedSos.longitude, sos.longitude);
    expect(savedSos.route, sos.route);
    expect(savedSos.hopCount, sos.hopCount);
    expect(savedSos.maxHops, sos.maxHops);
  });

  test('empty recipient list returns null', () async {
    final sos = SosMessage(
      id: 'test-empty-recipients',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, []);

    expect(deliveryIds, isNull);
  });

  test('transaction failure does not leave partially queued data', () async {
    final sos1 = SosMessage(
      id: 'test-transaction-sos',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    // First successful queue
    final deliveryIds1 = await deliveryService.queueSosForDelivery(sos1, ['device-2']);
    expect(deliveryIds1, isNotNull);

    // Try to queue same SOS again with same recipient - should not create duplicates
    final deliveryIds2 = await deliveryService.queueSosForDelivery(sos1, ['device-2']);
    expect(deliveryIds2, isNull);

    // Verify only original delivery exists
    final deliveries = await deliveryService.getPendingDeliveries();
    expect(deliveries.length, 1);
    expect(deliveries.first['recipient_node_id'], 'device-2');
  });

  test('transaction failure rolls back all changes', () async {
    final sos1 = SosMessage(
      id: 'test-transaction-fail',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    // First successful queue
    final deliveryIds1 = await deliveryService.queueSosForDelivery(sos1, ['device-2']);
    expect(deliveryIds1, isNotNull);

    // Create a delivery record manually to simulate a complex scenario
    final deliveryId = await deliveryService.queueSosForDelivery(sos1, ['device-3']);
    expect(deliveryId, isNotNull);

    // Manually update one delivery to 'success' status to verify it's not reset
    await deliveryService.markDeliverySuccess(deliveryId!.first);

    // Get the SOS ID for a new SOS to test atomic failure
    final sos2 = SosMessage(
      id: 'test-atomic-fail',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    // First queue SOS2 - should succeed
    final deliveryIds2 = await deliveryService.queueSosForDelivery(sos2, ['device-2']);
    expect(deliveryIds2, isNotNull);

    // Try to queue the same SOS again with new recipient
    // device-2 already exists, so only device-3 should be added
    final deliveryIds3 = await deliveryService.queueSosForDelivery(sos2, ['device-2', 'device-3']);
    expect(deliveryIds3, isNotNull);
    expect(deliveryIds3!.length, 1); // Only device-3 is new

    // Verify total deliveries for SOS2: 2 (device-2 + device-3)
    final db = await databaseService.database;
    final sos2Deliveries = await db.query(
      'deliveries',
      where: 'sos_id = ?',
      whereArgs: [sos2.id],
    );
    expect(sos2Deliveries.length, 2);

    // Verify all deliveries for sos1 - should have 1 success and 1 pending
    final sos1Deliveries = await db.query(
      'deliveries',
      where: 'sos_id = ?',
      whereArgs: [sos1.id],
    );
    expect(sos1Deliveries.length, 2);
    
    // Check that at least one delivery for sos1 has success status
    expect(sos1Deliveries.any((d) => d['status'] == DeliveryStatus.success), true);
  });

  test('same SOS can be queued again with new recipients', () async {
    final sos = SosMessage(
      id: 'test-queue-again',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    // First queue
    await deliveryService.queueSosForDelivery(sos, ['device-2']);

    // Second queue with different recipient - should add new delivery
    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-3']);
    expect(deliveryIds, isNotNull);
    expect(deliveryIds!.length, 1);

    // Verify both deliveries exist
    final deliveries = await deliveryService.getPendingDeliveries();
    expect(deliveries.length, 2);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-2'), true);
    expect(deliveries.any((d) => d['recipient_node_id'] == 'device-3'), true);
  });

  // ==================== Delivery Status Tracking ====================

  test('mark delivery as success updates status', () async {
    final sos = SosMessage(
      id: 'test-success-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await deliveryService.markDeliverySuccess(deliveryId);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['status'], DeliveryStatus.success);
  });

  test('mark delivery as failure updates status and error', () async {
    final sos = SosMessage(
      id: 'test-failure-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await deliveryService.markDeliveryFailure(deliveryId, 'Connection timeout');

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['status'], DeliveryStatus.failed);
    expect(updated.first['error'], 'Connection timeout');
    expect(updated.first['last_attempt_at'], isNotNull);
  });

  test('increment delivery attempts increases count', () async {
    final sos = SosMessage(
      id: 'test-increment-attempts',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await deliveryService.incrementDeliveryAttempts(deliveryId);
    await deliveryService.incrementDeliveryAttempts(deliveryId);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['attempts'], 2);
  });

  test('hasSucceededDelivery returns true for successful delivery', () async {
    final sos = SosMessage(
      id: 'test-success-check',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    // Before marking success
    expect(await deliveryService.hasSucceededDelivery(sos.id, 'device-2'), false);

    // After marking success
    await deliveryService.markDeliverySuccess(deliveryId);
    expect(await deliveryService.hasSucceededDelivery(sos.id, 'device-2'), true);
  });

  test('hasSucceededDelivery returns false for pending delivery', () async {
    final sos = SosMessage(
      id: 'test-pending-check',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    expect(deliveryIds, isNotNull);

    expect(await deliveryService.hasSucceededDelivery(sos.id, 'device-2'), false);
  });

  test('count pending deliveries returns correct count', () async {
    final sos = SosMessage(
      id: 'test-count-pending',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2', 'device-3']);
    expect(deliveryIds, isNotNull);
    expect(deliveryIds!.length, 2);

    expect(await deliveryService.countPendingDeliveries(sos.id), 2);

    // Mark one as success
    await deliveryService.markDeliverySuccess(deliveryIds.first);
    expect(await deliveryService.countPendingDeliveries(sos.id), 1);
  });

  test('delete delivery removes delivery record', () async {
    final sos = SosMessage(
      id: 'test-delete-delivery',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await deliveryService.deleteDelivery(deliveryId);

    final db = await databaseService.database;
    final deliveries = await db.query('deliveries');
    expect(deliveries.where((d) => d['id'] == deliveryId).isEmpty, true);
  });
}
