import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Repository for SOS messages with SQLite persistence and duplicate prevention.
class SosRepository {
  SosRepository._privateConstructor();

  static final SosRepository instance = SosRepository._privateConstructor();

  final DatabaseService _database = DatabaseService.instance;

  /// Save an SOS message to the database.
  /// Returns true if the message was newly inserted, false if it already existed.
  /// Never overwrites an existing SOS record.
  Future<bool> saveSos(SosMessage sos) async {
    final payload = sos.encode();
    return await _database.insertSos(sos.id, payload, SosStatus.pending);
  }

  /// Save an SOS message only if it doesn't already exist.
  /// Returns true if inserted, false if duplicate.
  /// This method preserves the original SOS payload exactly as provided.
  Future<bool> saveSosIfNotExists(SosMessage sos) async {
    final payload = sos.encode();
    return await _database.insertSosIfNotExists(sos.id, payload);
  }

  /// Get an SOS message by ID.
  /// Returns the decoded SosMessage or null if not found.
  Future<SosMessage?> getSosById(String id) async {
    final dbRecord = await _database.getSosById(id);
    if (dbRecord == null) return null;

    return _decodeOrQuarantine(dbRecord);
  }

  /// Get all SOS messages.
  /// Returns a list of decoded SosMessages ordered by creation time.
  Future<List<SosMessage>> getAllSos() async {
    final dbRecords = await _database.getAllSos();
    return _decodeAll(dbRecords);
  }

  /// Get SOS messages by status.
  /// Returns a list of decoded SosMessages with the given status.
  Future<List<SosMessage>> getSosByStatus(String status) async {
    final dbRecords = await _database.getSosByStatus(status);
    return _decodeAll(dbRecords);
  }

  /// Get all pending SOS messages.
  /// Returns a list of decoded SosMessages with 'pending' status.
  Future<List<SosMessage>> getPendingSos() async {
    final dbRecords = await _database.getPendingSos();
    return _decodeAll(dbRecords);
  }

  /// Update an SOS message's status.
  /// Returns the number of records updated.
  Future<int> updateSosStatus(String id, String status) async {
    return await _database.updateSosStatus(id, status);
  }

  /// Check if an SOS ID has been processed (duplicate prevention).
  /// Returns true if the ID has been seen, false otherwise.
  Future<bool> isSosIdProcessed(String sosId) async {
    return await _database.isSosIdSeen(sosId);
  }

  /// Mark an SOS ID as processed.
  /// Use this to track which SOS messages have already been handled to prevent duplicates.
  Future<void> markSosIdAsProcessed(String sosId) async {
    await _database.markSosIdAsProcessed(sosId);
  }

  /// Remove a processed SOS ID from the seen IDs table.
  /// Only use this if you need to reset duplicate tracking for testing.
  Future<void> removeProcessedId(String sosId) async {
    await _database.removeProcessedId(sosId);
  }

  /// Get all processed SOS IDs.
  /// Returns a list of SOS IDs that have been marked as processed.
  Future<List<String>> getProcessedSosIds() async {
    return await _database.getProcessedSosIds();
  }

  /// Get all SOS messages eligible for backend upload.
  ///
  /// Eligibility is determined exclusively by backend upload state:
  /// - SOS with no backend upload record (pending upload)
  /// - SOS with failed upload (retryable)
  /// - SOS with uploading state from interrupted session (recoverable)
  ///
  /// Excludes SOS that have been successfully uploaded or are auth_required.
  Future<List<SosMessage>> getPendingUploadSos() async {
    final db = await _database.database;
    final dbRecords = await db.rawQuery('''
      SELECT s.* FROM sos s
      LEFT JOIN backend_uploads bu ON s.id = bu.sos_id
      WHERE s.status != '${SosStatus.corrupt}'
        AND (bu.id IS NULL
         OR bu.status IN ('${BackendUploadStatus.pending}',
                         '${BackendUploadStatus.uploading}',
                         '${BackendUploadStatus.failed}'))
      ORDER BY s.created_at ASC
    ''');
    return _decodeAll(dbRecords);
  }

  /// Get an SOS message by ID with backend upload status.
  /// Returns the decoded SosMessage or null if not found.
  Future<SosMessage?> getSosWithBackendUpload(String id) async {
    final db = await _database.database;
    final result = await db.rawQuery(
      '''
      SELECT s.*, bu.status, bu.backend_incident_id, bu.attempts, bu.last_attempt_at, bu.next_retry_at, bu.last_error
      FROM sos s
      LEFT JOIN backend_uploads bu ON s.id = bu.sos_id
      WHERE s.id = ?
    ''',
      [id],
    );

    if (result.isEmpty) return null;

    return _decodeOrQuarantine(result.first);
  }

  /// Create or update a backend upload record.
  /// Returns the database ID of the upload record.
  Future<int> upsertBackendUploadRecord({
    required String sosId,
    required String status,
    String? backendIncidentId,
    int attempts = 0,
    String? lastAttemptAt,
    String? nextRetryAt,
    String? lastError,
  }) async {
    return await _database.upsertBackendUploadRecord(
      sosId: sosId,
      status: status,
      backendIncidentId: backendIncidentId,
      attempts: attempts,
      lastAttemptAt: lastAttemptAt,
      nextRetryAt: nextRetryAt,
      lastError: lastError,
    );
  }

  /// Get a backend upload record by SOS ID.
  Future<Map<String, dynamic>?> getBackendUploadBySosId(String sosId) async {
    return await _database.getBackendUploadBySosId(sosId);
  }

  /// Get all backend upload records (for debugging).
  Future<List<Map<String, dynamic>>> getAllBackendUploads() async {
    return await _database.getAllBackendUploads();
  }

  /// Mark an SOS as uploaded to the backend.
  /// Returns the number of records updated.
  Future<int> markSosUploaded(String id) async {
    return await _database.updateSosStatus(id, SosStatus.uploaded);
  }

  /// Mark an SOS upload as failed (for retry purposes).
  /// Returns the number of records updated.
  Future<int> markSosUploadFailed(String id) async {
    return await _database.updateSosStatus(id, SosStatus.pending);
  }

  /// Mark a backend upload record as auth_required.
  /// Use this when authentication fails and we want to pause retries.
  Future<int> markBackendUploadAuthRequired(String sosId) async {
    return await _database.updateBackendUploadStatus(
      sosId,
      BackendUploadStatus.authRequired,
    );
  }

  /// Get the next scheduled retry time for any pending upload.
  /// Returns null if no future retries are scheduled.
  Future<DateTime?> getNextBackendUploadRetryAt({DateTime? now}) async {
    return await _database.getNextBackendUploadRetryAt(now: now);
  }

  /// Get backend upload records that are eligible for retry at the specified time.
  Future<List<Map<String, dynamic>>> getRetryableBackendUploads(
    DateTime now,
  ) async {
    return await _database.getRetryableBackendUploads(now);
  }

  /// Mark a backend upload as permanent failure (400/422).
  /// These should not be retried automatically.
  Future<int> markBackendUploadPermanentFailure(
    String sosId,
    String error,
  ) async {
    final db = await _database.database;
    final now = DateTime.now().toUtc().toIso8601String();

    // Check if record exists
    final existing = await db.query(
      'backend_uploads',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );

    final updates = <String, dynamic>{
      'status': BackendUploadStatus.failed,
      'last_attempt_at': now,
      'last_error': error,
      'next_retry_at': null, // No retry for permanent failures
    };

    if (existing.isEmpty) {
      // Insert new record
      updates['sos_id'] = sosId;
      updates['attempts'] = 1;
      return await db.insert('backend_uploads', updates);
    } else {
      // Update existing record
      return await db.update(
        'backend_uploads',
        updates,
        where: 'sos_id = ?',
        whereArgs: [sosId],
      );
    }
  }

  /// Mark a backend upload as uploading (in progress).
  Future<int> markBackendUploadUploading(String sosId) async {
    final db = await _database.database;
    final now = DateTime.now().toUtc().toIso8601String();

    return await db.update(
      'backend_uploads',
      {'status': BackendUploadStatus.uploading, 'last_attempt_at': now},
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );
  }

  /// Clear uploading status for a backend upload (e.g., after timeout).
  Future<int> clearBackendUploadUploading(String sosId) async {
    final db = await _database.database;

    return await db.update(
      'backend_uploads',
      {'status': BackendUploadStatus.pending},
      where: 'sos_id = ? AND status = ?',
      whereArgs: [sosId, BackendUploadStatus.uploading],
    );
  }

  /// Mark a backend upload as succeeded.
  /// Returns the number of records updated.
  Future<int> markBackendUploadSucceeded(
    String sosId,
    String backendIncidentId,
  ) async {
    final db = await _database.database;
    final now = DateTime.now().toUtc().toIso8601String();

    // Check if record exists
    final existing = await db.query(
      'backend_uploads',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );

    final updates = <String, dynamic>{
      'status': BackendUploadStatus.uploaded,
      'backend_incident_id': backendIncidentId,
      'attempts': 1,
      'last_attempt_at': now,
      'next_retry_at': null,
      'last_error': null,
    };

    if (existing.isEmpty) {
      // Insert new record
      updates['sos_id'] = sosId;
      return await db.insert('backend_uploads', updates);
    } else {
      // Update existing record
      return await db.update(
        'backend_uploads',
        updates,
        where: 'sos_id = ?',
        whereArgs: [sosId],
      );
    }
  }

  /// Mark a backend upload as failed with retry scheduling.
  /// Returns the number of records updated.
  Future<int> markBackendUploadFailedWithRetry(
    String sosId,
    String error,
    int attemptCount,
    DateTime nextRetryAt,
  ) async {
    final db = await _database.database;
    final now = DateTime.now().toUtc().toIso8601String();

    // Check if record exists
    final existing = await db.query(
      'backend_uploads',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );

    final updates = <String, dynamic>{
      'status': BackendUploadStatus.failed,
      'last_attempt_at': now,
      'attempts': attemptCount,
      'last_error': error,
      'next_retry_at': nextRetryAt.toIso8601String(),
    };

    if (existing.isEmpty) {
      // Insert new record
      updates['sos_id'] = sosId;
      return await db.insert('backend_uploads', updates);
    } else {
      // Update existing record
      return await db.update(
        'backend_uploads',
        updates,
        where: 'sos_id = ?',
        whereArgs: [sosId],
      );
    }
  }

  /// Decodes a stored row. A payload that no longer decodes is marked
  /// [SosStatus.corrupt] (kept, never forwarded) and null is returned, so one
  /// bad row cannot break every query.
  Future<SosMessage?> _decodeOrQuarantine(Map<String, dynamic> row) async {
    try {
      return SosMessage.decode(row['payload'] as String);
    } catch (_) {
      await _database.updateSosStatus(row['id'] as String, SosStatus.corrupt);
      return null;
    }
  }

  Future<List<SosMessage>> _decodeAll(List<Map<String, dynamic>> rows) async {
    final messages = <SosMessage>[];
    for (final row in rows) {
      final sos = await _decodeOrQuarantine(row);
      if (sos != null) messages.add(sos);
    }
    return messages;
  }
}
