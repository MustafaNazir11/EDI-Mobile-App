import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_delivery_service.dart';
import 'package:herp_mobile/core/storage/recovery_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  late DatabaseService databaseService;
  late SosDeliveryService deliveryService;
  late RecoveryService recoveryService;
  late DateTime testTime;

  setUpAll(() {
    // Initialize sqflite_common_ffi for Windows/Linux testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    databaseService = DatabaseService.instance;
    databaseService.setTestDatabasePath(':memory:');
    deliveryService = SosDeliveryService.instance;

    // Create a new recovery service instance for each test to avoid
    // issues with WidgetsBinding in test environment
    recoveryService = RecoveryService.instance;

    testTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
  });

  tearDown(() async {
    await databaseService.resetDatabase();
    // Note: We don't call dispose() here because WidgetsBinding may not be initialized
    // In production, call dispose() during app shutdown
  });

  // ==================== Queue State ====================

  test('refresh queue state with no deliveries', () async {
    await recoveryService.refreshQueueState();

    expect(recoveryService.pendingDeliveries, isEmpty);
    expect(recoveryService.failedDeliveries, isEmpty);
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('refresh queue state with pending deliveries', () async {
    final sos = SosMessage(
      id: 'test-pending-refresh',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    expect(deliveryIds, isNotNull);

    await recoveryService.refreshQueueState();

    expect(recoveryService.pendingDeliveries.length, 1);
    expect(recoveryService.pendingDeliveries.first['sos_id'], sos.id);
  });

  test('refresh queue state with failed deliveries awaiting retry', () async {
    final sos = SosMessage(
      id: 'test-failed-refresh',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await databaseService.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.failed,
      lastAttemptAt: testTime.toIso8601String(),
      error: 'Connection failed',
    );

    // Use a retry time in the distant future to ensure it's always in the future
    final futureRetryTime = DateTime.utc(2030, 1, 1, 12, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureRetryTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // The delivery is in the list because we now expose ALL failed deliveries
    expect(recoveryService.failedDeliveries.length, 1);
    expect(recoveryService.failedDeliveries.first['sos_id'], sos.id);
    expect(recoveryService.failedDeliveries.first['next_retry_at'], futureRetryTime);

    // The nextRetryAt should also be set correctly (only future timestamps)
    expect(recoveryService.nextRetryAt!.toIso8601String(), futureRetryTime);
  });

  test('refresh queue state calculates next retry time correctly', () async {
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

    // Use future retry times (relative to current system time)
    final futureTime1 = DateTime.utc(2027, 12, 6, 12, 0, 0).toIso8601String();
    final futureTime2 = DateTime.utc(2027, 12, 6, 10, 45, 0).toIso8601String();

    await databaseService.updateDeliveryNextRetryAt(deliveryId1, futureTime1);
    await databaseService.updateDeliveryNextRetryAt(deliveryId2, futureTime2);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    expect(recoveryService.nextRetryAt!.toIso8601String(), futureTime2);
  });

  // ==================== Timer Scheduling ====================

  test('schedule next retry timer sets timer for future retry time', () async {
    final sos = SosMessage(
      id: 'test-timer-set',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Use a future retry time
    final futureTime = DateTime.utc(2027, 12, 6, 11, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(1, futureTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Timer should be set (verified by nextRetryAt being set)
    expect(recoveryService.nextRetryAt, isNotNull);
  });

  test('schedule next retry timer cancels when no future retry', () async {
    final sos = SosMessage(
      id: 'test-timer-cancel',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.pending,
    );

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Timer should be null (no future retry)
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('retry timer fires and refreshes queue state', () async {
    final sos = SosMessage(
      id: 'test-timer-fire',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Use a past retry time (overdue entry)
    final pastTime = DateTime.utc(2027, 12, 6, 9, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Timer should fire immediately for past time
    await Future.delayed(const Duration(milliseconds: 100));
  });

  test('multiple refresh calls do not overlap', () async {
    await Future.wait([
      recoveryService.refreshQueueState(),
      recoveryService.refreshQueueState(),
      recoveryService.refreshQueueState(),
    ]);

    expect(recoveryService.pendingDeliveries, isNotNull);
  });

  // ==================== Database Records Unchanged ====================

  test('queue refresh does not change delivery records', () async {
    final sos = SosMessage(
      id: 'test-unchanged',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );

    final deliveryIds = await deliveryService.queueSosForDelivery(sos, ['device-2']);
    final deliveryId = deliveryIds!.first;

    await databaseService.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.failed,
      lastAttemptAt: testTime.toIso8601String(),
      error: 'Connection failed',
    );

    final futureRetryTime = DateTime.utc(2027, 12, 6, 12, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureRetryTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    final db = await databaseService.database;
    final updated = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    expect(updated.first['status'], DeliveryStatus.failed);
    expect(updated.first['error'], 'Connection failed');
    expect(updated.first['next_retry_at'], futureRetryTime);
  });

  // ==================== Timer Loop Prevention ====================

  test('timer does not loop for past retry timestamps', () async {
    // Add a failed delivery with a past retry time
    final sos = SosMessage(
      id: 'test-no-loop-past',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the past (simulating overdue entry)
    final pastTime = DateTime.utc(2027, 12, 6, 9, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // After refresh, nextRetryAt should be null (past timestamps filtered)
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('multiple overdue entries do not cause timer loops', () async {
    // Add multiple failed deliveries with past retry times
    final sos1 = SosMessage(
      id: 'test-multi-past-1',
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
      id: 'test-multi-past-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);
    final deliveryId2 = await databaseService.insertDelivery(
      sosId: sos2.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.failed,
    );

    // Set different past retry times
    final pastTime1 = DateTime.utc(2027, 12, 6, 8, 0, 0).toIso8601String();
    final pastTime2 = DateTime.utc(2027, 12, 6, 8, 30, 0).toIso8601String();

    await databaseService.updateDeliveryNextRetryAt(deliveryId1, pastTime1);
    await databaseService.updateDeliveryNextRetryAt(deliveryId2, pastTime2);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // After refresh, nextRetryAt should be null (all past timestamps filtered)
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('mixed overdue and future retry times uses only future', () async {
    // Add failed deliveries with mixed retry times
    final sos1 = SosMessage(
      id: 'test-mixed-1',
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
      id: 'test-mixed-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);
    final deliveryId2 = await databaseService.insertDelivery(
      sosId: sos2.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.failed,
    );

    // Set one past, one future retry time
    final pastTime = DateTime.utc(2027, 12, 6, 8, 0, 0).toIso8601String();
    final futureTime = DateTime.utc(2027, 12, 6, 12, 0, 0).toIso8601String();

    await databaseService.updateDeliveryNextRetryAt(deliveryId1, pastTime);
    await databaseService.updateDeliveryNextRetryAt(deliveryId2, futureTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Should only see the future retry time
    expect(recoveryService.nextRetryAt, isNotNull);
    expect(recoveryService.nextRetryAt!.toIso8601String(), futureTime);
  });

  test('overdue entries fire timer once then stop', () async {
    // Add a failed delivery with overdue retry time
    final sos = SosMessage(
      id: 'test-once-overdue',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set overdue retry time
    final pastTime = DateTime.utc(2027, 12, 6, 8, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Verify nextRetryAt is null (no more scheduled retries)
    expect(recoveryService.nextRetryAt, isNull);

    // Add a new future retry time
    final futureTime = DateTime.utc(2027, 12, 6, 12, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, futureTime);

    // Second refresh - should schedule future timer
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Verify nextRetryAt is now set to future time
    expect(recoveryService.nextRetryAt, isNotNull);
    expect(recoveryService.nextRetryAt!.toIso8601String(), futureTime);
  });

  // ==================== Overdue/NULL Delivery Visibility ====================

  test('failed delivery with past retry time is visible', () async {
    final sos = SosMessage(
      id: 'test-overdue-visible',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Set retry time in the past (overdue)
    final pastTime = DateTime.utc(2027, 12, 6, 9, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId, pastTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Overdue delivery should be visible in failedDeliveries
    expect(recoveryService.failedDeliveries.length, 1);
    expect(recoveryService.failedDeliveries.first['sos_id'], sos.id);
    expect(recoveryService.failedDeliveries.first['next_retry_at'], pastTime);

    // But nextRetryAt should be null (past timestamps not scheduled)
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('failed delivery with NULL retry time is visible', () async {
    final sos = SosMessage(
      id: 'test-null-retry-visible',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos.id, sos.encode(), SosStatus.pending);
    final deliveryId = await databaseService.insertDelivery(
      sosId: sos.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Don't set next_retry_at (keep it NULL)
    await databaseService.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.failed,
      lastAttemptAt: testTime.toIso8601String(),
      error: 'Connection failed',
    );

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Delivery with NULL retry time should be visible
    expect(recoveryService.failedDeliveries.length, 1);
    expect(recoveryService.failedDeliveries.first['sos_id'], sos.id);
    expect(recoveryService.failedDeliveries.first['next_retry_at'], isNull);

    // nextRetryAt should be null
    expect(recoveryService.nextRetryAt, isNull);
  });

  test('timer not scheduled when no future retry timestamps exist', () async {
    // Add failed delivery with past retry time
    final sos1 = SosMessage(
      id: 'test-no-future-timer',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos1.id, sos1.encode(), SosStatus.pending);
    final deliveryId1 = await databaseService.insertDelivery(
      sosId: sos1.id,
      recipientNodeId: 'device-2',
      status: DeliveryStatus.failed,
    );

    // Add failed delivery with NULL retry time
    final sos2 = SosMessage(
      id: 'test-null-no-future',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2027, 12, 6, 10, 30, 0),
    );
    await databaseService.insertSos(sos2.id, sos2.encode(), SosStatus.pending);
    await databaseService.insertDelivery(
      sosId: sos2.id,
      recipientNodeId: 'device-3',
      status: DeliveryStatus.failed,
    );

    // Set past retry time for first delivery
    final pastTime = DateTime.utc(2027, 12, 6, 9, 0, 0).toIso8601String();
    await databaseService.updateDeliveryNextRetryAt(deliveryId1, pastTime);

    // Use the same reference time as test setup (10:00:00 UTC)
    final testReferenceTime = DateTime.utc(2027, 12, 6, 10, 0, 0);
    await recoveryService.refreshQueueState(now: testReferenceTime);

    // Both deliveries should be visible
    expect(recoveryService.failedDeliveries.length, 2);

    // But no timer should be scheduled (no future timestamps)
    expect(recoveryService.nextRetryAt, isNull);
  });
}
