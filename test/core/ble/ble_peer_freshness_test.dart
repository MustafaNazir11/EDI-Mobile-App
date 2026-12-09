import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_discovery_service.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';

import 'fake_gatt.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 9, 12);

  test('a scan result keeps its own receive time, not the mapping time', () {
    final ad = FbpBleScanner.toAdvertisement(scanResult(nodeB, t0));
    expect(ad.seenAt, t0);
    expect(ad.herpNodeId, nodeB);
    expect(ad.remoteId, 'AA:BB:CC:DD:EE:01');
    expect(ad.rssi, -55);
  });

  test('a departed peer repeated in every batch goes stale and is pruned', () {
    var now = t0;
    final directory = BlePeerDirectory(ownNodeId: nodeA, now: () => now);
    final changes = <void>[];
    directory.onChanged.listen(changes.add);

    // flutter_blue_plus repeats every result seen since the scan started.
    final departed = scanResult(nodeB, t0);
    for (var s = 0; s <= 40; s += 5) {
      now = t0.add(Duration(seconds: s));
      directory.observe(FbpBleScanner.toAdvertisement(departed));
    }
    expect(directory.peer(nodeB), isNull, reason: 'last heard at t0');
    expect(directory.peers, isEmpty);
    expect(directory.prune(), 1);
  });

  test('a peer still advertising stays fresh and notifies listeners', () async {
    var now = t0;
    final directory = BlePeerDirectory(ownNodeId: nodeA, now: () => now);
    var changes = 0;
    directory.onChanged.listen((_) => changes++);

    for (var s = 0; s <= 60; s += 10) {
      now = t0.add(Duration(seconds: s));
      directory.observe(FbpBleScanner.toAdvertisement(scanResult(nodeB, now)));
    }
    await pumpEventQueue();
    expect(directory.peer(nodeB)?.lastSeen, now);
    expect(changes, 7, reason: 'one per newer advertisement');

    now = now.add(const Duration(seconds: 31));
    expect(directory.prune(), 1);
    await pumpEventQueue();
    expect(changes, 8, reason: 'forgetting a peer is a change too');
    await directory.dispose();
  });
}
