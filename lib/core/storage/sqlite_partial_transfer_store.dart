import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:sqflite/sqflite.dart';

/// [PartialTransferStore] on the app's SQLite database (schema v6 tables
/// `partial_transfers` and `partial_frames`), so incomplete transfers survive
/// app restarts.
///
/// Every operation that writes runs in one transaction and uses only that
/// transaction's executor; it returns only after the commit, and changes
/// nothing when it throws. sqflite's single connection runs transactions one
/// at a time, so purge and eviction never interleave with a frame write.
class SqlitePartialTransferStore implements PartialTransferStore {
  SqlitePartialTransferStore({
    DatabaseService? database,
    this.limits = const PartialTransferLimits(),
    this.maxMessageBytes = 4096,
    this.maxStoredPayloadBytes = 64 * 1024,
  }) : _database = database ?? DatabaseService.instance;

  final DatabaseService _database;
  final PartialTransferLimits limits;

  /// Largest SOS accepted. The receiver rejects larger START frames first
  /// (CANCEL(tooLarge)); [begin] throws [ArgumentError] as a backstop.
  final int maxMessageBytes;

  /// Payload capacity reserved for partial transfers, counted as the sum of
  /// their full `total_length` when admitted. Every stored frame has its exact
  /// expected length, so stored payload never exceeds this. It bounds frame
  /// payload only, not the size of the database file.
  final int maxStoredPayloadBytes;

  static const _transfers = 'partial_transfers';
  static const _frames = 'partial_frames';

  static String _ts(DateTime time) => time.toUtc().toIso8601String();

  Future<Database> get _db => _database.database;

  @override
  Future<bool> isSosKnown(String sosId) async => _isKnown(await _db, sosId);

  static Future<bool> _isKnown(DatabaseExecutor db, String sosId) async {
    final seen = await db.query(
      'seen_ids',
      columns: ['sos_id'],
      where: 'sos_id = ?',
      whereArgs: [sosId],
    );
    if (seen.isNotEmpty) return true;
    final stored = await db.query(
      'sos',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [sosId],
    );
    return stored.isNotEmpty;
  }

  @override
  Future<BeginResult> begin(StartFrame start, DateTime now) async {
    if (start.totalLength > maxMessageBytes) {
      throw ArgumentError(
        'SOS of ${start.totalLength} bytes exceeds $maxMessageBytes.',
      );
    }
    final id = start.transferId;
    final db = await _db;
    return db.transaction((txn) async {
      await _purge(txn, now);
      final rows = await txn.query(
        _transfers,
        where: 'transfer_id = ?',
        whereArgs: [id],
      );
      if (rows.isNotEmpty) {
        final row = rows.first;
        if (row['sos_id'] != start.messageId ||
            row['total_length'] != start.totalLength ||
            row['message_crc'] != start.messageCrc) {
          return BeginResult.collision;
        }
        if (row['frame_payload_size'] == start.framePayloadSize) {
          await txn.update(
            _transfers,
            {'updated_at': _ts(now)},
            where: 'transfer_id = ?',
            whereArgs: [id],
          );
          return BeginResult.resumed;
        }
        // Same message, new frame size: old frames cascade away.
        await txn.delete(_transfers, where: 'transfer_id = ?', whereArgs: [id]);
        await _insertTransfer(txn, start, now);
        return BeginResult.reset;
      }

      final totals = (await txn.rawQuery(
        'SELECT COUNT(*) AS n, COALESCE(SUM(total_length), 0) AS bytes '
        'FROM $_transfers',
      )).first;
      var count = totals['n'] as int;
      var bytes = totals['bytes'] as int;
      bool fits() =>
          count < limits.maxTransfers &&
          bytes + start.totalLength <= maxStoredPayloadBytes;

      if (!fits()) {
        // Choose victims first; delete nothing unless the new transfer fits.
        final candidates = await txn.query(
          _transfers,
          columns: ['transfer_id', 'total_length'],
          where: 'updated_at < ?',
          whereArgs: [_ts(now.subtract(limits.activeProtection))],
          orderBy: 'updated_at ASC',
        );
        final victims = <int>[];
        for (final c in candidates) {
          if (fits()) break;
          victims.add(c['transfer_id'] as int);
          count--;
          bytes -= c['total_length'] as int;
        }
        if (!fits()) return BeginResult.full;
        for (final victim in victims) {
          await txn.delete(
            _transfers,
            where: 'transfer_id = ?',
            whereArgs: [victim],
          );
        }
      }
      await _insertTransfer(txn, start, now);
      return BeginResult.created;
    });
  }

  static Future<void> _insertTransfer(
    DatabaseExecutor txn,
    StartFrame start,
    DateTime now,
  ) => txn.insert(_transfers, {
    'transfer_id': start.transferId,
    'sos_id': start.messageId,
    'total_length': start.totalLength,
    'frame_count': start.frameCount,
    'frame_payload_size': start.framePayloadSize,
    'message_crc': start.messageCrc,
    'received_count': 0,
    'created_at': _ts(now),
    'updated_at': _ts(now),
  });

  @override
  Future<FrameStoreResult> addFrame(DataFrame frame, DateTime now) async {
    final id = frame.transferId;
    final db = await _db;
    return db.transaction((txn) async {
      final rows = await txn.query(
        _transfers,
        where: 'transfer_id = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty) return FrameStoreResult.unknownTransfer;
      final start = _startOf(rows.first);
      final expectedLength = frame.index == start.frameCount - 1
          ? start.totalLength - start.framePayloadSize * (start.frameCount - 1)
          : start.framePayloadSize;
      if (frame.index >= start.frameCount ||
          frame.payload.length != expectedLength) {
        return FrameStoreResult.invalid;
      }

      final existing = await txn.query(
        _frames,
        columns: ['payload'],
        where: 'transfer_id = ? AND frame_index = ?',
        whereArgs: [id, frame.index],
      );
      if (existing.isNotEmpty) {
        final stored = existing.first['payload'] as Uint8List;
        for (var i = 0; i < stored.length; i++) {
          if (stored[i] != frame.payload[i]) return FrameStoreResult.invalid;
        }
        return FrameStoreResult.duplicate;
      }
      await txn.insert(_frames, {
        'transfer_id': id,
        'frame_index': frame.index,
        'payload': Uint8List.fromList(frame.payload),
      });
      await txn.rawUpdate(
        'UPDATE $_transfers SET received_count = received_count + 1, '
        'updated_at = ? WHERE transfer_id = ?',
        [_ts(now), id],
      );
      return FrameStoreResult.stored;
    });
  }

  static StartFrame _startOf(Map<String, Object?> row) => StartFrame(
    transferId: row['transfer_id'] as int,
    messageId: row['sos_id'] as String,
    totalLength: row['total_length'] as int,
    frameCount: row['frame_count'] as int,
    framePayloadSize: row['frame_payload_size'] as int,
    messageCrc: row['message_crc'] as int,
  );

  @override
  Future<IncomingTransfer?> load(int transferId) async {
    final db = await _db;
    // A transaction gives one consistent view of the row and its frames.
    return db.transaction((txn) async {
      final rows = await txn.query(
        _transfers,
        where: 'transfer_id = ?',
        whereArgs: [transferId],
      );
      if (rows.isEmpty) return null;
      final start = _startOf(rows.first);
      // Limits were enforced when the transfer was accepted.
      final incoming = IncomingTransfer(
        start,
        config: TransferConfig(
          maxMessageBytes: start.totalLength,
          maxFrameCount: start.frameCount,
        ),
      );
      final frames = await txn.query(
        _frames,
        where: 'transfer_id = ?',
        whereArgs: [transferId],
      );
      for (final f in frames) {
        incoming.add(
          DataFrame(
            transferId: transferId,
            index: f['frame_index'] as int,
            payload: f['payload'] as Uint8List,
          ),
        );
      }
      return incoming;
    });
  }

  @override
  Future<void> discard(int transferId) async {
    final db = await _db;
    await db.transaction(
      (txn) => txn.delete(
        _transfers,
        where: 'transfer_id = ?',
        whereArgs: [transferId],
      ),
    );
  }

  @override
  Future<void> discardSos(String sosId) async {
    final db = await _db;
    await db.transaction(
      (txn) => txn.delete(_transfers, where: 'sos_id = ?', whereArgs: [sosId]),
    );
  }

  @override
  Future<bool> complete(SosMessage sos) async {
    final db = await _db;
    return db.transaction((txn) async {
      final known = await _isKnown(txn, sos.id);
      final inserted =
          !known &&
          await _database.insertSosIfNotExists(
            sos.id,
            sos.encode(),
            executor: txn,
          );
      await txn.delete(_transfers, where: 'sos_id = ?', whereArgs: [sos.id]);
      return inserted;
    });
  }

  @override
  Future<int> purge(DateTime now) async {
    final db = await _db;
    return db.transaction((txn) => _purge(txn, now));
  }

  /// Touches only the partial-transfer tables; never `sos` or `seen_ids`.
  Future<int> _purge(DatabaseExecutor txn, DateTime now) => txn.delete(
    _transfers,
    where: 'updated_at < ?',
    whereArgs: [_ts(now.subtract(limits.idleExpiry))],
  );
}
