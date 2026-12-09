import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tempDir;
var _files = 0;

/// A fresh database file per call, so tests never share state.
DatabaseService newDatabase() =>
    DatabaseService.withPath(p.join(tempDir.path, 'db_${_files++}.db'));

Future<Map<String, Map<String, Object?>>> columns(
  Database db,
  String table,
) async => {
  for (final c in await db.rawQuery('PRAGMA table_info($table)'))
    c['name'] as String: c,
};

Future<Set<String>> indexes(Database db, String table) async => {
  for (final i in await db.rawQuery('PRAGMA index_list($table)'))
    i['name'] as String,
};

Future<bool> tableExists(Database db, String table) async => (await db.query(
  'sqlite_master',
  where: 'type = ? AND name = ?',
  whereArgs: ['table', table],
)).isNotEmpty;

SosMessage sos(String id) => SosMessage(
  id: id,
  originDeviceId: 'node-a',
  createdAt: DateTime.utc(2026, 12, 8),
  route: const ['node-a'],
);

/// Turns a fresh v6 database into exactly the v5 schema: v6 only added the
/// two partial-transfer tables (their indexes go with them).
Future<void> downgradeSchemaToV5(Database db) async {
  await db.execute('DROP TABLE partial_frames');
  await db.execute('DROP TABLE partial_transfers');
  await db.setVersion(5);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = Directory.systemTemp.createTempSync('herp_partial_schema_');
  });

  tearDownAll(() => tempDir.deleteSync(recursive: true));

  test('fresh database is v6 with both partial-transfer tables', () async {
    final service = newDatabase();
    final db = await service.database;
    expect(await db.getVersion(), 6);

    final transfers = await columns(db, 'partial_transfers');
    expect(transfers.keys, [
      'transfer_id',
      'sos_id',
      'total_length',
      'frame_count',
      'frame_payload_size',
      'message_crc',
      'received_count',
      'created_at',
      'updated_at',
    ]);
    expect(transfers['transfer_id']!['pk'], 1);
    expect(transfers['received_count']!['dflt_value'], '0');
    expect(
      await indexes(db, 'partial_transfers'),
      containsAll([
        'idx_partial_transfers_updated',
        'idx_partial_transfers_sos',
      ]),
    );

    final frames = await columns(db, 'partial_frames');
    expect(frames.keys, ['transfer_id', 'frame_index', 'payload']);
    expect(frames['transfer_id']!['pk'], 1);
    expect(frames['frame_index']!['pk'], 2);
    final fk = (await db.rawQuery('PRAGMA foreign_key_list(partial_frames)'))
        .single;
    expect(fk['table'], 'partial_transfers');
    expect(fk['on_delete'], 'CASCADE');
    await service.closeDatabase();
  });

  test(
    'foreign keys are enforced: no orphan frames, delete cascades',
    () async {
      final service = newDatabase();
      final db = await service.database;
      expect(
        (await db.rawQuery('PRAGMA foreign_keys')).single.values.single,
        1,
      );

      await expectLater(
        db.insert('partial_frames', {
          'transfer_id': 99,
          'frame_index': 0,
          'payload': Uint8List(1),
        }),
        throwsA(isA<DatabaseException>()),
      );

      await db.insert('partial_transfers', {
        'transfer_id': 1,
        'sos_id': 's',
        'total_length': 2,
        'frame_count': 2,
        'frame_payload_size': 1,
        'message_crc': 0,
        'created_at': 't',
        'updated_at': 't',
      });
      for (var i = 0; i < 2; i++) {
        await db.insert('partial_frames', {
          'transfer_id': 1,
          'frame_index': i,
          'payload': Uint8List(1),
        });
      }
      await db.delete('partial_transfers');
      expect(await db.query('partial_frames'), isEmpty);
      await service.closeDatabase();
    },
  );

  test('v5 -> v6 keeps SOS, seen ID, delivery and upload data', () async {
    final path = p.join(tempDir.path, 'v5_upgrade.db');
    final v5 = DatabaseService.withPath(path);
    await v5.insertSosIfNotExists('sos-1', sos('sos-1').encode());
    await v5.markSosIdAsProcessed('seen-1');
    final deliveryId = await v5.insertDelivery(
      sosId: 'sos-1',
      recipientNodeId: 'peer-1',
      status: DeliveryStatus.failed,
    );
    await v5.upsertBackendUploadRecord(
      sosId: 'sos-1',
      status: BackendUploadStatus.failed,
    );
    final db5 = await v5.database;
    await downgradeSchemaToV5(db5);
    final before = {
      for (final t in ['sos', 'seen_ids', 'deliveries', 'backend_uploads'])
        t: await db5.query(t),
    };
    expect(await tableExists(db5, 'partial_transfers'), isFalse);
    await v5.closeDatabase();

    final v6 = DatabaseService.withPath(path);
    final db6 = await v6.database;
    expect(await db6.getVersion(), 6);
    expect(await tableExists(db6, 'partial_transfers'), isTrue);
    expect(await tableExists(db6, 'partial_frames'), isTrue);
    for (final entry in before.entries) {
      expect(await db6.query(entry.key), entry.value, reason: entry.key);
    }
    expect((await v6.getDeliveryById(deliveryId))!['status'], 'failed');
    expect(await v6.isSosIdSeen('seen-1'), isTrue);
    await v6.closeDatabase();
  });

  test('downgrade then re-upgrade: sqflite resets the version to 5 and keeps '
      'the tables; reopening as v6 succeeds and keeps their rows', () async {
    final path = p.join(tempDir.path, 'downgrade.db');
    final v6 = DatabaseService.withPath(path);
    final db = await v6.database;
    await db.insert('partial_transfers', {
      'transfer_id': 7,
      'sos_id': 's',
      'total_length': 1,
      'frame_count': 1,
      'frame_payload_size': 1,
      'message_crc': 0,
      'created_at': 't',
      'updated_at': 't',
    });
    await v6.closeDatabase();

    // What an older (v5) build does: same open call, no onDowngrade.
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 5, onUpgrade: (_, _, _) {}),
    );
    expect(await old.getVersion(), 5, reason: 'sqflite lowers the version');
    expect(await tableExists(old, 'partial_transfers'), isTrue);
    await old.close();

    final again = DatabaseService.withPath(path);
    final db2 = await again.database;
    expect(await db2.getVersion(), 6);
    expect(await db2.query('partial_transfers'), hasLength(1));
    await again.closeDatabase();
  });
}
