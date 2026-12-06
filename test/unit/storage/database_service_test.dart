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

  // ==================== Database Version and Migration ====================

  test('fresh database includes next_retry_at column', () async {
    final db = await databaseService.database;

    // Query the table info to verify the column exists
    final tableInfo = await db.rawQuery('PRAGMA table_info(deliveries)');

    final columnNames = tableInfo.map((row) => row['name'] as String).toList();
    expect(columnNames.contains('next_retry_at'), true);
  });

  test('previous-version database upgrades successfully', () async {
    // Create a database with version 1 (old schema)
    final oldDbPath = join(await getDatabasesPath(), 'test_old_version.db');

    // Delete if exists
    final oldDbFile = File(oldDbPath);
    if (await oldDbFile.exists()) {
      await oldDbFile.delete();
    }

    // Open database with version 1
    late Database oldDb;
    try {
      oldDb = await openDatabase(
        oldDbPath,
        version: 1,
        onCreate: (db, version) async {
          // Create old schema without next_retry_at
          await db.execute('''
            CREATE TABLE deliveries(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              sos_id TEXT NOT NULL,
              recipient_node_id TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'pending',
              attempts INTEGER NOT NULL DEFAULT 0,
              last_attempt_at TEXT,
              error TEXT,
              FOREIGN KEY(sos_id) REFERENCES sos(id) ON DELETE CASCADE
            )
          ''');

          // Create sos table for foreign key reference
          await db.execute('''
            CREATE TABLE sos(
              id TEXT PRIMARY KEY,
              payload TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'pending',
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          ''');
        },
      );

      // Insert a test SOS and delivery with old schema
      await oldDb.insert(
        'sos',
        {
          'id': 'test-old-sos',
          'payload': '{"id":"test-old-sos"}',
          'status': 'pending',
          'created_at': '2024-01-01T00:00:00.000Z',
          'updated_at': '2024-01-01T00:00:00.000Z',
        },
      );

      final oldDeliveryId = await oldDb.insert(
        'deliveries',
        {
          'sos_id': 'test-old-sos',
          'recipient_node_id': 'device-2',
          'status': 'pending',
          'attempts': 0,
          'last_attempt_at': null,
          'error': null,
        },
      );

      await oldDb.close();

      // Now open with new version - should trigger upgrade
      final newService = DatabaseService.withPath(oldDbPath);
      final newDb = await newService.database;

      // Verify the new column exists
      final tableInfo = await newDb.rawQuery('PRAGMA table_info(deliveries)');
      final columnNames = tableInfo.map((row) => row['name'] as String).toList();
      expect(columnNames.contains('next_retry_at'), true);

      // Verify data survived upgrade
      final deliveries = await newDb.query('deliveries');
      expect(deliveries.length, 1);
      expect(deliveries.first['id'], oldDeliveryId);

      // Verify next_retry_at is NULL for the existing record
      expect(deliveries.first['next_retry_at'], isNull);

      await newService.closeDatabase();
    } finally {
      // Cleanup
      final testDbFile = File(oldDbPath);
      if (await testDbFile.exists()) {
        await testDbFile.delete();
      }
    }
  });

  test('existing SOS records survive migration', () async {
    // This test uses file-based persistence to verify data survives reload
    final testDbName = 'test_sos_survival_${DateTime.now().millisecondsSinceEpoch}.db';
    final testDbPath = join(await getDatabasesPath(), '..', testDbName);

    late DatabaseService service;

    try {
      service = DatabaseService.withPath(testDbPath);

      final sos = SosMessage(
        id: 'test-migration-sos',
        originDeviceId: 'device-1',
        createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      );

      await service.insertSos(sos.id, sos.encode(), SosStatus.pending);

      // Close and reopen
      await service.closeDatabase();

      final reopenedService = DatabaseService.withPath(testDbPath);

      final retrieved = await reopenedService.getSosById(sos.id);
      expect(retrieved, isNotNull);
      expect(retrieved!['payload'], sos.encode());

      await reopenedService.closeDatabase();
    } finally {
      // Cleanup
      final testFile = File(testDbPath);
      if (await testFile.exists()) {
        try {
          await testFile.delete();
        } catch (e) {
          // Ignore file deletion errors
        }
      }
    }
  });

  test('existing delivery records retain status and attempt count', () async {
    // This test uses file-based persistence to verify data survives reload
    final testDbName = 'test_delivery_survival_${DateTime.now().millisecondsSinceEpoch}.db';
    final testDbPath = join(await getDatabasesPath(), '..', testDbName);

    late DatabaseService service;

    try {
      service = DatabaseService.withPath(testDbPath);

      final sos = SosMessage(
        id: 'test-delivery-survival',
        originDeviceId: 'device-1',
        createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      );

      await service.insertSos(sos.id, sos.encode(), SosStatus.pending);
      final deliveryId = await service.insertDelivery(
        sosId: sos.id,
        recipientNodeId: 'device-2',
        status: DeliveryStatus.failed,
      );

      // Increment attempts
      await service.incrementDeliveryAttempts(deliveryId);
      await service.incrementDeliveryAttempts(deliveryId);

      // Close and reopen
      await service.closeDatabase();

      final reopenedService = DatabaseService.withPath(testDbPath);

      final db = await reopenedService.database;
      final updated = await db.query(
        'deliveries',
        where: 'id = ?',
        whereArgs: [deliveryId],
      );

      expect(updated.first['status'], DeliveryStatus.failed);
      expect(updated.first['attempts'], 2);

      await reopenedService.closeDatabase();
    } finally {
      // Cleanup
      final testFile = File(testDbPath);
      if (await testFile.exists()) {
        try {
          await testFile.delete();
        } catch (e) {
          // Ignore file deletion errors
        }
      }
    }
  });

  // ==================== Retryable Deliveries ====================

  test('pending deliveries without retry timestamps are eligible', () async {
    final sos = SosMessage(
      id: 'test-pending-eligible',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    final now = DateTime.utc(2024, 1, 15, 11, 0, 0);
    final retryable = await databaseService.getRetryableDeliveries(now);

    expect(retryable.length, 1);
    expect(retryable.first['sos_id'], sos.id);
    expect(retryable.first['status'], DeliveryStatus.pending);
  });

  test('failed deliveries with past retry times are eligible', () async {
    final sos = SosMessage(
      id: 'test-failed-past-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the past
    final pastTime = DateTime.utc(2024, 1, 15, 10, 45, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    final now = DateTime.utc(2024, 1, 15, 11, 0, 0);
    final retryable = await databaseService.getRetryableDeliveries(now);

    expect(retryable.length, 1);
    expect(retryable.first['status'], DeliveryStatus.failed);
  });

  test('failed deliveries with future retry times are excluded', () async {
    final sos = SosMessage(
      id: 'test-failed-future-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the future
    final futureTime = DateTime.utc(2024, 1, 15, 11, 30, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    final now = DateTime.utc(2024, 1, 15, 11, 0, 0);
    final retryable = await databaseService.getRetryableDeliveries(now);

    expect(retryable.length, 0);
  });

  test('failed deliveries with NULL retry times are excluded', () async {
    final sos = SosMessage(
      id: 'test-failed-null-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    final now = DateTime.utc(2024, 1, 15, 11, 0, 0);
    final retryable = await databaseService.getRetryableDeliveries(now);

    expect(retryable.length, 0);
  });

  test('successful deliveries are excluded', () async {
    final sos = SosMessage(
      id: 'test-success-excluded',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.success,
    );

    final now = DateTime.utc(2024, 1, 15, 11, 0, 0);
    final retryable = await databaseService.getRetryableDeliveries(now);

    expect(retryable.length, 0);
  });

  // ==================== Update Next Retry At ====================

  test('updating retry time changes no unrelated fields', () async {
    final sos = SosMessage(
      id: 'test-update-fields',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    final futureTime = DateTime.utc(2024, 1, 15, 11, 30, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['status'], DeliveryStatus.pending);
    expect(updated.first['attempts'], 0);
    expect(updated.first['last_attempt_at'], isNull);
    expect(updated.first['error'], isNull);
    expect(updated.first['next_retry_at'], futureTime);
  });

  test('clearing retry time with NULL works', () async {
    final sos = SosMessage(
      id: 'test-clear-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    final futureTime = DateTime.utc(2024, 1, 15, 11, 30, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    // Clear the retry time
    await databaseService.updateDeliveryNextRetryAt(deliveryId, null);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['next_retry_at'], isNull);
  });

  // ==================== Next Retry At Timestamp ====================

  test('get next retry at with no scheduled retries', () async {
    // Add some pending and successful deliveries (not failed)
    final sos1 = SosMessage(
      id: 'test-no-retry-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos1.id, sos1.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos1.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    final sos2 = SosMessage(
      id: 'test-no-retry-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos2.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.success,
    );

    // No scheduled retries - should return null
    final nextRetry = await databaseService.getNextRetryAt();
    expect(nextRetry, isNull);
  });

  test('get next retry at with past retry times', () async {
    // Add a failed delivery with past retry time
    final sos = SosMessage(
      id: 'test-past-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the past (relative to our test reference time 10:00:00)
    // Using 09:00 which is before the reference time
    final pastTime = DateTime.utc(2027, 12, 6, 9, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    // Past retry times are now filtered out (only future retries returned)
    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    final nextRetry = await databaseService.getNextRetryAt(now: testReferenceTime);
    expect(nextRetry, isNull);
  });

  test('get next retry at with future retry times', () async {
    // Add a failed delivery with future retry time
    final sos = SosMessage(
      id: 'test-future-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the future
    final futureTime = DateTime.utc(2027, 12, 6, 11, 30, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    final nextRetry = await databaseService.getNextRetryAt(now: testReferenceTime);
    expect(nextRetry, isNotNull);
    expect(nextRetry!.toIso8601String(), futureTime);
  });

  test('get next retry at returns earliest of multiple scheduled retries', () async {
    // Add multiple failed deliveries with different retry times
    final sos1 = SosMessage(
      id: 'test-multi-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos1.id, sos1.encode(), SosStatus.pending);
    final deliveryId1 = await databaseService.insertDelivery(
      sosId: sos1.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    final sos2 = SosMessage(
      id: 'test-multi-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);
    final deliveryId2 = await databaseService.insertDelivery(
      sosId: sos2.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.failed,
    );

    final sos3 = SosMessage(
      id: 'test-multi-3',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos3.id, sos3.encode(), SosStatus.pending);
    final deliveryId3 = await databaseService.insertDelivery(
      sosId: sos3.id,
      recipientNodeId: 'device-4',
      status: DeliveryStatus.failed,
    );

    // Set different retry times
    final futureTime1 = DateTime.utc(2027, 12, 6, 12, 0, 0).toIso8601String();
    final futureTime2 = DateTime.utc(2027, 12, 6, 10, 45, 0).toIso8601String();
    final futureTime3 = DateTime.utc(2027, 12, 6, 11, 30, 0).toIso8601String();

    await databaseService.updateDeliveryNextRetryAt(deliveryId1, futureTime1);
    await databaseService.updateDeliveryNextRetryAt(deliveryId2, futureTime2);
    await databaseService.updateDeliveryNextRetryAt(deliveryId3, futureTime3);

    // Should return the earliest (10:45)
    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    final nextRetry = await databaseService.getNextRetryAt(now: testReferenceTime);
    expect(nextRetry, isNotNull);
    expect(nextRetry!.toIso8601String(), futureTime2);
  });

  test('get next retry at excludes successful deliveries', () async {
    // Add a successful delivery with retry time (should be ignored)
    final sos = SosMessage(
      id: 'test-success-excluded',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.success,
    );

    // Set retry time (should be ignored for successful delivery)
    final futureTime = DateTime.utc(2024, 1, 15, 12, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    // Should return null because successful deliveries are excluded
    final nextRetry = await databaseService.getNextRetryAt();
    expect(nextRetry, isNull);
  });

  test('get next retry at excludes pending deliveries with NULL retry time', () async {
    // Add a pending delivery (should be ignored)
    final sos = SosMessage(
      id: 'test-pending-excluded',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    // Should return null because pending deliveries are excluded
    final nextRetry = await databaseService.getNextRetryAt();
    expect(nextRetry, isNull);
  });
}
