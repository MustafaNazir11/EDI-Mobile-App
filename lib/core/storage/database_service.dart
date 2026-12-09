import 'dart:async';

import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

/// Database version for migration tracking.
const int _databaseVersion = 6;

/// Database name.
const String _databaseName = 'herp_database.db';

/// SOS message status values.
class SosStatus {
  SosStatus._();

  static const String pending = 'pending';
  static const String forwarded = 'forwarded';
  static const String uploaded = 'uploaded';
  static const String expired = 'expired';

  /// The stored payload could not be decoded. Kept for inspection, never
  /// forwarded or uploaded.
  static const String corrupt = 'corrupt';
}

/// One delivery record per (SOS, recipient). Also created by the v5 migration.
const String _deliveriesUniqueIndex = '''
  CREATE UNIQUE INDEX IF NOT EXISTS idx_deliveries_sos_recipient
  ON deliveries(sos_id, recipient_node_id)
''';

/// Incomplete incoming BLE transfers (schema v6), used by
/// SqlitePartialTransferStore. Created by onCreate and by the v6 upgrade.
/// IF NOT EXISTS: when an older build opens a v6 database, sqflite silently
/// sets the version back to 5 and keeps these tables, so a later v6 build runs
/// this upgrade again.
Future<void> _createPartialTransferTables(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE IF NOT EXISTS partial_transfers(
      transfer_id INTEGER PRIMARY KEY,
      sos_id TEXT NOT NULL,
      total_length INTEGER NOT NULL,
      frame_count INTEGER NOT NULL,
      frame_payload_size INTEGER NOT NULL,
      message_crc INTEGER NOT NULL,
      received_count INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
  ''');
  await db.execute('''
    CREATE INDEX IF NOT EXISTS idx_partial_transfers_updated
    ON partial_transfers(updated_at)
  ''');
  await db.execute('''
    CREATE INDEX IF NOT EXISTS idx_partial_transfers_sos
    ON partial_transfers(sos_id)
  ''');
  await db.execute('''
    CREATE TABLE IF NOT EXISTS partial_frames(
      transfer_id INTEGER NOT NULL
        REFERENCES partial_transfers(transfer_id) ON DELETE CASCADE,
      frame_index INTEGER NOT NULL,
      payload BLOB NOT NULL,
      PRIMARY KEY(transfer_id, frame_index)
    )
  ''');
}

/// Delivery status values.
class DeliveryStatus {
  DeliveryStatus._();

  static const String pending = 'pending';
  static const String success = 'success';
  static const String failed = 'failed';
}

/// Backend upload status values.
class BackendUploadStatus {
  BackendUploadStatus._();

  static const String pending = 'pending';
  static const String uploading = 'uploading';
  static const String uploaded = 'uploaded';
  static const String failed = 'failed';
  static const String authRequired = 'auth_required';
}

/// Database service for persistent SOS storage, duplicate prevention, and delivery tracking.
class DatabaseService {
  DatabaseService._privateConstructor();

  static final DatabaseService instance = DatabaseService._privateConstructor();

  Database? _database;
  String? _testDatabasePath;

  /// Create a new database service instance with the given path.
  /// Use this to test persistence across close/reopen cycles.
  factory DatabaseService.withPath(String path) {
    final service = DatabaseService._privateConstructor();
    service._testDatabasePath = path;
    return service;
  }

  /// Set test database path (for unit testing).
  void setTestDatabasePath(String path) {
    _testDatabasePath = path;
  }

  /// Get the database instance.
  Future<Database> get database async {
    _database ??= await _initDatabase();
    return _database!;
  }

  /// Initialize the database and create tables.
  Future<Database> _initDatabase() async {
    final path =
        _testDatabasePath ?? join(await getDatabasesPath(), _databaseName);

    return await openDatabase(
      path,
      version: _databaseVersion,
      onConfigure: _onConfigure,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  /// Configure database - enable foreign keys for SQLite.
  Future<void> _onConfigure(Database db) async {
    // Enable foreign key enforcement for SQLite
    await db.execute('PRAGMA foreign_keys = ON');
  }

  /// Upgrade database schema when version changes.
  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    // Version 2: Add next_retry_at column to deliveries table
    if (oldVersion < 2) {
      await db.execute('ALTER TABLE deliveries ADD COLUMN next_retry_at TEXT');
    }
    // Version 3: Add backend_incident_id column to sos table
    if (oldVersion < 3) {
      await db.execute('ALTER TABLE sos ADD COLUMN backend_incident_id TEXT');
    }
    // Version 4: Create dedicated backend_uploads table
    if (oldVersion < 4) {
      await db.execute('''
        CREATE TABLE backend_uploads(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          sos_id TEXT NOT NULL UNIQUE,
          status TEXT NOT NULL DEFAULT '${BackendUploadStatus.pending}',
          backend_incident_id TEXT,
          attempts INTEGER NOT NULL DEFAULT 0,
          last_attempt_at TEXT,
          next_retry_at TEXT,
          last_error TEXT,
          FOREIGN KEY(sos_id) REFERENCES sos(id) ON DELETE CASCADE
        )
      ''');
      // Create indexes
      await db.execute('''
        CREATE INDEX idx_backend_uploads_status ON backend_uploads(status)
      ''');
      await db.execute('''
        CREATE INDEX idx_backend_uploads_next_retry_at ON backend_uploads(next_retry_at)
      ''');
      // Migrate existing backend_incident_id values to new table
      // SOS without backend_incident_id get pending status
      // SOS with backend_incident_id get uploaded status
      await db.execute('''
        INSERT INTO backend_uploads (sos_id, status, backend_incident_id, attempts, last_attempt_at)
        SELECT id, 
               CASE WHEN backend_incident_id IS NULL THEN '${BackendUploadStatus.pending}' ELSE '${BackendUploadStatus.uploaded}' END,
               backend_incident_id,
               0,
               NULL
        FROM sos
      ''');
    }
    // Version 5: one delivery record per (SOS, recipient). Duplicates from
    // older versions are collapsed first, keeping a successful record if any,
    // otherwise the oldest. Plain SQL only: Android 7 ships SQLite 3.9, which
    // has no window functions.
    if (oldVersion < 5) {
      await db.execute('''
        DELETE FROM deliveries WHERE EXISTS (
          SELECT 1 FROM deliveries d2
          WHERE d2.sos_id = deliveries.sos_id
            AND d2.recipient_node_id = deliveries.recipient_node_id
            AND ((d2.status = '${DeliveryStatus.success}') >
                   (deliveries.status = '${DeliveryStatus.success}')
                 OR ((d2.status = '${DeliveryStatus.success}') =
                       (deliveries.status = '${DeliveryStatus.success}')
                     AND d2.id < deliveries.id))
        )
      ''');
      await db.execute(_deliveriesUniqueIndex);
    }
    // Version 6: partial BLE transfers. New tables only; no data changes.
    if (oldVersion < 6) {
      await _createPartialTransferTables(db);
    }
    // The sos.backend_incident_id column added in version 3 is no longer used
    // (backend_uploads holds the incident ID). It is left in place on upgraded
    // databases because SQLite before 3.35 cannot drop columns; fresh
    // databases never create it.
  }

  /// Create database tables on first creation.
  Future<void> _onCreate(Database db, int version) async {
    // SOS table
    await db.execute('''
      CREATE TABLE sos(
        id TEXT PRIMARY KEY,
        payload TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT '${SosStatus.pending}',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    // Index for SOS status queries
    await db.execute('''
      CREATE INDEX idx_sos_status ON sos(status)
    ''');

    // Index for SOS created_at queries
    await db.execute('''
      CREATE INDEX idx_sos_created_at ON sos(created_at)
    ''');

    // Seen IDs table for duplicate prevention
    await db.execute('''
      CREATE TABLE seen_ids(
        sos_id TEXT PRIMARY KEY,
        processed_at TEXT NOT NULL
      )
    ''');

    // Index for seen_ids queries
    await db.execute('''
      CREATE INDEX idx_seen_ids_sos_id ON seen_ids(sos_id)
    ''');

    // Deliveries table
    await db.execute('''
      CREATE TABLE deliveries(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sos_id TEXT NOT NULL,
        recipient_node_id TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT '${DeliveryStatus.pending}',
        attempts INTEGER NOT NULL DEFAULT 0,
        last_attempt_at TEXT,
        error TEXT,
        next_retry_at TEXT,
        FOREIGN KEY(sos_id) REFERENCES sos(id) ON DELETE CASCADE
      )
    ''');

    // Index for deliveries SOS ID
    await db.execute('''
      CREATE INDEX idx_deliveries_sos_id ON deliveries(sos_id)
    ''');

    // Index for deliveries status
    await db.execute('''
      CREATE INDEX idx_deliveries_status ON deliveries(status)
    ''');

    await db.execute(_deliveriesUniqueIndex);

    // Backend uploads table
    await db.execute('''
      CREATE TABLE backend_uploads(
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sos_id TEXT NOT NULL UNIQUE,
        status TEXT NOT NULL DEFAULT '${BackendUploadStatus.pending}',
        backend_incident_id TEXT,
        attempts INTEGER NOT NULL DEFAULT 0,
        last_attempt_at TEXT,
        next_retry_at TEXT,
        last_error TEXT,
        FOREIGN KEY(sos_id) REFERENCES sos(id) ON DELETE CASCADE
      )
    ''');

    // Index for backend_uploads status
    await db.execute('''
      CREATE INDEX idx_backend_uploads_status ON backend_uploads(status)
    ''');

    // Index for backend_uploads next_retry_at
    await db.execute('''
      CREATE INDEX idx_backend_uploads_next_retry_at ON backend_uploads(next_retry_at)
    ''');

    await _createPartialTransferTables(db);
  }

  /// Reset the database (for testing).
  Future<void> resetDatabase() async {
    final path =
        _testDatabasePath ?? join(await getDatabasesPath(), _databaseName);
    try {
      await deleteDatabase(path);
    } on DatabaseException {
      // Database doesn't exist, that's fine
    }
    _database = null;
  }

  /// Close the database connection without deleting the file.
  /// Use this to test persistence across close/reopen cycles.
  Future<void> closeDatabase() async {
    if (_database != null) {
      await _database!.close();
      _database = null;
    }
  }

  /// Reset the database instance for testing.
  /// Use this to force reinitialization with a new path.
  Future<void> resetInstance() async {
    await closeDatabase();
    _testDatabasePath = null;
  }

  // ==================== SOS Operations ====================

  /// Insert an SOS record.
  /// Returns true if inserted, false if duplicate (sos_id already exists).
  /// Never updates existing records to preserve original SOS data.
  Future<bool> insertSos(String id, String payload, String status) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    try {
      await db.insert('sos', {
        'id': id,
        'payload': payload,
        'status': status,
        'created_at': now,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.fail);
      return true;
    } on DatabaseException catch (e) {
      if (e.toString().contains('UNIQUE')) {
        // SOS already exists - do NOT overwrite
        return false;
      }
      rethrow;
    }
  }

  /// Insert an SOS only if it doesn't already exist.
  /// Returns true if inserted, false if duplicate.
  /// Never modifies existing SOS records.
  ///
  /// Pass [executor] to run inside a caller's transaction (its `txn`).
  Future<bool> insertSosIfNotExists(
    String id,
    String payload, {
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await database;
    final now = DateTime.now().toUtc().toIso8601String();

    try {
      await db.insert('sos', {
        'id': id,
        'payload': payload,
        'status': SosStatus.pending,
        'created_at': now,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.fail);
      return true;
    } on DatabaseException catch (e) {
      // Check for unique constraint violation
      if (e.toString().contains('UNIQUE')) {
        // SOS already exists - do NOT overwrite, return false
        return false;
      }
      rethrow;
    }
  }

  /// Get an SOS by ID.
  Future<Map<String, dynamic>?> getSosById(String id) async {
    final db = await database;
    final result = await db.query('sos', where: 'id = ?', whereArgs: [id]);
    return result.isEmpty ? null : result.first;
  }

  /// Get all SOS messages with a specific status.
  Future<List<Map<String, dynamic>>> getSosByStatus(String status) async {
    final db = await database;
    return await db.query(
      'sos',
      where: 'status = ?',
      whereArgs: [status],
      orderBy: 'created_at ASC',
    );
  }

  /// Get all pending SOS messages.
  Future<List<Map<String, dynamic>>> getPendingSos() async {
    return await getSosByStatus(SosStatus.pending);
  }

  /// Get all SOS messages regardless of status.
  Future<List<Map<String, dynamic>>> getAllSos() async {
    final db = await database;
    return await db.query('sos', orderBy: 'created_at ASC');
  }

  /// Update SOS status.
  Future<int> updateSosStatus(String id, String status) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    return await db.update(
      'sos',
      {'status': status, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Delete an SOS by ID.
  Future<int> deleteSos(String id) async {
    final db = await database;
    return await db.delete('sos', where: 'id = ?', whereArgs: [id]);
  }

  /// Count SOS messages by status.
  Future<int> countSosByStatus(String status) async {
    final db = await database;
    final result = await db.query(
      'sos',
      columns: ['COUNT(*) as count'],
      where: 'status = ?',
      whereArgs: [status],
    );
    return result.first['count'] as int;
  }

  // ==================== Duplicate Prevention (seen_ids) ====================

  /// Check if an SOS ID has been processed.
  Future<bool> isSosIdSeen(String sosId) async {
    final db = await database;
    final result = await db.query(
      'seen_ids',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );
    return result.isNotEmpty;
  }

  /// Mark an SOS ID as processed.
  Future<int> markSosIdAsProcessed(String sosId) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    // Idempotent: marking an already-seen ID keeps the first timestamp.
    return await db.insert('seen_ids', {
      'sos_id': sosId,
      'processed_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// Remove a processed SOS ID.
  Future<int> removeProcessedId(String sosId) async {
    final db = await database;
    return await db.delete('seen_ids', where: 'sos_id = ?', whereArgs: [sosId]);
  }

  /// Get all processed SOS IDs.
  /// Returns a list of SOS IDs that have been marked as processed.
  Future<List<String>> getProcessedSosIds() async {
    final db = await database;
    final dbRecords = await db.query('seen_ids', orderBy: 'processed_at ASC');
    return dbRecords.map((record) => record['sos_id'] as String).toList();
  }

  // ==================== Delivery Tracking ====================

  /// Insert a delivery record.
  ///
  /// There is one record per (SOS, recipient): if it already exists, its ID is
  /// returned and the record is left unchanged.
  Future<int> insertDelivery({
    required String sosId,
    required String recipientNodeId,
    required String status,
  }) async {
    final db = await database;
    return await db.transaction((txn) async {
      final existing = await txn.query(
        'deliveries',
        columns: ['id'],
        where: 'sos_id = ? AND recipient_node_id = ?',
        whereArgs: [sosId, recipientNodeId],
      );
      if (existing.isNotEmpty) return existing.first['id'] as int;
      return await txn.insert('deliveries', {
        'sos_id': sosId,
        'recipient_node_id': recipientNodeId,
        'status': status,
        'attempts': 0,
        'last_attempt_at': null,
        'error': null,
      });
    });
  }

  /// Update a delivery record.
  Future<int> updateDelivery({
    required int id,
    String? status,
    int? attempts,
    String? lastAttemptAt,
    String? error,
  }) async {
    final db = await database;
    final updates = <String, dynamic>{};

    if (status != null) updates['status'] = status;
    if (attempts != null) updates['attempts'] = attempts;
    if (lastAttemptAt != null) updates['last_attempt_at'] = lastAttemptAt;
    if (error != null) updates['error'] = error;

    if (updates.isEmpty) return 0;

    return await db.update(
      'deliveries',
      updates,
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Get deliveries by status.
  Future<List<Map<String, dynamic>>> getDeliveriesByStatus(
    String status,
  ) async {
    final db = await database;
    return await db.query(
      'deliveries',
      where: 'status = ?',
      whereArgs: [status],
      orderBy: 'last_attempt_at ASC',
    );
  }

  /// Get pending deliveries.
  Future<List<Map<String, dynamic>>> getPendingDeliveries() async {
    return await getDeliveriesByStatus(DeliveryStatus.pending);
  }

  /// Get a delivery record by ID.
  Future<Map<String, dynamic>?> getDeliveryById(int deliveryId) async {
    final db = await database;
    final result = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );
    return result.isEmpty ? null : result.first;
  }

  Future<List<Map<String, dynamic>>> getFailedDeliveries() async {
    return await getDeliveriesByStatus(DeliveryStatus.failed);
  }

  /// Increment delivery attempt count.
  Future<int> incrementDeliveryAttempts(int deliveryId) async {
    final db = await database;

    // Get current delivery record
    final delivery = await db.query(
      'deliveries',
      where: 'id = ?',
      whereArgs: [deliveryId],
    );

    if (delivery.isEmpty) return 0;

    final currentAttempts = delivery.first['attempts'] as int;
    final newAttempts = currentAttempts + 1;
    final now = DateTime.now().toUtc().toIso8601String();

    return await db.update(
      'deliveries',
      {'attempts': newAttempts, 'last_attempt_at': now},
      where: 'id = ?',
      whereArgs: [deliveryId],
    );
  }

  /// Delete a delivery record.
  Future<int> deleteDelivery(int id) async {
    final db = await database;
    return await db.delete('deliveries', where: 'id = ?', whereArgs: [id]);
  }

  /// Count pending deliveries for an SOS.
  Future<int> countPendingDeliveries(String sosId) async {
    final db = await database;
    final result = await db.query(
      'deliveries',
      columns: ['COUNT(*) as count'],
      where: 'sos_id = ? AND status = ?',
      whereArgs: [sosId, DeliveryStatus.pending],
    );
    return result.first['count'] as int;
  }

  // ==================== Transaction Operations ====================

  /// Save an SOS record in a transaction.
  Future<void> saveSosInTransaction(String id, String payload) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    await db.transaction((txn) async {
      // Insert SOS
      await txn.insert('sos', {
        'id': id,
        'payload': payload,
        'status': SosStatus.pending,
        'created_at': now,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.fail);
    });
  }

  /// Mark SOS as forwarded and create delivery records in a transaction.
  Future<void> forwardSosInTransaction(
    String sosId,
    List<String> recipientNodeIds,
  ) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    await db.transaction((txn) async {
      // Update SOS status
      await txn.update(
        'sos',
        {'status': SosStatus.forwarded, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [sosId],
      );

      // Insert delivery records
      for (final nodeId in recipientNodeIds) {
        await txn.insert('deliveries', {
          'sos_id': sosId,
          'recipient_node_id': nodeId,
          'status': DeliveryStatus.pending,
          'attempts': 0,
          'last_attempt_at': null,
          'error': null,
          'next_retry_at': null,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
  }

  /// Update the next_retry_at timestamp for a delivery.
  ///
  /// Accepts a nullable timestamp. NULL means no retry time has been scheduled.
  Future<int> updateDeliveryNextRetryAt(
    int deliveryId,
    String? nextRetryAt,
  ) async {
    final db = await database;

    final updates = <String, dynamic>{};
    if (nextRetryAt != null) {
      updates['next_retry_at'] = nextRetryAt;
    } else {
      updates['next_retry_at'] = null;
    }

    return await db.update(
      'deliveries',
      updates,
      where: 'id = ?',
      whereArgs: [deliveryId],
    );
  }

  /// Get deliveries that are eligible for retry at the specified time.
  ///
  /// Eligibility rules:
  /// - Pending deliveries with NULL retry time are immediately eligible.
  /// - Failed deliveries are eligible only if their retry time is non-null and <= now.
  /// - Failed deliveries with NULL retry time are not eligible.
  /// - Future-scheduled deliveries are not eligible.
  /// - Successful deliveries are never eligible.
  Future<List<Map<String, dynamic>>> getRetryableDeliveries(
    DateTime now,
  ) async {
    final db = await database;
    final nowStr = now.toUtc().toIso8601String();

    // Get pending deliveries with NULL retry time (immediately eligible)
    final pending = await db.query(
      'deliveries',
      where: 'status = ? AND next_retry_at IS NULL',
      whereArgs: [DeliveryStatus.pending],
      orderBy: 'last_attempt_at ASC',
    );

    // Get failed deliveries with past or present retry time (not future)
    final failed = await db.query(
      'deliveries',
      where: 'status = ? AND next_retry_at IS NOT NULL AND next_retry_at <= ?',
      whereArgs: [DeliveryStatus.failed, nowStr],
      orderBy: 'last_attempt_at ASC',
    );

    // Combine results (pending first, then failed)
    return [...pending, ...failed];
  }

  /// Get the earliest scheduled retry timestamp for failed deliveries.
  ///
  /// Returns null if no future retry is scheduled.
  /// Only considers failed deliveries with non-null next_retry_at.
  ///
  /// [now] is optional and used for testing. When null, uses current time.
  Future<DateTime?> getNextRetryAt({DateTime? now}) async {
    final db = await database;
    final nowTime = now ?? DateTime.now().toUtc();
    final nowStr = nowTime.toIso8601String();

    final result = await db.rawQuery(
      'SELECT MIN(next_retry_at) as min_time FROM deliveries '
      'WHERE next_retry_at IS NOT NULL AND status = ? AND next_retry_at > ?',
      [DeliveryStatus.failed, nowStr],
    );

    if (result.isEmpty || result.first['min_time'] == null) {
      return null;
    }

    return DateTime.parse(result.first['min_time'] as String);
  }

  // ==================== Expiry ====================

  /// Expires and cleans up old SOS records. Ages are measured from when this
  /// phone first stored the SOS (`sos.created_at`), not from the SOS's own
  /// `createdAt`, since other phones' clocks cannot be trusted.
  ///
  /// - Older than [maxAge]: status becomes `expired`, and its pending or failed
  ///   deliveries become failed with no retry, so it is no longer forwarded.
  /// - Expired and older than [retention]: deleted (deliveries and backend
  ///   uploads cascade), and its ID is kept in `seen_ids` so a later copy of the
  ///   same SOS is still recognised.
  ///
  /// Corrupt records are never deleted here.
  Future<({int expired, int deleted})> expireSos({
    required Duration maxAge,
    required Duration retention,
    DateTime? now,
  }) async {
    if (retention < maxAge) {
      throw ArgumentError('retention must not be shorter than maxAge');
    }
    final nowTime = (now ?? DateTime.now()).toUtc();
    final expireBefore = nowTime.subtract(maxAge).toIso8601String();
    final deleteBefore = nowTime.subtract(retention).toIso8601String();
    final nowStr = nowTime.toIso8601String();
    final db = await database;

    return await db.transaction((txn) async {
      final expired = await txn.rawUpdate(
        'UPDATE sos SET status = ?, updated_at = ? '
        'WHERE created_at < ? AND status NOT IN (?, ?)',
        [
          SosStatus.expired,
          nowStr,
          expireBefore,
          SosStatus.expired,
          SosStatus.corrupt,
        ],
      );
      await txn.rawUpdate(
        'UPDATE deliveries SET status = ?, error = ?, next_retry_at = NULL '
        'WHERE status IN (?, ?) '
        'AND sos_id IN (SELECT id FROM sos WHERE status = ?)',
        [
          DeliveryStatus.failed,
          'SOS expired',
          DeliveryStatus.pending,
          DeliveryStatus.failed,
          SosStatus.expired,
        ],
      );
      await txn.rawInsert(
        'INSERT OR IGNORE INTO seen_ids (sos_id, processed_at) '
        'SELECT id, ? FROM sos WHERE status = ? AND created_at < ?',
        [nowStr, SosStatus.expired, deleteBefore],
      );
      final deleted = await txn.rawDelete(
        'DELETE FROM sos WHERE status = ? AND created_at < ?',
        [SosStatus.expired, deleteBefore],
      );
      return (expired: expired, deleted: deleted);
    });
  }

  /// Create or update a backend upload record.
  Future<int> upsertBackendUploadRecord({
    required String sosId,
    required String status,
    String? backendIncidentId,
    int attempts = 0,
    String? lastAttemptAt,
    String? nextRetryAt,
    String? lastError,
  }) async {
    final db = await database;

    // First check if record exists
    final existing = await db.query(
      'backend_uploads',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );

    if (existing.isEmpty) {
      // Insert new record
      return await db.insert('backend_uploads', {
        'sos_id': sosId,
        'status': status,
        'backend_incident_id': backendIncidentId,
        'attempts': attempts,
        'last_attempt_at': lastAttemptAt,
        'next_retry_at': nextRetryAt,
        'last_error': lastError,
      });
    } else {
      // Update existing record
      final updates = <String, dynamic>{'status': status};

      if (backendIncidentId != null) {
        updates['backend_incident_id'] = backendIncidentId;
      }
      updates['attempts'] = attempts;
      if (lastAttemptAt != null) {
        updates['last_attempt_at'] = lastAttemptAt;
      }
      if (nextRetryAt != null) {
        updates['next_retry_at'] = nextRetryAt;
      }
      if (lastError != null) {
        updates['last_error'] = lastError;
      }

      return await db.update(
        'backend_uploads',
        updates,
        where: 'sos_id = ?',
        whereArgs: [sosId],
      );
    }
  }

  /// Get a backend upload record by SOS ID.
  Future<Map<String, dynamic>?> getBackendUploadBySosId(String sosId) async {
    final db = await database;
    final result = await db.query(
      'backend_uploads',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );

    return result.isEmpty ? null : result.first;
  }

  /// Update the status of a backend upload record.
  Future<int> updateBackendUploadStatus(
    String sosId,
    String status, {
    String? backendIncidentId,
    int? attempts,
    String? lastAttemptAt,
    String? nextRetryAt,
    String? lastError,
  }) async {
    final db = await database;

    final updates = <String, dynamic>{'status': status};

    if (backendIncidentId != null) {
      updates['backend_incident_id'] = backendIncidentId;
    }
    if (attempts != null) {
      updates['attempts'] = attempts;
    }
    if (lastAttemptAt != null) {
      updates['last_attempt_at'] = lastAttemptAt;
    }
    if (nextRetryAt != null) {
      updates['next_retry_at'] = nextRetryAt;
    }
    if (lastError != null) {
      updates['last_error'] = lastError;
    }

    return await db.update(
      'backend_uploads',
      updates,
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );
  }

  /// Get the next scheduled retry time for any pending upload.
  Future<DateTime?> getNextBackendUploadRetryAt({DateTime? now}) async {
    final db = await database;
    final nowTime = now ?? DateTime.now().toUtc();
    final nowStr = nowTime.toIso8601String();

    final result = await db.rawQuery(
      'SELECT MIN(next_retry_at) as min_time FROM backend_uploads '
      'WHERE next_retry_at IS NOT NULL AND status IN (?, ?) AND next_retry_at > ?',
      [BackendUploadStatus.pending, BackendUploadStatus.failed, nowStr],
    );

    if (result.isEmpty || result.first['min_time'] == null) {
      return null;
    }

    return DateTime.parse(result.first['min_time'] as String);
  }

  /// Get all backend upload records (for debugging).
  Future<List<Map<String, dynamic>>> getAllBackendUploads() async {
    final db = await database;
    return await db.query('backend_uploads');
  }

  /// Get backend upload records that are eligible for retry at the specified time.
  Future<List<Map<String, dynamic>>> getRetryableBackendUploads(
    DateTime now,
  ) async {
    final db = await database;
    final nowStr = now.toUtc().toIso8601String();

    // Get pending uploads (immediately eligible)
    final pending = await db.query(
      'backend_uploads',
      where: 'status = ? AND next_retry_at IS NULL',
      whereArgs: [BackendUploadStatus.pending],
    );

    // Get failed uploads with past or present retry time (not future)
    final failed = await db.query(
      'backend_uploads',
      where: 'status = ? AND next_retry_at IS NOT NULL AND next_retry_at <= ?',
      whereArgs: [BackendUploadStatus.failed, nowStr],
    );

    // Get uploading uploads (recoverable after timeout)
    final uploading = await db.query(
      'backend_uploads',
      where: 'status = ?',
      whereArgs: [BackendUploadStatus.uploading],
    );

    // Combine results
    return [...pending, ...failed, ...uploading];
  }

  /// Mark a backend upload as failed with retry scheduling.
  /// Returns the number of records updated.
  Future<int> markBackendUploadFailedWithRetry(
    String sosId,
    String error,
    int attemptCount,
    DateTime nextRetryAt,
  ) async {
    final db = await database;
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
      'next_retry_at': nextRetryAt.toUtc().toIso8601String(),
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
}
