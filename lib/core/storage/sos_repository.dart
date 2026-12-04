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

    return SosMessage.decode(dbRecord['payload'] as String);
  }

  /// Get all SOS messages.
  /// Returns a list of decoded SosMessages ordered by creation time.
  Future<List<SosMessage>> getAllSos() async {
    final dbRecords = await _database.getAllSos();
    return dbRecords.map((record) => SosMessage.decode(record['payload'] as String)).toList();
  }

  /// Get SOS messages by status.
  /// Returns a list of decoded SosMessages with the given status.
  Future<List<SosMessage>> getSosByStatus(String status) async {
    final dbRecords = await _database.getSosByStatus(status);
    return dbRecords.map((record) => SosMessage.decode(record['payload'] as String)).toList();
  }

  /// Get all pending SOS messages.
  /// Returns a list of decoded SosMessages with 'pending' status.
  Future<List<SosMessage>> getPendingSos() async {
    final dbRecords = await _database.getPendingSos();
    return dbRecords.map((record) => SosMessage.decode(record['payload'] as String)).toList();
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
}
