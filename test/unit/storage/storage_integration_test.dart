import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_delivery_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Regression tests for the Member 1 + Member 4 integration (M4-3, M4-6..9)
/// and for storage behaviour Member 3's relay depends on.

const origin = '3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12';

SosMessage member1Sos(String id, {double? lat, double? lng}) => SosMessage(
  id: id,
  originDeviceId: origin,
  createdAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
  category: 'Medical',
  description: 'Collapsed near the gate',
  peopleAffected: 2,
  latitude: lat,
  longitude: lng,
  route: const [origin],
);

late Directory tempDir;
String tempDbPath(String name) => p.join(tempDir.path, name);

Future<Set<String>> columns(Database db, String table) async =>
    (await db.rawQuery('PRAGMA table_info($table)'))
        .map((r) => r['name'] as String)
        .toSet();

Future<Set<String>> indexes(Database db, String table) async =>
    (await db.rawQuery('PRAGMA index_list($table)'))
        .map((r) => r['name'] as String)
        .toSet();

/// The schema Member 4 shipped as version 1 (commit cab42b8).
Future<void> createVersion1Database(String path) async {
  final db = await databaseFactoryFfi.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async {
        await db.execute('''
          CREATE TABLE sos(id TEXT PRIMARY KEY, payload TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            created_at TEXT NOT NULL, updated_at TEXT NOT NULL)''');
        await db.execute('CREATE INDEX idx_sos_status ON sos(status)');
        await db.execute('CREATE INDEX idx_sos_created_at ON sos(created_at)');
        await db.execute('''
          CREATE TABLE seen_ids(sos_id TEXT PRIMARY KEY,
            processed_at TEXT NOT NULL)''');
        await db.execute(
          'CREATE INDEX idx_seen_ids_sos_id ON seen_ids(sos_id)',
        );
        await db.execute('''
          CREATE TABLE deliveries(id INTEGER PRIMARY KEY AUTOINCREMENT,
            sos_id TEXT NOT NULL, recipient_node_id TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            attempts INTEGER NOT NULL DEFAULT 0,
            last_attempt_at TEXT, error TEXT,
            FOREIGN KEY(sos_id) REFERENCES sos(id) ON DELETE CASCADE)''');
        await db.execute(
          'CREATE INDEX idx_deliveries_sos_id ON deliveries(sos_id)',
        );
        await db.execute(
          'CREATE INDEX idx_deliveries_status ON deliveries(status)',
        );
      },
    ),
  );
  const now = '2026-01-02T03:04:05.000Z';
  await db.insert('sos', {
    'id': 'old-sos',
    'payload': member1Sos('old-sos').encode(),
    'status': 'pending',
    'created_at': now,
    'updated_at': now,
  });
  // Duplicates the old schema allowed: the successful one must survive.
  for (final status in ['pending', 'success', 'failed']) {
    await db.insert('deliveries', {
      'sos_id': 'old-sos',
      'recipient_node_id': 'peer-1',
      'status': status,
    });
  }
  await db.insert('deliveries', {
    'sos_id': 'old-sos',
    'recipient_node_id': 'peer-2',
    'status': 'pending',
  });
  await db.insert('seen_ids', {'sos_id': 'old-sos', 'processed_at': now});
  await db.close();
}

void main() {
  late DatabaseService databaseService;
  late SosRepository repository;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = Directory.systemTemp.createTempSync('herp_storage_test_');
  });

  tearDownAll(() async {
    await DatabaseService.instance.resetInstance();
    tempDir.deleteSync(recursive: true);
  });

  setUp(() async {
    databaseService = DatabaseService.instance;
    await databaseService.resetInstance();
    databaseService.setTestDatabasePath(inMemoryDatabasePath);
    await databaseService.resetDatabase();
    repository = SosRepository.instance;
  });

  group('schema (M4-3)', () {
    test('fresh install is version 6 with the expected tables', () async {
      final db = await databaseService.database;
      expect(await db.getVersion(), 6);
      expect(await columns(db, 'sos'), {
        'id',
        'payload',
        'status',
        'created_at',
        'updated_at',
      });
      expect(
        await columns(db, 'deliveries'),
        containsAll(['sos_id', 'recipient_node_id', 'next_retry_at']),
      );
      expect(
        await columns(db, 'backend_uploads'),
        containsAll(['sos_id', 'status', 'backend_incident_id']),
      );
      expect(
        await indexes(db, 'deliveries'),
        contains('idx_deliveries_sos_recipient'),
      );
    });

    test(
      'upgrade from version 1 keeps data and matches the fresh schema',
      () async {
        final path = tempDbPath('upgrade_v1.db');
        await createVersion1Database(path);

        final upgraded = DatabaseService.withPath(path);
        final db = await upgraded.database;
        expect(await db.getVersion(), 6);

        final fresh = await databaseService.database;
        for (final table in [
          'sos',
          'seen_ids',
          'deliveries',
          'backend_uploads',
          'partial_transfers',
          'partial_frames',
        ]) {
          expect(
            await columns(db, table),
            containsAll(await columns(fresh, table)),
            reason: 'upgraded $table must have every column of a fresh one',
          );
          expect(
            await indexes(db, table),
            containsAll(await indexes(fresh, table)),
            reason: 'upgraded $table must have every index of a fresh one',
          );
        }

        // Data survived, byte for byte.
        final row = await upgraded.getSosById('old-sos');
        expect(row!['payload'], member1Sos('old-sos').encode());
        expect(await upgraded.isSosIdSeen('old-sos'), isTrue);
        expect(
          (await upgraded.getBackendUploadBySosId('old-sos'))!['status'],
          BackendUploadStatus.pending,
        );

        // Duplicates collapsed: one record per recipient, success kept.
        final deliveries = await db.query(
          'deliveries',
          orderBy: 'recipient_node_id',
        );
        expect(
          deliveries.map((d) => '${d['recipient_node_id']}:${d['status']}'),
          ['peer-1:success', 'peer-2:pending'],
        );
        await upgraded.closeDatabase();
      },
    );
  });

  group('restart', () {
    test(
      'Member 1 SOS survives a restart byte for byte; duplicate refused',
      () async {
        databaseService.setTestDatabasePath(tempDbPath('restart.db'));
        await databaseService.resetDatabase();
        final sos = member1Sos('restart-1');
        final relayed = member1Sos(
          'restart-2',
          lat: 18.5,
          lng: 73.8,
        ).forwardedBy('relay-b');

        expect(await repository.saveSosIfNotExists(sos), isTrue);
        expect(await repository.saveSosIfNotExists(relayed), isTrue);
        await databaseService.closeDatabase(); // app killed

        final back = await repository.getSosById('restart-1');
        expect(back!.encode(), sos.encode());
        expect(back.hasLocation, isFalse);
        final backRelayed = await repository.getSosById('restart-2');
        expect(backRelayed!.route, [origin, 'relay-b']);
        expect(backRelayed.hopCount, 1);
        expect(await repository.saveSosIfNotExists(sos), isFalse);
        await databaseService.resetDatabase();
      },
    );
  });

  group('duplicate deliveries (M4-6)', () {
    setUp(() => repository.saveSosIfNotExists(member1Sos('d')));

    test('insertDelivery is idempotent per (SOS, recipient)', () async {
      final first = await databaseService.insertDelivery(
        sosId: 'd',
        recipientNodeId: 'peer-1',
        status: DeliveryStatus.pending,
      );
      await databaseService.updateDelivery(
        id: first,
        status: DeliveryStatus.success,
      );
      final second = await databaseService.insertDelivery(
        sosId: 'd',
        recipientNodeId: 'peer-1',
        status: DeliveryStatus.pending,
      );
      expect(second, first);
      final rows = await (await databaseService.database).query('deliveries');
      expect(rows, hasLength(1));
      expect(rows.single['status'], DeliveryStatus.success);
    });

    test('forwardSosInTransaction twice leaves one record per peer', () async {
      await databaseService.forwardSosInTransaction('d', ['peer-1', 'peer-2']);
      await databaseService.forwardSosInTransaction('d', ['peer-1']);
      expect(await databaseService.getPendingDeliveries(), hasLength(2));
    });

    test('the database itself rejects a duplicate pair', () async {
      final db = await databaseService.database;
      await db.insert('deliveries', {'sos_id': 'd', 'recipient_node_id': 'x'});
      expect(
        () =>
            db.insert('deliveries', {'sos_id': 'd', 'recipient_node_id': 'x'}),
        throwsA(isA<DatabaseException>()),
      );
    });

    test('queueSosForDelivery does not duplicate an existing pair', () async {
      await databaseService.forwardSosInTransaction('d', ['peer-1']);
      await SosDeliveryService.instance.queueSosForDelivery(member1Sos('d'), [
        'peer-1',
        'peer-2',
      ]);
      expect(await databaseService.getPendingDeliveries(), hasLength(2));
    });
  });

  group('corrupt rows (M4-7)', () {
    setUp(() async {
      await repository.saveSosIfNotExists(member1Sos('good'));
      await databaseService.insertSos('bad', '{"id":"bad"}', SosStatus.pending);
      await databaseService.insertSos('junk', 'not json', SosStatus.pending);
    });

    test('lists skip corrupt rows and quarantine them', () async {
      final pending = await repository.getPendingSos();
      expect(pending.map((s) => s.id), ['good']);
      expect(
        (await databaseService.getSosById('bad'))!['status'],
        SosStatus.corrupt,
      );
      expect(
        (await databaseService.getSosById('junk'))!['status'],
        SosStatus.corrupt,
      );
      // Kept for inspection, not deleted.
      expect(await databaseService.getSosById('bad'), isNotNull);
    });

    test('getSosById returns null for a corrupt row', () async {
      expect(await repository.getSosById('bad'), isNull);
      expect(await repository.getSosById('good'), isNotNull);
    });

    test('corrupt rows are not offered for upload', () async {
      await repository.getAllSos(); // quarantines
      final upload = await repository.getPendingUploadSos();
      expect(upload.map((s) => s.id), ['good']);
    });
  });

  group('seen IDs (M4-8)', () {
    test(
      'marking the same ID twice is idempotent and keeps the first time',
      () async {
        await repository.markSosIdAsProcessed('s');
        final first = await (await databaseService.database).query('seen_ids');
        await repository.markSosIdAsProcessed('s');
        final after = await (await databaseService.database).query('seen_ids');
        expect(after, hasLength(1));
        expect(after.single['processed_at'], first.single['processed_at']);
      },
    );
  });

  group('expiry (M4-9)', () {
    final now = DateTime.utc(2026, 12, 8, 12);

    Future<void> storeAt(
      String id,
      DateTime storedAt, {
      String? payload,
    }) async {
      await databaseService.insertSos(
        id,
        payload ?? member1Sos(id).encode(),
        SosStatus.pending,
      );
      final at = storedAt.toIso8601String();
      await (await databaseService.database).update(
        'sos',
        {'created_at': at, 'updated_at': at},
        where: 'id = ?',
        whereArgs: [id],
      );
    }

    test(
      'expires old SOS, stops their deliveries, deletes very old ones',
      () async {
        await storeAt('fresh', now.subtract(const Duration(hours: 1)));
        await storeAt('stale', now.subtract(const Duration(days: 2)));
        await storeAt('ancient', now.subtract(const Duration(days: 30)));
        await storeAt(
          'corrupt',
          now.subtract(const Duration(days: 30)),
          payload: 'x',
        );
        await databaseService.updateSosStatus('corrupt', SosStatus.corrupt);
        await databaseService.forwardSosInTransaction('stale', ['peer-1']);
        await databaseService.forwardSosInTransaction('fresh', ['peer-1']);

        final result = await databaseService.expireSos(
          maxAge: const Duration(hours: 24),
          retention: const Duration(days: 7),
          now: now,
        );

        expect(result.expired, 2); // stale, ancient
        expect(result.deleted, 1); // ancient
        expect(
          (await databaseService.getSosById('fresh'))!['status'],
          SosStatus.forwarded,
        );
        expect(
          (await databaseService.getSosById('stale'))!['status'],
          SosStatus.expired,
        );
        expect(await databaseService.getSosById('ancient'), isNull);
        expect(await databaseService.getSosById('corrupt'), isNotNull);

        // A deleted SOS is still recognised if a copy arrives later.
        expect(await databaseService.isSosIdSeen('ancient'), isTrue);

        // Expired SOS are no longer offered for delivery or forwarding.
        final retryable = await databaseService.getRetryableDeliveries(
          now.add(const Duration(days: 1)),
        );
        expect(retryable.map((d) => d['sos_id']), ['fresh']);
        expect(
          (await repository.getPendingSos()).map((s) => s.id),
          isNot(contains('stale')),
        );
      },
    );

    test('running expiry twice changes nothing more', () async {
      await storeAt('stale', now.subtract(const Duration(days: 2)));
      const maxAge = Duration(hours: 24);
      const retention = Duration(days: 7);
      await databaseService.expireSos(
        maxAge: maxAge,
        retention: retention,
        now: now,
      );
      final again = await databaseService.expireSos(
        maxAge: maxAge,
        retention: retention,
        now: now,
      );
      expect(again.expired, 0);
      expect(again.deleted, 0);
    });

    test('retention shorter than maxAge is refused', () {
      expect(
        () => databaseService.expireSos(
          maxAge: const Duration(days: 2),
          retention: const Duration(days: 1),
        ),
        throwsArgumentError,
      );
    });
  });
}
