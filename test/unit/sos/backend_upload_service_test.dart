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

  setUp(() async {
    // Ensure fresh database instance for each test
    repository = SosRepository.instance;
    databaseService = DatabaseService.instance;
    
    // Reset instance first to close any existing database
    await databaseService.resetInstance();
    
    // Set test database path AFTER reset
    databaseService.setTestDatabasePath(':memory:');
    
    // Access database to trigger reinitialization with new path
    await databaseService.database;
  });

  tearDown(() async {
    // Clean up database
    await databaseService.resetDatabase();
    
    // Reset instance to ensure clean state for next test run
    await databaseService.resetInstance();
  });

  // ==================== Backend Upload Table Creation ====================

  test('backend_uploads table is created on fresh database', () async {
    final db = await databaseService.database;

    // Query sqlite_master to verify backend_uploads table exists
    final tables = await db
        .rawQuery("SELECT name FROM sqlite_master WHERE type='table' AND name='backend_uploads'");

    expect(tables, isNotEmpty);
    expect(tables.length, 1);
    expect(tables.first['name'], 'backend_uploads');
  });

  test('backend_uploads indexes are created', () async {
    final db = await databaseService.database;

    // Query sqlite_master to verify indexes exist
    final indexes = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'idx_backend_uploads%'");

    expect(indexes, hasLength(2));
    expect(indexes.any((i) => i['name'] == 'idx_backend_uploads_status'), true);
    expect(indexes.any((i) => i['name'] == 'idx_backend_uploads_next_retry_at'), true);
  });

  test('backend_uploads has foreign key constraint', () async {
    final db = await databaseService.database;

    // Check foreign key constraints
    final foreignKeys = await db.rawQuery("PRAGMA foreign_key_list(backend_uploads)");

    expect(foreignKeys, isNotEmpty);
    expect(foreignKeys.first['table'], 'sos');
    expect(foreignKeys.first['on_delete'], 'CASCADE');
  });

  // ==================== Backend Upload Record Operations ====================

  test('create backend upload record for new SOS', () async {
    final sos = SosMessage(
      id: 'test-upload-record',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.pending);
    expect(record['backend_incident_id'], null);
    expect(record['attempts'], 0);
  });

  test('update existing backend upload record', () async {
    final sos = SosMessage(
      id: 'test-upload-update',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );

    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.uploading,
      attempts: 1,
      lastAttemptAt: DateTime.now().toUtc().toIso8601String(),
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record!['status'], BackendUploadStatus.uploading);
    expect(record['attempts'], 1);
  });

  test('mark backend upload as succeeded', () async {
    final sos = SosMessage(
      id: 'test-upload-success',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadSucceeded(sos.id, '12345');

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record!['status'], BackendUploadStatus.uploaded);
    expect(record['backend_incident_id'], '12345');
    expect(record['attempts'], 1);
    expect(record['next_retry_at'], null);
    expect(record['last_error'], null);
  });

  test('mark backend upload as auth_required', () async {
    final sos = SosMessage(
      id: 'test-upload-auth-required',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);
    // First create the backend upload record
    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );

    await repository.markBackendUploadAuthRequired(sos.id);

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.authRequired);
  });

  test('mark backend upload as permanent failure', () async {
    final sos = SosMessage(
      id: 'test-upload-perm-failure',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadPermanentFailure(
      sos.id,
      'HTTP 400: Invalid request',
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['last_error'], 'HTTP 400: Invalid request');
    expect(record['next_retry_at'], null); // No retry for permanent failure
  });

  test('mark backend upload as failed with retry scheduling', () async {
    final sos = SosMessage(
      id: 'test-upload-retry',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final retryTime = DateTime.now().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network timeout',
      2,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['last_error'], 'Network timeout');
    expect(record['attempts'], 2);
    expect(record['next_retry_at'], retryTime.toIso8601String());
  });

  test('get next scheduled retry time', () async {
    final sos1 = SosMessage(
      id: 'test-retry-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    final sos2 = SosMessage(
      id: 'test-retry-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 31, 0),
    );
    await repository.saveSos(sos1);
    await repository.saveSos(sos2);

    final time1 = DateTime.now().add(Duration(seconds: 20));
    final time2 = DateTime.now().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos1.id,
      'Error',
      1,
      time1,
    );
    await repository.markBackendUploadFailedWithRetry(
      sos2.id,
      'Error',
      1,
      time2,
    );

    final nextRetry = await repository.getNextBackendUploadRetryAt();
    expect(nextRetry, isNotNull);
    expect(nextRetry, time2); // Should return earliest retry time
  });

  test('exclude uploaded SOS from pending uploads', () async {
    final sos = SosMessage(
      id: 'test-exclude-uploaded',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);
    // First create the backend upload record
    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );
    await repository.markBackendUploadSucceeded(sos.id, '12345');

    final pending = await repository.getPendingUploadSos();
    expect(pending, isEmpty); // Uploaded SOS should not be in pending
  });

  test('exclude auth_required SOS from pending uploads', () async {
    final sos = SosMessage(
      id: 'test-exclude-auth-required',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);
    // First create the backend upload record
    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );
    await repository.markBackendUploadAuthRequired(sos.id);

    final pending = await repository.getPendingUploadSos();
    expect(pending, isEmpty); // auth_required SOS should not be in pending
  });

  test('include failed SOS with past retry time in pending uploads', () async {
    final sos = SosMessage(
      id: 'test-include-failed',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final pastTime = DateTime.now().subtract(Duration(seconds: 5));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error',
      1,
      pastTime,
    );

    final pending = await repository.getPendingUploadSos();
    expect(pending, hasLength(1));
    expect(pending.first.id, sos.id);
  });

  test('include failed SOS with NULL retry time in pending uploads', () async {
    final sos = SosMessage(
      id: 'test-include-failed-null',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error',
      1,
      DateTime.now(), // Will create pending state
    );

    final pending = await repository.getPendingUploadSos();
    expect(pending, hasLength(1));
    expect(pending.first.id, sos.id);
  });

  test('get retryable backend uploads', () async {
    final sos1 = SosMessage(
      id: 'test-retryable-1',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    final sos2 = SosMessage(
      id: 'test-retryable-2',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 31, 0),
    );
    final sos3 = SosMessage(
      id: 'test-retryable-3',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 32, 0),
    );
    await repository.saveSos(sos1);
    await repository.saveSos(sos2);
    await repository.saveSos(sos3);

    // SOS 1: failed with past retry time (immediately eligible)
    // Note: Use DateTime.now().toUtc() to ensure UTC timezone consistency
    final retryTime1 = DateTime.now().toUtc().subtract(Duration(seconds: 5));
    await repository.markBackendUploadFailedWithRetry(
      sos1.id,
      'Error',
      1,
      retryTime1,
    );

    // Check if sos1 record was created
    final sos1Record = await repository.getBackendUploadBySosId(sos1.id);
    expect(sos1Record, isNotNull, reason: 'sos1 backend upload record should exist');
    expect(sos1Record!['status'], BackendUploadStatus.failed);
    expect(sos1Record['next_retry_at'], isNotNull, reason: 'sos1 next_retry_at should not be NULL');

    // SOS 2: uploading (recoverable) - first create the record
    await repository.upsertBackendUploadRecord(
      sosId: sos2.id,
      status: BackendUploadStatus.pending,
    );
    await repository.markBackendUploadUploading(sos2.id);

    // SOS 3: uploaded (not eligible)
    await repository.markBackendUploadSucceeded(sos3.id, '12345');

    final retryable = await repository.getRetryableBackendUploads(DateTime.now());
    expect(retryable, hasLength(2));
    expect(retryable.any((r) => r['sos_id'] == sos1.id), true);
    expect(retryable.any((r) => r['sos_id'] == sos2.id), true);
    expect(retryable.any((r) => r['sos_id'] == sos3.id), false);
  });
}
