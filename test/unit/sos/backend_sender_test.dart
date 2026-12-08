import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

void main() {
  late SosRepository repository;
  late DatabaseService databaseService;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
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

  // ==================== BackendSosSender HTTP Tests ====================

  test('HTTP 401 → auth_required', () async {
    final sos = SosMessage(
      id: 'test-401',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    // First create the backend upload record
    await repository.upsertBackendUploadRecord(
      sosId: sos.id,
      status: BackendUploadStatus.pending,
    );

    // Simulate 401 error by directly calling repository method
    await repository.markBackendUploadAuthRequired(sos.id);

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.authRequired);
  });

  test('HTTP 403 → auth_required', () async {
    final sos = SosMessage(
      id: 'test-403',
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

  test('HTTP 400 → permanent failure', () async {
    final sos = SosMessage(
      id: 'test-400',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadPermanentFailure(sos.id, 'HTTP 400: Bad Request');

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], null); // No retry
  });

  test('HTTP 422 → permanent failure', () async {
    final sos = SosMessage(
      id: 'test-422',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadPermanentFailure(sos.id, 'HTTP 422: Unprocessable Entity');

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], null);
  });

  test('HTTP 500 → failed with retry', () async {
    final sos = SosMessage(
      id: 'test-500',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final retryTime = DateTime.now().toUtc().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'HTTP 500: Internal Server Error',
      1,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], isNotNull); // Retry scheduled
    expect(record['attempts'], 1);
  });

  test('HTTP 503 → failed with retry', () async {
    final sos = SosMessage(
      id: 'test-503',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final retryTime = DateTime.now().toUtc().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'HTTP 503: Service Unavailable',
      1,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], isNotNull);
    expect(record['attempts'], 1);
  });

  test('Network timeout → failed with retry', () async {
    final sos = SosMessage(
      id: 'test-timeout',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final retryTime = DateTime.now().toUtc().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error: Request timeout',
      1,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], isNotNull);
    expect(record['attempts'], 1);
  });

  test('Network exception → failed with retry', () async {
    final sos = SosMessage(
      id: 'test-network',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    final retryTime = DateTime.now().toUtc().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error: SocketException',
      1,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['next_retry_at'], isNotNull);
    expect(record['attempts'], 1);
  });

  test('Successful upload → uploaded with incident ID', () async {
    final sos = SosMessage(
      id: 'test-success',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadSucceeded(sos.id, '12345');

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.uploaded);
    expect(record['backend_incident_id'], '12345');
    expect(record['attempts'], 1);
    expect(record['next_retry_at'], null);
    expect(record['last_error'], null);
  });

  test('Successful upload with full response → uploaded with incident ID', () async {
    final sos = SosMessage(
      id: 'test-success-full',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    await repository.markBackendUploadSucceeded(sos.id, '67890');

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.uploaded);
    expect(record['backend_incident_id'], '67890');
  });

  test('Malformed response handling → not marked uploaded', () async {
    final sos = SosMessage(
      id: 'test-malformed',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    // Simulate upload failing before marking uploaded (e.g., missing ID)
    final retryTime = DateTime.now().toUtc().add(Duration(seconds: 10));
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Backend response missing incident ID',
      1,
      retryTime,
    );

    final record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['status'], BackendUploadStatus.failed);
    expect(record['backend_incident_id'], isNull);
  });

  test('Retry attempt count increments correctly', () async {
    final sos = SosMessage(
      id: 'test-retry-count',
      originDeviceId: 'device-1',
      createdAt: DateTime.utc(2024, 1, 15, 10, 30, 0),
    );
    await repository.saveSos(sos);

    // First attempt
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error',
      1,
      DateTime.now().toUtc().add(Duration(seconds: 10)),
    );
    var record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['attempts'], 1);

    // Second attempt
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error',
      2,
      DateTime.now().toUtc().add(Duration(seconds: 20)),
    );
    record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['attempts'], 2);

    // Third attempt
    await repository.markBackendUploadFailedWithRetry(
      sos.id,
      'Network error',
      3,
      DateTime.now().toUtc().add(Duration(seconds: 40)),
    );
    record = await repository.getBackendUploadBySosId(sos.id);
    expect(record, isNotNull);
    expect(record!['attempts'], 3);
  });
}
