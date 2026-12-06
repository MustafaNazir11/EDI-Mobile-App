import 'dart:async';

import 'package:sqflite/sqflite.dart';

import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Service for queueing SOS messages for delivery and tracking delivery state.
///
/// This service provides the persistent queue for outgoing SOS messages.
/// It does not perform actual sending - that responsibility belongs to
/// implementations of [SosSender].
class SosDeliveryService {
  SosDeliveryService._privateConstructor();

  static final SosDeliveryService instance = SosDeliveryService._privateConstructor();

  final SosRepository _repository = SosRepository.instance;
  final DatabaseService _database = DatabaseService.instance;

  /// Queue an SOS message for delivery to the specified recipients.
  ///
  /// This method:
  /// 1. Validates that recipients list is not empty
  /// 2. Saves the SOS message with its original payload (if not already saved)
  /// 3. Creates one pending delivery record per unique recipient
  /// 4. Uses a transaction to ensure atomicity
  ///
  /// Returns the list of delivery IDs created for this SOS.
  /// Returns null if queuing failed due to duplicate SOS ID.
  Future<List<int>?> queueSosForDelivery(
    SosMessage sos,
    List<String> recipientNodeIds,
  ) async {
    // Validate that recipient list is not empty
    if (recipientNodeIds.isEmpty) {
      return null;
    }

    // Remove duplicate recipients to create only one delivery per unique recipient
    final uniqueRecipients = recipientNodeIds.toSet().toList();

    // Check if SOS already exists in database
    final existingSos = await _repository.getSosById(sos.id);
    final shouldInsertSos = existingSos == null;

    final now = DateTime.now().toUtc().toIso8601String();

    return await _database.database.then((db) async {
      return await db.transaction((txn) async {
        final deliveryIds = <int>[];

        // Insert SOS only if it doesn't exist yet
        // Use 'pending' status to indicate queued but not yet sent
        if (shouldInsertSos) {
          final payload = sos.encode();
          try {
            await txn.insert(
              'sos',
              {
                'id': sos.id,
                'payload': payload,
                'status': SosStatus.pending,
                'created_at': now,
                'updated_at': now,
              },
              conflictAlgorithm: ConflictAlgorithm.fail,
            );
          } on DatabaseException catch (e) {
            // SOS already exists in another transaction - roll back
            if (e.toString().contains('UNIQUE')) {
              return null;
            }
            rethrow;
          }
        }

        // Create delivery records for each unique recipient
        for (final recipientId in uniqueRecipients) {
          // Check if delivery record already exists for this SOS+recipient pair
          final existingDelivery = await txn.query(
            'deliveries',
            where: 'sos_id = ? AND recipient_node_id = ?',
            whereArgs: [sos.id, recipientId],
          );

          if (existingDelivery.isEmpty) {
            final deliveryId = await txn.insert(
              'deliveries',
              {
                'sos_id': sos.id,
                'recipient_node_id': recipientId,
                'status': DeliveryStatus.pending,
                'attempts': 0,
                'last_attempt_at': null,
                'error': null,
              },
            );
            deliveryIds.add(deliveryId);
          }
        }

        // If we created no new delivery records and didn't insert the SOS,
        // it means everything already exists - return null
        if (!shouldInsertSos && deliveryIds.isEmpty) {
          return null;
        }

        return deliveryIds;
      });
    });
  }

  /// Get all pending deliveries that need to be attempted.
  ///
  /// These are deliveries with status 'pending' that haven't been sent yet.
  Future<List<Map<String, dynamic>>> getPendingDeliveries() async {
    return await _database.getPendingDeliveries();
  }

  /// Get all failed deliveries that can be retried.
  Future<List<Map<String, dynamic>>> getFailedDeliveries() async {
    return await _database.getFailedDeliveries();
  }

  /// Mark a delivery as successfully sent.
  Future<void> markDeliverySuccess(int deliveryId) async {
    await _database.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.success,
    );
  }

  /// Mark a delivery as failed with the given error.
  Future<void> markDeliveryFailure(int deliveryId, String error) async {
    await _database.updateDelivery(
      id: deliveryId,
      status: DeliveryStatus.failed,
      lastAttemptAt: DateTime.now().toUtc().toIso8601String(),
      error: error,
    );
  }

  /// Increment the attempt count for a delivery and record the attempt time.
  Future<int> incrementDeliveryAttempts(int deliveryId) async {
    return await _database.incrementDeliveryAttempts(deliveryId);
  }

  /// Check if a delivery to a specific recipient has already succeeded.
  ///
  /// Returns true if there's a successful delivery record for this SOS+recipient pair.
  Future<bool> hasSucceededDelivery(String sosId, String recipientNodeId) async {
    final db = await _database.database;
    final result = await db.query(
      'deliveries',
      where: 'sos_id = ? AND recipient_node_id = ? AND status = ?',
      whereArgs: [sosId, recipientNodeId, DeliveryStatus.success],
    );
    return result.isNotEmpty;
  }

  /// Count pending deliveries for a specific SOS.
  Future<int> countPendingDeliveries(String sosId) async {
    return await _database.countPendingDeliveries(sosId);
  }

  /// Delete a delivery record.
  Future<int> deleteDelivery(int deliveryId) async {
    return await _database.deleteDelivery(deliveryId);
  }
}
