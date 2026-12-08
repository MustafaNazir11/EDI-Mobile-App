import 'dart:async';

import 'package:sqflite/sqflite.dart';

import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Service for queueing SOS messages for delivery and tracking delivery state.
///
/// This service provides the persistent queue for outgoing SOS messages.
/// It does not perform actual sending - that responsibility belongs to
/// implementations of [SosPeerTransport].
class SosDeliveryService {
  SosDeliveryService._privateConstructor();

  static final SosDeliveryService instance = SosDeliveryService._privateConstructor();

  final SosRepository _repository = SosRepository.instance;
  final DatabaseService _database = DatabaseService.instance;

  // In-memory guard to prevent concurrent attempts on the same delivery
  final Set<int> _processingDeliveries = {};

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

  /// Calculate the next retry delay using exponential backoff.
  ///
  /// Base delay: 5 seconds.
  /// Multiplier: 2.
  /// Maximum delay: 1 hour (3600 seconds).
  ///
  /// Formula: min(5 * 2^(attemptCount - 1), 3600)
  static const Duration _retryBaseDelay = Duration(seconds: 5);
  static const Duration _maxRetryDelay = Duration(hours: 1);

  static Duration _calculateNextRetryDelay(int attemptCount) {
    // Base delay: 5 seconds
    // Formula: min(5 * 2^(attemptCount - 1), 3600)

    // Cap attemptCount to prevent overflow (2^30 is about 1 billion)
    // With base of 5 seconds, 2^28 would exceed 3600 seconds
    // We'll cap at 31 to be safe (results in 5 * 2^30 = ~5 billion seconds, way over 3600)
    if (attemptCount > 31) {
      return _maxRetryDelay;
    }

    // Calculate delay: 5 * 2^(attemptCount - 1)
    final delaySeconds = _retryBaseDelay.inSeconds * (1 << (attemptCount - 1));
    final delay = Duration(seconds: delaySeconds);

    // Cap at maximum delay
    return delay > _maxRetryDelay ? _maxRetryDelay : delay;
  }

  /// Attempt to deliver a delivery record.
  ///
  /// Handles success, failure, exceptions, and retry scheduling.
  /// Uses exponential backoff for failed deliveries.
  ///
  /// Parameters:
  /// - deliveryId: The ID of the delivery to attempt.
  /// - sender: The SosPeerTransport implementation to use.
  /// - now: Optional DateTime for testing. Uses current time if not provided.
  Future<void> attemptDelivery(
    int deliveryId,
    SosPeerTransport sender, [
    DateTime? now,
  ]) async {
    // Check if delivery is already being processed (in-memory guard)
    if (_processingDeliveries.contains(deliveryId)) {
      return;
    }

    // Acquire guard for this delivery
    _processingDeliveries.add(deliveryId);

    try {
      // Get the delivery record
      final delivery = await _database.getDeliveryById(deliveryId);

      // If delivery doesn't exist, nothing to do
      if (delivery == null) {
        return;
      }

      // If delivery is already successful, don't attempt again
      if (delivery['status'] == DeliveryStatus.success) {
        return;
      }

      // Determine effective UTC timestamp for this attempt
      final nowTime = (now ?? DateTime.now().toUtc()).toUtc();

      final nextRetryAt = delivery['next_retry_at'] as String?;
      if (nextRetryAt != null) {
        final scheduledTime = DateTime.parse(nextRetryAt);
        if (scheduledTime.isAfter(nowTime)) {
          // Not time for retry yet
          return;
        }
      }

      // Get the SOS message
      final sos = await _repository.getSosById(delivery['sos_id'] as String);

      // If SOS is missing, mark as failed with error but don't delete delivery
      if (sos == null) {
        // Mark as failed without scheduling a retry
        // The delivery remains in the database but won't be retried
        await _markDeliveryFailed(
          deliveryId,
          'SOS message not found in database',
          now: nowTime,
        );
        return;
      }

      // Get the recipient ID
      final recipientId = delivery['recipient_node_id'] as String;

      // Attempt to send
      SendResult result;
      try {
        result = await sender.sendSos(sos, recipientId);
      } catch (e) {
        // Sender threw an exception - treat as failure
        result = SendResult(success: false, error: e.toString());
      }

      // Update delivery based on result
      final currentAttempts = delivery['attempts'] as int;
      final newAttempts = currentAttempts + 1;
      final nowStr = nowTime.toIso8601String();

      // Use a transaction to ensure atomic update
      final db = await _database.database;
      await db.transaction((txn) async {
        // Re-read delivery to get latest state
        final updatedDelivery = await txn.query(
          'deliveries',
          where: 'id = ?',
          whereArgs: [deliveryId],
        );

        // If delivery doesn't exist or is already successful, skip
        if (updatedDelivery.isEmpty ||
            updatedDelivery.first['status'] == DeliveryStatus.success) {
          return;
        }

        // Re-check retry eligibility in transaction
        final currentNextRetryAt = updatedDelivery.first['next_retry_at'] as String?;
        if (currentNextRetryAt != null) {
          final scheduledTime = DateTime.parse(currentNextRetryAt);
          if (scheduledTime.isAfter(nowTime)) {
            // Not time for retry yet
            return;
          }
        }

        // Increment attempts
        await txn.update(
          'deliveries',
          {
            'attempts': newAttempts,
            'last_attempt_at': nowStr,
          },
          where: 'id = ?',
          whereArgs: [deliveryId],
        );

        // Update status and retry info
        if (result.success) {
          // Success: mark as success, clear retry info
          await txn.update(
            'deliveries',
            {
              'status': DeliveryStatus.success,
              'next_retry_at': null,
              'error': null,
            },
            where: 'id = ?',
            whereArgs: [deliveryId],
          );
        } else {
          // Failure: mark as failed, schedule next retry
          final delay = _calculateNextRetryDelay(newAttempts);
          final nextRetryTime = nowTime.add(delay);

          await txn.update(
            'deliveries',
            {
              'status': DeliveryStatus.failed,
              'error': result.error ?? 'Unknown error',
              'next_retry_at': nextRetryTime.toIso8601String(),
            },
            where: 'id = ?',
            whereArgs: [deliveryId],
          );
        }
      });
    } finally {
      // Always release the guard, even on exceptions
      _processingDeliveries.remove(deliveryId);
    }
  }

  /// Helper to mark delivery as failed (for cases where we can't use the full attemptDelivery flow).
  Future<void> _markDeliveryFailed(
    int deliveryId,
    String error, {
    DateTime? now,
  }) async {
    final nowStr = (now ?? DateTime.now().toUtc()).toIso8601String();

    final db = await _database.database;
    await db.update(
      'deliveries',
      {
        'status': DeliveryStatus.failed,
        'last_attempt_at': nowStr,
        'error': error,
      },
      where: 'id = ?',
      whereArgs: [deliveryId],
    );
  }
}
