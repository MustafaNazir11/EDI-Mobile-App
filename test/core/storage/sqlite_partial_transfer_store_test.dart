import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/core/storage/sqlite_partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'partial_transfer_store_contract.dart';

late Directory tempDir;
var _files = 0;
final _open = <DatabaseService>[];

String newPath() => p.join(tempDir.path, 'store_${_files++}.db');

/// Opens [path]; closed again after the test.
DatabaseService openAt(String path) {
  final service = DatabaseService.withPath(path);
  _open.add(service);
  return service;
}

final t0 = DateTime.utc(2026, 12, 8, 12);

OutgoingTransfer transfer({
  int id = 100,
  String sosId = 'sos-1',
  int length = 50,
  int frameSize = 10,
  int fill = 1,
}) => OutgoingTransfer(
  transferId: id,
  messageId: sosId,
  message: Uint8List.fromList(List.filled(length, fill)),
  framePayloadSize: frameSize,
);

SosMessage sos(String id, {List<String> route = const ['node-a']}) =>
    SosMessage(id: id, originDeviceId: 'node-a', createdAt: t0, route: route);

/// Every transfer's received_count equals its stored frame count, and no
/// frame lacks its transfer.
Future<void> expectConsistent(Database db) async {
  final mismatched = await db.rawQuery('''
    SELECT t.transfer_id FROM partial_transfers t
    WHERE t.received_count !=
      (SELECT COUNT(*) FROM partial_frames f WHERE f.transfer_id = t.transfer_id)
  ''');
  expect(mismatched, isEmpty, reason: 'received_count drifted');
  final orphans = await db.rawQuery('''
    SELECT 1 FROM partial_frames f WHERE NOT EXISTS
      (SELECT 1 FROM partial_transfers t WHERE t.transfer_id = f.transfer_id)
  ''');
  expect(orphans, isEmpty, reason: 'orphan frames');
}

/// A real SQLite failure: aborts any statement of [event] on [table].
Future<void> failOn(Database db, String event, String table) => db.execute(
  'CREATE TEMP TRIGGER fail_${event}_$table BEFORE $event ON $table '
  "BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
);

Future<void> stopFailing(Database db, String event, String table) =>
    db.execute('DROP TRIGGER fail_${event}_$table');

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDir = Directory.systemTemp.createTempSync('herp_partial_store_');
  });

  tearDown(() async {
    for (final service in _open) {
      await service.closeDatabase();
    }
    _open.clear();
  });

  tearDownAll(() => tempDir.deleteSync(recursive: true));

  runPartialTransferStoreContract('SqlitePartialTransferStore', ({
    PartialTransferLimits limits = const PartialTransferLimits(),
    Iterable<String> seenSosIds = const [],
  }) async {
    final service = openAt(newPath());
    for (final id in seenSosIds) {
      await service.markSosIdAsProcessed(id);
    }
    return SqlitePartialTransferStore(database: service, limits: limits);
  });

  group('SqlitePartialTransferStore', () {
    late DatabaseService service;
    late SqlitePartialTransferStore store;
    late Database db;

    setUp(() async {
      service = openAt(newPath());
      store = SqlitePartialTransferStore(database: service);
      db = await service.database;
    });

    test('received_count always equals the stored frames', () async {
      final t = transfer();
      await store.begin(t.start, t0);
      for (final f in [...t.frames, t.frames[1], t.frames[3]]) {
        await store.addFrame(f, t0);
        await expectConsistent(db);
      }
      final row = (await db.query('partial_transfers')).single;
      expect(row['received_count'], 5);
    });

    test('a conflicting frame never overwrites the stored bytes', () async {
      final t = transfer();
      await store.begin(t.start, t0);
      await store.addFrame(t.frames[2], t0);
      final conflicting = transfer(fill: 9).frames[2];
      expect(await store.addFrame(conflicting, t0), FrameStoreResult.invalid);
      final stored = (await db.query('partial_frames')).single;
      expect(stored['payload'], t.frames[2].payload);
    });

    test('failure after the frame insert rolls the insert back', () async {
      final t = transfer();
      await store.begin(t.start, t0);
      await failOn(db, 'UPDATE', 'partial_transfers');
      await expectLater(store.addFrame(t.frames[0], t0), throwsA(anything));
      await stopFailing(db, 'UPDATE', 'partial_transfers');
      expect(await db.query('partial_frames'), isEmpty);
      await expectConsistent(db);
      expect(await store.addFrame(t.frames[0], t0), FrameStoreResult.stored);
    });

    test('failure on the frame insert changes nothing', () async {
      final t = transfer();
      await store.begin(t.start, t0);
      await failOn(db, 'INSERT', 'partial_frames');
      await expectLater(store.addFrame(t.frames[0], t0), throwsA(anything));
      await stopFailing(db, 'INSERT', 'partial_frames');
      expect((await store.load(100))!.receivedCount, 0);
    });

    test('failed SOS insert keeps the partial transfer for retry', () async {
      final t = transfer();
      await store.begin(t.start, t0);
      await store.addFrame(t.frames[0], t0);
      await failOn(db, 'INSERT', 'sos');
      await expectLater(store.complete(sos('sos-1')), throwsA(anything));
      await stopFailing(db, 'INSERT', 'sos');
      expect((await store.load(100))!.receivedCount, 1);
      expect(await store.isSosKnown('sos-1'), isFalse);
      expect(await store.complete(sos('sos-1')), isTrue);
    });

    test('failed partial cleanup rolls back the SOS insert', () async {
      await store.begin(transfer().start, t0);
      await failOn(db, 'DELETE', 'partial_transfers');
      await expectLater(store.complete(sos('sos-1')), throwsA(anything));
      await stopFailing(db, 'DELETE', 'partial_transfers');
      expect(await db.query('sos'), isEmpty, reason: 'insert rolled back');
      expect(await store.load(100), isNotNull);
    });

    test('complete stores the SOS the same way as SosRepository', () async {
      final message = sos('sos-1');
      expect(await store.complete(message), isTrue);
      final row = (await service.getSosById('sos-1'))!;
      expect(row['payload'], message.encode());
      expect(row['status'], SosStatus.pending);
    });

    test('an SOS already stored is not overwritten', () async {
      final first = sos('sos-1', route: const ['node-a', 'node-x']);
      await service.insertSosIfNotExists(first.id, first.encode());
      await store.begin(transfer().start, t0);
      expect(await store.complete(sos('sos-1')), isFalse);
      expect((await service.getSosById('sos-1'))!['payload'], first.encode());
      expect(await store.load(100), isNull, reason: 'partials still cleaned');
    });

    test('an SOS in seen_ids is not inserted; seen_ids is untouched', () async {
      await service.markSosIdAsProcessed('sos-1');
      final seenBefore = await db.query('seen_ids');
      expect(await store.complete(sos('sos-1')), isFalse);
      expect(await db.query('sos'), isEmpty);
      expect(await db.query('seen_ids'), seenBefore);
    });

    test('data survives a new store and a new database connection', () async {
      final path = newPath();
      final first = openAt(path);
      final a = SqlitePartialTransferStore(database: first);
      final t = transfer();
      await a.begin(t.start, t0);
      await a.addFrame(t.frames[0], t0);
      await a.addFrame(t.frames[3], t0);
      await first.closeDatabase(); // app killed

      final b = SqlitePartialTransferStore(database: openAt(path));
      expect(await b.begin(t.start, t0), BeginResult.resumed);
      final loaded = (await b.load(100))!;
      expect(loaded.missingIndices, [1, 2, 4]);
      for (final i in [1, 2, 4]) {
        loaded.add(t.frames[i]);
      }
      expect(loaded.assemble(), List.filled(50, 1));
    });

    test('purge removes partial data only, never SOS or seen IDs', () async {
      await service.insertSosIfNotExists('kept', sos('kept').encode());
      await service.markSosIdAsProcessed('seen');
      final t = transfer();
      await store.begin(t.start, t0);
      await store.addFrame(t.frames[0], t0);
      expect(await store.purge(t0.add(const Duration(minutes: 31))), 1);
      expect(await db.query('partial_frames'), isEmpty);
      expect(await store.isSosKnown('kept'), isTrue);
      expect(await store.isSosKnown('seen'), isTrue);
    });

    test('begin also purges expired transfers', () async {
      await store.begin(transfer(id: 1).start, t0);
      await store.begin(
        transfer(id: 2, sosId: 'sos-2').start,
        t0.add(const Duration(minutes: 31)),
      );
      expect(await store.load(1), isNull);
      expect(await store.load(2), isNotNull);
    });

    test(
      'eviction removes only its victim; other transfers keep every frame',
      () async {
        store = SqlitePartialTransferStore(
          database: service,
          limits: const PartialTransferLimits(maxTransfers: 3),
        );
        final ts = [for (var i = 1; i <= 3; i++) transfer(id: i, fill: i)];
        for (final t in ts) {
          await store.begin(t.start, t0);
          for (final f in t.frames.take(3)) {
            await store.addFrame(
              f,
              t0.add(Duration(seconds: t.start.transferId)),
            );
          }
        }
        final later = t0.add(const Duration(minutes: 1));
        expect(
          await store.begin(transfer(id: 4).start, later),
          BeginResult.created,
        );
        expect(await store.load(1), isNull, reason: 'oldest idle one');
        for (final id in [2, 3]) {
          final kept = (await store.load(id))!;
          expect(kept.receivedCount, 3);
          expect(kept.missingIndices, [3, 4]);
        }
        await expectConsistent(db);
      },
    );

    test('full deletes nothing', () async {
      store = SqlitePartialTransferStore(
        database: service,
        limits: const PartialTransferLimits(maxTransfers: 2),
      );
      await store.begin(transfer(id: 1).start, t0);
      await store.begin(transfer(id: 2).start, t0);
      expect(await store.begin(transfer(id: 3).start, t0), BeginResult.full);
      expect(await db.query('partial_transfers'), hasLength(2));
    });

    test('64 KiB is reserved capacity: 16 x 4096-byte transfers fill it with '
        'no frames stored, and one more byte is refused', () async {
      store = SqlitePartialTransferStore(
        database: service,
        limits: const PartialTransferLimits(maxTransfers: 100),
      );
      for (var i = 1; i <= 16; i++) {
        final t = transfer(id: i, length: 4096, frameSize: 180);
        expect(await store.begin(t.start, t0), BeginResult.created);
      }
      expect(await db.query('partial_frames'), isEmpty);
      expect(
        await store.begin(transfer(id: 17, length: 1).start, t0),
        BeginResult.full,
      );
    });

    test('the 64 KiB cap evicts idle transfers to make room', () async {
      store = SqlitePartialTransferStore(
        database: service,
        maxStoredPayloadBytes: 100,
        limits: const PartialTransferLimits(maxTransfers: 100),
      );
      await store.begin(transfer(id: 1, length: 60).start, t0);
      await store.begin(transfer(id: 2, length: 30).start, t0);
      final later = t0.add(const Duration(seconds: 20));
      expect(
        await store.begin(transfer(id: 3, length: 50).start, later),
        BeginResult.created,
      );
      expect(await store.load(1), isNull);
      expect(await store.load(2), isNotNull, reason: 'one victim was enough');
    });

    test('default limits: 16 transfers', () async {
      for (var i = 1; i <= 16; i++) {
        await store.begin(transfer(id: i).start, t0);
      }
      expect(await store.begin(transfer(id: 17).start, t0), BeginResult.full);
    });

    test('an SOS over 4,096 bytes is refused', () async {
      // Built directly: OutgoingTransfer itself refuses this size.
      final big = StartFrame(
        transferId: 100,
        messageId: 'sos-1',
        totalLength: 4097,
        frameCount: 23,
        framePayloadSize: 180,
        messageCrc: 0,
      );
      await expectLater(store.begin(big, t0), throwsArgumentError);
      expect(await db.query('partial_transfers'), isEmpty);
    });

    test(
      'concurrent operations on several transfers stay consistent',
      () async {
        store = SqlitePartialTransferStore(
          database: service,
          limits: const PartialTransferLimits(maxTransfers: 3),
        );
        final ts = [for (var i = 1; i <= 3; i++) transfer(id: i, fill: i)];
        for (final t in ts) {
          await store.begin(t.start, t0);
        }
        final later = t0.add(const Duration(seconds: 30));
        // Frames for all three, plus a fourth transfer that evicts one of them,
        // all started without waiting.
        await Future.wait([
          for (var i = 0; i < 5; i++)
            for (final t in ts) store.addFrame(t.frames[i], t0),
          store.begin(transfer(id: 4, fill: 4).start, later),
          store.purge(later),
        ]);
        await expectConsistent(db);
        final survivors = await db.query('partial_transfers');
        expect(survivors, hasLength(3));
        for (final row in survivors) {
          final id = row['transfer_id'] as int;
          final loaded = (await store.load(id))!;
          if (id != 4) {
            expect(
              loaded.assemble(),
              List.filled(50, id),
              reason: 'transfer $id',
            );
          }
        }
      },
    );
  });
}
