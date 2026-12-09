import 'dart:async';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_constants.dart';
import 'package:herp_mobile/core/device/device_identity.dart';

/// The 16 bytes advertised for [nodeId], a lowercase hyphenated UUID.
Uint8List nodeIdToBytes(String nodeId) {
  if (!isUuid(nodeId)) {
    throw ArgumentError.value(nodeId, 'nodeId', 'is not a lowercase UUID');
  }
  final hex = nodeId.replaceAll('-', '');
  return Uint8List.fromList([
    for (var i = 0; i < 32; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

/// The node ID in advertised [bytes], or null unless they are exactly 16.
String? nodeIdFromBytes(List<int> bytes) {
  if (bytes.length != 16) return null;
  final hex = bytes
      .map((b) => (b & 0xFF).toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// One scan result, independent of the BLE plugin.
class BleAdvertisement {
  const BleAdvertisement({
    required this.remoteId,
    required this.serviceUuids,
    required this.manufacturerData,
    this.rssi = 0,
    this.connectable = true,
    this.seenAt,
  });

  /// The Bluetooth address to connect to.
  final String remoteId;
  final List<String> serviceUuids;
  final Map<int, List<int>> manufacturerData;
  final int rssi;
  final bool connectable;

  /// When this advertisement was received; null means just now. A scan
  /// result list can repeat old entries, so this, not the time it is
  /// observed, says whether the peer is still around.
  final DateTime? seenAt;

  /// The advertised HERP node ID, or null when this is not a connectable HERP
  /// peer. Untrusted: anyone can advertise any ID. It is used only to choose
  /// whom to connect to, never to authorise anything.
  String? get herpNodeId {
    if (!connectable) return null;
    final isHerp = serviceUuids.any(
      (uuid) => uuid.toLowerCase() == BleConstants.herpServiceUuid,
    );
    if (!isHerp) return null;
    final data = manufacturerData[BleConstants.nodeIdManufacturerId];
    return data == null ? null : nodeIdFromBytes(data);
  }
}

class BlePeer {
  const BlePeer({
    required this.nodeId,
    required this.remoteId,
    required this.rssi,
    required this.lastSeen,
  });

  final String nodeId;
  final String remoteId;
  final int rssi;
  final DateTime lastSeen;
}

/// HERP peers currently in range, keyed by node ID.
///
/// Repeated scan results for a peer only refresh it; [onPeerAppeared] fires
/// when a peer is first seen or returns after going stale. A peer is as
/// fresh as its newest advertisement and its address is taken from that
/// one, since Android rotates addresses: older results, such as the ones a
/// scan keeps repeating for departed devices or old addresses, change
/// nothing.
class BlePeerDirectory {
  BlePeerDirectory({
    required this.ownNodeId,
    this.staleAfter = const Duration(seconds: 30),
    this.maxPeers = 64,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final String ownNodeId;
  final Duration staleAfter;

  /// Bound on memory; the least recently seen peer is dropped beyond it.
  final int maxPeers;
  final DateTime Function() _now;

  // Insertion order is least recently seen first.
  final Map<String, BlePeer> _peers = {};
  final StreamController<BlePeer> _appeared = StreamController.broadcast();
  final StreamController<void> _changed = StreamController.broadcast();

  Stream<BlePeer> get onPeerAppeared => _appeared.stream;

  /// Fires whenever [peers] may have changed: a peer stored or refreshed
  /// from a newer advertisement, or forgotten by [prune] or [maxPeers].
  Stream<void> get onChanged => _changed.stream;

  void _notifyChanged() {
    if (!_changed.isClosed) _changed.add(null);
  }

  bool _isStale(BlePeer peer, DateTime now) =>
      now.difference(peer.lastSeen) > staleAfter;

  /// Records [ad]. Returns the peer, or null for anything that is not a
  /// current HERP node (unrelated devices, malformed data, this phone itself,
  /// an advertisement already too old to count).
  BlePeer? observe(BleAdvertisement ad) {
    final nodeId = ad.herpNodeId;
    if (nodeId == null || nodeId == ownNodeId) return null;
    final now = _now();
    final seenAt = ad.seenAt ?? now;
    final previous = _peers[nodeId];
    if (previous != null && seenAt.isBefore(previous.lastSeen)) {
      return _isStale(previous, now) ? null : previous;
    }
    if (now.difference(seenAt) > staleAfter) return null;
    _peers.remove(nodeId);
    final peer = BlePeer(
      nodeId: nodeId,
      remoteId: ad.remoteId,
      rssi: ad.rssi,
      lastSeen: seenAt,
    );
    _peers[nodeId] = peer;
    if (_peers.length > maxPeers) _peers.remove(_peers.keys.first);
    if ((previous == null || _isStale(previous, now)) && !_appeared.isClosed) {
      _appeared.add(peer);
    }
    _notifyChanged();
    return peer;
  }

  /// The peer if it was seen recently, otherwise null.
  BlePeer? peer(String nodeId) {
    final peer = _peers[nodeId];
    return peer == null || _isStale(peer, _now()) ? null : peer;
  }

  List<BlePeer> get peers {
    final now = _now();
    return [
      for (final p in _peers.values)
        if (!_isStale(p, now)) p,
    ];
  }

  /// Forgets stale peers. Returns how many.
  int prune() {
    final now = _now();
    final before = _peers.length;
    _peers.removeWhere((_, p) => _isStale(p, now));
    final removed = before - _peers.length;
    if (removed > 0) _notifyChanged();
    return removed;
  }

  Future<void> dispose() async {
    await _appeared.close();
    await _changed.close();
  }
}
