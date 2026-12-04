import 'dart:async';

import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

/// Database version for migration tracking.
const int _databaseVersion = 1;

/// Database name.
const String _databaseName = 'herp_database.db';

/// SOS message status values.
class SosStatus {
  SosStatus._();

  static const String pending = 'pending';
  static const String forwarded = 'forwarded';
  static const String uploaded = 'uploaded';
  static const String expired = 'expired';
}

/// Delivery status values.
class DeliveryStatus {
  DeliveryStatus._();

  static const String pending = 'pending';
  static const String success = 'success';
  static const String failed = 'failed';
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
    final path = _testDatabasePath ?? join(await getDatabasesPath(), _databaseName);

    return await openDatabase(
      path,
      version: _databaseVersion,
      onConfigure: _onConfigure,
      onCreate: _onCreate,
    );
  }

  /// Configure database - enable foreign keys for SQLite.
  Future<void> _onConfigure(Database db) async {
    // Enable foreign key enforcement for SQLite
    await db.execute('PRAGMA foreign_keys = ON');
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
  }

  /// Reset the database (for testing).
  Future<void> resetDatabase() async {
    final path = _testDatabasePath ?? join(await getDatabasesPath(), _databaseName);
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

  // ==================== SOS Operations ====================

  /// Insert an SOS record.
  /// Returns true if inserted, false if duplicate (sos_id already exists).
  /// Never updates existing records to preserve original SOS data.
  Future<bool> insertSos(String id, String payload, String status) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    try {
      await db.insert(
        'sos',
        {
          'id': id,
          'payload': payload,
          'status': status,
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.fail,
      );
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
  Future<bool> insertSosIfNotExists(String id, String payload) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    try {
      await db.insert(
        'sos',
        {
          'id': id,
          'payload': payload,
          'status': SosStatus.pending,
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.fail,
      );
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
    final result = await db.query(
      'sos',
      where: 'id = ?',
      whereArgs: [id],
    );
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
    return await db.query(
      'sos',
      orderBy: 'created_at ASC',
    );
  }

  /// Update SOS status.
  Future<int> updateSosStatus(String id, String status) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    return await db.update(
      'sos',
      {
        'status': status,
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Delete an SOS by ID.
  Future<int> deleteSos(String id) async {
    final db = await database;
    return await db.delete(
      'sos',
      where: 'id = ?',
      whereArgs: [id],
    );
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

    return await db.insert(
      'seen_ids',
      {
        'sos_id': sosId,
        'processed_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.fail,
    );
  }

  /// Remove a processed SOS ID.
  Future<int> removeProcessedId(String sosId) async {
    final db = await database;
    return await db.delete(
      'seen_ids',
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );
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
  Future<int> insertDelivery({
    required String sosId,
    required String recipientNodeId,
    required String status,
  }) async {
    final db = await database;
    return await db.insert(
      'deliveries',
      {
        'sos_id': sosId,
        'recipient_node_id': recipientNodeId,
        'status': status,
        'attempts': 0,
        'last_attempt_at': null,
        'error': null,
      },
    );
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
  Future<List<Map<String, dynamic>>> getDeliveriesByStatus(String status) async {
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

  /// Get failed deliveries.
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
      {
        'attempts': newAttempts,
        'last_attempt_at': now,
      },
      where: 'id = ?',
      whereArgs: [deliveryId],
    );
  }

  /// Delete a delivery record.
  Future<int> deleteDelivery(int id) async {
    final db = await database;
    return await db.delete(
      'deliveries',
      where: 'id = ?',
      whereArgs: [id],
    );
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
      await txn.insert(
        'sos',
        {
          'id': id,
          'payload': payload,
          'status': SosStatus.pending,
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.fail,
      );
    });
  }

  /// Mark SOS as forwarded and create delivery records in a transaction.
  Future<void> forwardSosInTransaction(String sosId, List<String> recipientNodeIds) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();

    await db.transaction((txn) async {
      // Update SOS status
      await txn.update(
        'sos',
        {
          'status': SosStatus.forwarded,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [sosId],
      );

      // Insert delivery records
      for (final nodeId in recipientNodeIds) {
        await txn.insert(
          'deliveries',
          {
            'sos_id': sosId,
            'recipient_node_id': nodeId,
            'status': DeliveryStatus.pending,
            'attempts': 0,
            'last_attempt_at': null,
            'error': null,
          },
        );
      }
    });
  }
}
