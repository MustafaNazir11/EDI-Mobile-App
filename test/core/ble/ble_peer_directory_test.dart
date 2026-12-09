import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';

import 'fake_gatt.dart';

void main() {
  group('node ID bytes', () {
    test('round-trip a UUID node ID through 16 advertised bytes', () {
      final bytes = nodeIdToBytes(nodeA);
      expect(bytes, hasLength(16));
      expect(nodeIdFromBytes(bytes), nodeA);
    });

    test('refuse anything that is not a UUID', () {
      expect(() => nodeIdToBytes('node-a'), throwsArgumentError);
      expect(nodeIdFromBytes(List.filled(15, 1)), isNull);
      expect(nodeIdFromBytes(List.filled(17, 1)), isNull);
    });
  });

  group('herpNodeId', () {
    BleAdvertisement ad({
      List<String>? services,
      Map<int, List<int>>? data,
      bool connectable = true,
    }) => BleAdvertisement(
      remoteId: 'AA',
      serviceUuids: services ?? [BleConstants.herpServiceUuid],
      manufacturerData:
          data ?? {BleConstants.nodeIdManufacturerId: nodeIdToBytes(nodeA)},
      connectable: connectable,
    );

    test('reads the node ID of a HERP peer, any UUID case', () {
      expect(ad().herpNodeId, nodeA);
      expect(herpAd(nodeA).herpNodeId, nodeA);
    });

    test('ignores unrelated and malformed devices', () {
      expect(ad(services: const []).herpNodeId, isNull);
      expect(
        ad(services: ['0000180d-0000-1000-8000-00805f9b34fb']).herpNodeId,
        isNull,
      );
      expect(ad(connectable: false).herpNodeId, isNull);
      expect(ad(data: const {}).herpNodeId, isNull);
      expect(ad(data: {0x004C: nodeIdToBytes(nodeA)}).herpNodeId, isNull);
      expect(
        ad(
          data: {
            BleConstants.nodeIdManufacturerId: const [1, 2, 3],
          },
        ).herpNodeId,
        isNull,
      );
    });
  });

  group('BlePeerDirectory', () {
    late DateTime now;
    late BlePeerDirectory directory;
    late List<BlePeer> appeared;

    setUp(() {
      now = DateTime.utc(2026, 12, 8);
      directory = BlePeerDirectory(
        ownNodeId: nodeA,
        staleAfter: const Duration(seconds: 30),
        maxPeers: 3,
        now: () => now,
      );
      appeared = [];
      directory.onPeerAppeared.listen(appeared.add);
    });

    tearDown(() => directory.dispose());

    test('duplicate scan results give one peer and one appearance', () async {
      for (var i = 0; i < 5; i++) {
        directory.observe(herpAd(nodeB, rssi: -50 - i));
      }
      await pumpEventQueue();
      expect(directory.peers, hasLength(1));
      expect(directory.peer(nodeB)!.rssi, -54);
      expect(appeared, hasLength(1));
    });

    test('follows a rotated address for the same node ID', () {
      directory.observe(herpAd(nodeB, remoteId: 'old'));
      directory.observe(herpAd(nodeB, remoteId: 'new'));
      expect(directory.peer(nodeB)!.remoteId, 'new');
    });

    test('ignores itself and non-HERP devices', () {
      expect(directory.observe(herpAd(nodeA)), isNull);
      expect(
        directory.observe(
          const BleAdvertisement(
            remoteId: 'X',
            serviceUuids: [],
            manufacturerData: {},
          ),
        ),
        isNull,
      );
      expect(directory.peers, isEmpty);
    });

    test('a stale peer is not offered and reappears when seen again', () async {
      directory.observe(herpAd(nodeB));
      now = now.add(const Duration(seconds: 31));
      expect(directory.peer(nodeB), isNull);
      expect(directory.peers, isEmpty);
      directory.observe(herpAd(nodeB));
      await pumpEventQueue();
      expect(directory.peer(nodeB), isNotNull);
      expect(appeared, hasLength(2));
    });

    test('prune forgets stale peers', () {
      directory.observe(herpAd(nodeB));
      now = now.add(const Duration(seconds: 31));
      expect(directory.prune(), 1);
      expect(directory.prune(), 0);
    });

    test('an accumulated batch does not keep a departed peer alive', () {
      final t0 = now;
      directory.observe(herpAd(nodeB, seenAt: t0));
      // The scan keeps repeating B's last result long after B left.
      for (var s = 10; s <= 40; s += 10) {
        now = t0.add(Duration(seconds: s));
        directory.observe(herpAd(nodeB, seenAt: t0));
      }
      expect(directory.peer(nodeB), isNull, reason: 'stale 30 s after t0');
      expect(directory.peers, isEmpty);
      expect(directory.prune(), 1);
    });

    test('an old result never re-adds a forgotten peer', () async {
      final t0 = now;
      now = t0.add(const Duration(seconds: 31));
      expect(directory.observe(herpAd(nodeB, seenAt: t0)), isNull);
      expect(directory.peers, isEmpty);
      await pumpEventQueue();
      expect(appeared, isEmpty);
    });

    test('a peer is fresh as long as new advertisements arrive', () {
      for (var s = 0; s <= 120; s += 10) {
        final at = now.add(Duration(seconds: s));
        now = at;
        directory.observe(herpAd(nodeB, seenAt: at));
      }
      expect(directory.peer(nodeB), isNotNull);
    });

    test('address rotation follows the newest address, in any order', () {
      final t0 = now;
      final t1 = t0.add(const Duration(seconds: 5));
      now = t1;
      // The batch holds the old address (last seen t0) and the new one (t1).
      for (final batch in [
        [
          herpAd(nodeB, remoteId: 'old', seenAt: t0),
          herpAd(nodeB, remoteId: 'new', seenAt: t1),
        ],
        [
          herpAd(nodeB, remoteId: 'new', seenAt: t1),
          herpAd(nodeB, remoteId: 'old', seenAt: t0),
        ],
      ]) {
        batch.forEach(directory.observe);
        expect(directory.peer(nodeB)!.remoteId, 'new');
        expect(directory.peer(nodeB)!.lastSeen, t1);
      }
      expect(directory.peers, hasLength(1));

      // Only the old address keeps being repeated: the peer still expires.
      now = t1.add(const Duration(seconds: 31));
      directory.observe(herpAd(nodeB, remoteId: 'old', seenAt: t0));
      expect(directory.peer(nodeB), isNull);
    });

    test('a departed peer that returns appears again', () async {
      final t0 = now;
      directory.observe(herpAd(nodeB, seenAt: t0));
      now = t0.add(const Duration(seconds: 60));
      directory.observe(herpAd(nodeB, seenAt: t0)); // repeated, stale
      directory.observe(herpAd(nodeB, seenAt: now)); // back in range
      await pumpEventQueue();
      expect(directory.peer(nodeB), isNotNull);
      expect(appeared, hasLength(2));
    });

    test('memory is bounded: the least recently seen peer goes', () {
      final ids = [
        for (var i = 1; i <= 4; i++)
          '$i$i$i$i$i$i$i$i-0000-4000-8000-00000000000$i',
      ];
      for (final id in ids) {
        directory.observe(herpAd(id));
      }
      expect(directory.peers.map((p) => p.nodeId), ids.sublist(1));
    });
  });
}
