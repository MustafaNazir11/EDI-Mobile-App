import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  late SosRepository repository;
  late DatabaseService databaseService;

  setUpAll(() {
    // Initialize sqflite_common_ffi for Windows/Linux testing
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    repository = SosRepository.instance;
    databaseService = DatabaseService.instance;
    databaseService.setTestDatabasePath(':memory:');
  });

  tearDown(() async {
    await databaseService.resetDatabase();
  });

  // ==================== Save SOS ====================

  test('new SOS message is successfully saved', () async {
    final sos = SosMessage(
      id: 'test-sos-save',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final saved = await repository.saveSos(sos);
    expect(saved, true);

    final retrieved = await repository.getSosById(sos.id);
    expect(retrieved, isNotNull);
    expect(retrieved!.id, sos.id);
    expect(retrieved.originDeviceId, sos.originDeviceId);
  });

  test('saving the same SOS ID twice does not create duplicate records', () async {
    final sos = SosMessage(
      id: 'test-sos-duplicate-save',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final firstSave = await repository.saveSos(sos);
    expect(firstSave, true);

    final secondSave = await repository.saveSos(sos);
    expect(secondSave, false);

    // Verify only one record exists
    final db = await databaseService.database;
    final count = await db.query('sos', columns: ['COUNT(*) as count']);
    expect(count.first['count'], 1);
  });

  test('duplicate does not overwrite the original SOS payload', () async {
    final sos1 = SosMessage(
      id: 'test-sos-preserve',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      latitude: 12.3456,
      longitude: 78.9012,
      route: ['device-1'],
    );

    await repository.saveSos(sos1);

    final sos2 = SosMessage(
      id: 'test-sos-preserve', // Same ID
      originDeviceId: 'device-2', // Different origin
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0), // Different time
      latitude: 99.9999, // Different location
      longitude: 88.8888,
      route: ['device-2', 'device-3'], // Different route
    );

    final duplicateSave = await repository.saveSos(sos2);
    expect(duplicateSave, false);

    // Verify the original SOS data is preserved
    final retrieved = await repository.getSosById(sos1.id);
    expect(retrieved!.id, sos1.id);
    expect(retrieved.originDeviceId, sos1.originDeviceId);
    expect(retrieved.latitude, sos1.latitude);
    expect(retrieved.longitude, sos1.longitude);
    expect(retrieved.route, sos1.route);
  });

  // ==================== Retrieve SOS ====================

  test('SOS can be retrieved using its ID', () async {
    final sos = SosMessage(
      id: 'test-sos-retrieve',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await repository.saveSos(sos);

    final retrieved = await repository.getSosById(sos.id);
    expect(retrieved, isNotNull);
    expect(retrieved!.id, sos.id);
    expect(retrieved.originDeviceId, sos.originDeviceId);
  });

  test('all SOS messages can be retrieved', () async {
    final sos1 = SosMessage(
      id: 'test-sos-all-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-sos-all-2',
      originDeviceId: 'device-2',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await repository.saveSos(sos1);
    await repository.saveSos(sos2);

    final allSos = await repository.getAllSos();
    expect(allSos.length, 2);
    expect(allSos.any((s) => s.id == sos1.id), true);
    expect(allSos.any((s) => s.id == sos2.id), true);
  });

  test('getAllSos includes SOS with different statuses', () async {
    final sos1 = SosMessage(
      id: 'test-sos-all-pending',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-sos-all-forwarded',
      originDeviceId: 'device-2',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await repository.saveSos(sos1);
    await repository.saveSos(sos2);
    await repository.updateSosStatus(sos2.id, SosStatus.forwarded);

    final allSos = await repository.getAllSos();
    expect(allSos.length, 2);
    expect(allSos.any((s) => s.id == sos1.id), true);
    expect(allSos.any((s) => s.id == sos2.id), true);
  });

  test('SOS messages can be filtered by status', () async {
    final sos1 = SosMessage(
      id: 'test-sos-status-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-sos-status-2',
      originDeviceId: 'device-2',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await repository.saveSos(sos1);
    await repository.saveSos(sos2);

    final pending = await repository.getSosByStatus(SosStatus.pending);
    expect(pending.length, 2);

    await repository.updateSosStatus(sos1.id, SosStatus.forwarded);

    final pending2 = await repository.getSosByStatus(SosStatus.pending);
    expect(pending2.length, 1);
    expect(pending2.first.id, sos2.id);
  });

  test('pending SOS messages can be retrieved', () async {
    final sos1 = SosMessage(
      id: 'test-sos-pending-retrieve-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final sos2 = SosMessage(
      id: 'test-sos-pending-retrieve-2',
      originDeviceId: 'device-2',
      createdAt: DateTime.utc(2024, 1, 15, 11, 30, 0),
    );

    await repository.saveSos(sos1);
    await repository.saveSos(sos2);

    final pending = await repository.getPendingSos();
    expect(pending.length, 2);

    await repository.updateSosStatus(sos1.id, SosStatus.forwarded);

    final pending2 = await repository.getPendingSos();
    expect(pending2.length, 1);
    expect(pending2.first.id, sos2.id);
  });

  // ==================== Update SOS Status ====================

  test('SOS status can be updated', () async {
    final sos = SosMessage(
      id: 'test-sos-status-update',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    await repository.saveSos(sos);
    await repository.updateSosStatus(sos.id, SosStatus.forwarded);

    // Verify payload preserved
    final retrieved = await repository.getSosById(sos.id);
    expect(retrieved!.originDeviceId, sos.originDeviceId);
  });

  // ==================== Duplicate Prevention ====================

  test('processed SOS IDs can be marked', () async {
    final sosId = 'test-sos-marked';
    await repository.markSosIdAsProcessed(sosId);

    final isProcessed = await repository.isSosIdProcessed(sosId);
    expect(isProcessed, true);
  });

  test('processed SOS IDs are cleared after resetDatabase', () async {
    final sosId = 'test-sos-persistence';
    await repository.markSosIdAsProcessed(sosId);

    final isProcessedBefore = await repository.isSosIdProcessed(sosId);
    expect(isProcessedBefore, true);

    // Close and reopen database (reset clears all data)
    await databaseService.resetDatabase();

    // Verify processed ID is cleared - resetDatabase recreates the database
    final isProcessed = await repository.isSosIdProcessed(sosId);
    expect(isProcessed, false);
  });

  // ==================== SOS Data Preservation ====================

  test('original ID, originDeviceId, route, hopCount and timestamp remain unchanged', () async {
    final sos = SosMessage(
      id: 'test-sos-unchanged',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      latitude: 12.3456,
      longitude: 78.9012,
      route: ['device-1', 'device-2'],
      maxHops: 5,
    );

    await repository.saveSos(sos);

    final retrieved = await repository.getSosById(sos.id);
    expect(retrieved!.id, sos.id);
    expect(retrieved.originDeviceId, sos.originDeviceId);
    expect(retrieved.createdAt, sos.createdAt);
    expect(retrieved.route, sos.route);
    expect(retrieved.hopCount, sos.hopCount);
    expect(retrieved.maxHops, sos.maxHops);
  });

  test('null coordinates remain null', () async {
    final sos = SosMessage(
      id: 'test-sos-null-coords',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
      // latitude and longitude are null
    );

    await repository.saveSos(sos);

    final retrieved = await repository.getSosById(sos.id);
    expect(retrieved!.latitude, isNull);
    expect(retrieved.longitude, isNull);
  });

  // ==================== Save If Not Exists ====================

  test('saveSosIfNotExists returns true for new SOS', () async {
    final sos = SosMessage(
      id: 'test-save-if-not-exists',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final saved = await repository.saveSosIfNotExists(sos);
    expect(saved, true);
  });

  test('saveSosIfNotExists returns false for duplicate SOS', () async {
    final sos = SosMessage(
      id: 'test-save-if-not-exists-dup',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );

    final firstSave = await repository.saveSosIfNotExists(sos);
    expect(firstSave, true);

    final secondSave = await repository.saveSosIfNotExists(sos);
    expect(secondSave, false);
  });

  // ==================== Processed SOS IDs ====================

  test('getProcessedSosIds returns list of processed IDs', () async {
    final sosId1 = 'test-processed-1';
    final sosId2 = 'test-processed-2';

    await repository.markSosIdAsProcessed(sosId1);
    await repository.markSosIdAsProcessed(sosId2);

    final processedIds = await repository.getProcessedSosIds();
    expect(processedIds.length, 2);
    expect(processedIds.contains(sosId1), true);
    expect(processedIds.contains(sosId2), true);
  });
}
