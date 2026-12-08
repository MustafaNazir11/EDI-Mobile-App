import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

typedef StoreFactory = Future<PartialTransferStore> Function({
  PartialTransferLimits limits,
  Iterable<String> seenSosIds,
});

/// Behaviour every [PartialTransferStore] must have. Phase 2b runs the same
/// contract against the SQLite store.
void runPartialTransferStoreContract(String name, StoreFactory create) {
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

  SosMessage sos(String id) =>
      SosMessage(id: id, originDeviceId: 'node-a', createdAt: t0);

  group('$name (PartialTransferStore contract)', () {
    test('begin creates, then resumes the same transfer', () async {
      final store = await create();
      final t = transfer();
      expect(await store.begin(t.start, t0), BeginResult.created);
      expect(await store.addFrame(t.frames[0], t0), FrameStoreResult.stored);
      expect(await store.begin(t.start, t0), BeginResult.resumed);
      expect((await store.load(100))!.receivedCount, 1);
    });

    test('same message with another frame size resets the frames', () async {
      final store = await create();
      final a = transfer();
      await store.begin(a.start, t0);
      await store.addFrame(a.frames[0], t0);
      final b = transfer(frameSize: 25);
      expect(await store.begin(b.start, t0), BeginResult.reset);
      final loaded = (await store.load(100))!;
      expect(loaded.receivedCount, 0);
      expect(loaded.start.framePayloadSize, 25);
    });

    test('a different message under the same ID is a collision', () async {
      final store = await create();
      final a = transfer();
      await store.begin(a.start, t0);
      await store.addFrame(a.frames[0], t0);
      final other = transfer(sosId: 'sos-2');
      expect(await store.begin(other.start, t0), BeginResult.collision);
      final kept = (await store.load(100))!;
      expect(kept.start.messageId, 'sos-1');
      expect(kept.receivedCount, 1);
    });

    test('frames: stored, duplicate, conflicting, out of range, '
        'wrong length, unknown transfer', () async {
      final store = await create();
      final t = transfer();
      await store.begin(t.start, t0);
      expect(await store.addFrame(t.frames[2], t0), FrameStoreResult.stored);
      expect(await store.addFrame(t.frames[2], t0), FrameStoreResult.duplicate);
      final conflicting = transfer(fill: 9).frames[2];
      expect(await store.addFrame(conflicting, t0), FrameStoreResult.invalid);
      expect(
        await store.addFrame(
          DataFrame(transferId: 100, index: 5, payload: Uint8List(10)),
          t0,
        ),
        FrameStoreResult.invalid,
      );
      expect(
        await store.addFrame(
          DataFrame(transferId: 100, index: 1, payload: Uint8List(9)),
          t0,
        ),
        FrameStoreResult.invalid,
      );
      expect(
        await store.addFrame(transfer(id: 7).frames[0], t0),
        FrameStoreResult.unknownTransfer,
      );
      expect((await store.load(100))!.missingIndices, [0, 1, 3, 4]);
    });

    test('load returns an independent copy, or null', () async {
      final store = await create();
      final t = transfer();
      await store.begin(t.start, t0);
      await store.addFrame(t.frames[0], t0);
      final first = (await store.load(100))!;
      for (final f in t.frames.skip(1)) {
        first.add(f);
      }
      expect((await store.load(100))!.receivedCount, 1);
      expect(await store.load(999), isNull);
    });

    test('full store evicts the oldest transfer outside protection', () async {
      final store = await create(
        limits: const PartialTransferLimits(maxTransfers: 2),
      );
      await store.begin(transfer(id: 1).start, t0);
      await store.begin(
        transfer(id: 2).start,
        t0.add(const Duration(seconds: 5)),
      );
      final later = t0.add(const Duration(seconds: 30));
      expect(
        await store.begin(transfer(id: 3).start, later),
        BeginResult.created,
      );
      expect(await store.load(1), isNull);
      expect(await store.load(2), isNotNull);
    });

    test(
      'never evicts a transfer updated within the protection window',
      () async {
        final store = await create(
          limits: const PartialTransferLimits(maxTransfers: 2),
        );
        final one = transfer(id: 1);
        await store.begin(one.start, t0);
        await store.begin(transfer(id: 2).start, t0);
        // A frame keeps transfer 1 active; transfer 2 is idle.
        final now = t0.add(const Duration(seconds: 20));
        await store.addFrame(
          one.frames[0],
          now.subtract(const Duration(seconds: 1)),
        );
        expect(
          await store.begin(transfer(id: 3).start, now),
          BeginResult.created,
        );
        expect(await store.load(1), isNotNull);
        expect(await store.load(2), isNull);
        expect(
          await store.begin(transfer(id: 4).start, now),
          BeginResult.full,
          reason: 'transfers 1 and 3 are both protected',
        );
      },
    );

    test(
      'complete stores once and removes every partial of that SOS',
      () async {
        final store = await create();
        await store.begin(transfer(id: 1).start, t0);
        await store.begin(transfer(id: 2, frameSize: 25).start, t0);
        await store.begin(transfer(id: 3, sosId: 'sos-2').start, t0);
        expect(await store.isSosKnown('sos-1'), isFalse);
        expect(await store.complete(sos('sos-1')), isTrue);
        expect(await store.isSosKnown('sos-1'), isTrue);
        expect(await store.load(1), isNull);
        expect(await store.load(2), isNull);
        expect(await store.load(3), isNotNull);
        expect(await store.complete(sos('sos-1')), isFalse);
      },
    );

    test('a seen (expired) SOS is known and never stored again', () async {
      final store = await create(seenSosIds: ['sos-1']);
      expect(await store.isSosKnown('sos-1'), isTrue);
      expect(await store.complete(sos('sos-1')), isFalse);
    });

    test('discard and discardSos remove partials', () async {
      final store = await create();
      await store.begin(transfer(id: 1).start, t0);
      await store.begin(transfer(id: 2, sosId: 'sos-2').start, t0);
      await store.discard(1);
      await store.discardSos('sos-2');
      expect(await store.load(1), isNull);
      expect(await store.load(2), isNull);
    });

    test('purge removes only transfers idle past the expiry', () async {
      final store = await create();
      await store.begin(transfer(id: 1).start, t0);
      await store.begin(
        transfer(id: 2).start,
        t0.add(const Duration(minutes: 20)),
      );
      expect(await store.purge(t0.add(const Duration(minutes: 31))), 1);
      expect(await store.load(1), isNull);
      expect(await store.load(2), isNotNull);
    });
  });
}
