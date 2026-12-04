import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'dart:io';
import 'package:path/path.dart';

void main() {
  late DatabaseService databaseService;

  setUpAll(() {
    // Initialize sqflite_common_ffi for Windows/Linux testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    databaseService = DatabaseService.instance;
    // Use in-memory database for testing to avoid path issues
    databaseService.setTestDatabasePath(':memory:');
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

    // Query sqlite_master to verify tables exist in the database schema
    final tables = await db.rawQuery('SELECT name FROM sqlite_master WHERE type=\'table\' ORDER BY name');

    expect(tables, isNotEmpty);
    expect(tables.any((t) => t['name'] == 'sos'), true);
    expect(tables.any((t) => t['name'] == 'seen_ids'), true);
    expect(tables.any((t) => t['name'] == 'deliveries'), true);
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
    final firstInsert = await databaseService.insertSos(sos.id, payload, SosStatus.pending);
    expect(firstInsert, true);

    // Try to insert same SOS again - insertSos returns false for duplicates
    final secondInsert = await databaseService.insertSos(sos.id, payload, SosStatus.pending);
    expect(secondInsert, false);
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

    // Mark sos1 as processed - this doesn't prevent SOS insertion
    // It only tracks which IDs have been processed for duplicate prevention purposes
    await databaseService.markSosIdAsProcessed(sos1.id);

    // The SOS can still be inserted because seen_ids and sos are separate tables
    final inserted = await databaseService.insertSosIfNotExists(sos1.id, sos1.encode());
    expect(inserted, true);

    // sos1 should be marked as seen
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

    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    await databaseService.deleteSos(sos.id);

    final db = await databaseService.database;
    // Foreign key cascade should delete related deliveries
    // Check that both the SOS and delivery records are gone
    final sosRecords = await db.query('sos', where: 'id = ?', whereArgs: [sos.id]);
    final deliveryRecords = await db.query('deliveries', where: 'id = ?', whereArgs: [deliveryId]);
    expect(sosRecords.isEmpty, true);
    expect(deliveryRecords.isEmpty, true);
  });

  // ==================== File-Based Persistence Test ====================

  test('data persists after closing and reopening same database file', () async {
    // Use a unique temporary database file path
    final testDbName = 'test_persistence_file_${DateTime.now().millisecondsSinceEpoch}.db';
    final testDbPath = join(await getDatabasesPath(), '..', testDbName);
    
    late DatabaseService persistenceService;
    late DatabaseService reopenService;
    
    try {
      // Create a new instance with the file-based path
      persistenceService = DatabaseService.withPath(testDbPath);
      
      final sos = SosMessage(
        id: 'test-persistence-file',
        originDeviceId: 'device-1',
        createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      );

      final payload = sos.encode();
      await persistenceService.insertSos(sos.id, payload, SosStatus.pending);
      
      // Mark an ID as processed
      await persistenceService.markSosIdAsProcessed('test-processed-id');

      // Verify data exists before closing
      final retrievedBefore = await persistenceService.getSosById(sos.id);
      expect(retrievedBefore, isNotNull);
      expect(retrievedBefore!['payload'], payload);
      
      final isSeenBefore = await persistenceService.isSosIdSeen('test-processed-id');
      expect(isSeenBefore, true);

      // Close the database connection WITHOUT deleting the file
      await persistenceService.closeDatabase();
      
      // Force garbage collection to ensure database is closed
      await Future.delayed(Duration(milliseconds: 100));

      // Reopen using the same file path
      reopenService = DatabaseService.withPath(testDbPath);
      
      // Access database to verify it reopens successfully
      final db = await reopenService.database;
      expect(db, isNotNull);

      // Verify data persisted after closing and reopening
      final retrievedAfter = await reopenService.getSosById(sos.id);
      expect(retrievedAfter, isNotNull);
      expect(retrievedAfter!['payload'], payload);
      
      final isSeenAfter = await reopenService.isSosIdSeen('test-processed-id');
      expect(isSeenAfter, true);
    } finally {
      // Cleanup - close both database instances before deleting the file
      await persistenceService.closeDatabase();
      await reopenService.closeDatabase();
      // Add a small delay to ensure file is released
      await Future.delayed(Duration(milliseconds: 100));
      final tempFile = File(testDbPath);
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (e) {
          // Ignore file deletion errors (file might still be locked by OS)
        }
      }
    }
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
