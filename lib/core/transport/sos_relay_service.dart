import 'dart:async';
import 'dart:developer';

import 'package:herp_mobile/core/ble/ble_transport_service.dart';
import 'package:herp_mobile/core/device/device_identity.dart';
import 'package:herp_mobile/core/storage/database_service.dart';
import 'package:herp_mobile/core/storage/sos_delivery_service.dart';
import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/transport/ble_sos_peer_transport.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Store-and-forward relay: every stored SOS is queued for every nearby HERP
/// peer that has not handled it yet, and the queue is sent over BLE.
///
/// The queue is `SosDeliveryService` (persistent, one delivery per SOS and
/// peer, retry with backoff). This class only decides whom to queue for and
/// when to attempt: right after an SOS is created or received, and on every
/// [interval] tick, which also picks up peers that came into range and
/// retries that became due. Backend upload is separate (`SosUploadService`
/// uploads every stored SOS).
class SosRelayService {
  SosRelayService({
    required this.transport,
    required this.peerIds,
    required this.nodeId,
    SosRepository? repository,
    SosDeliveryService? deliveries,
    this.interval = const Duration(seconds: 10),
  }) : _repository = repository ?? SosRepository.instance,
       _deliveries = deliveries ?? SosDeliveryService.instance;

  static final SosRelayService instance = SosRelayService(
    transport: BleSosPeerTransport(
      peers: () => BleTransportService.instance.peers,
      nodeId: PersistentDeviceIdentityProvider.shared.getDeviceId,
    ),
    peerIds: () => [
      for (final peer in BleTransportService.instance.directory?.peers ?? [])
        peer.nodeId,
    ],
    nodeId: PersistentDeviceIdentityProvider.shared.getDeviceId,
  );

  final SosPeerTransport transport;

  /// Node IDs of HERP peers currently in range.
  final List<String> Function() peerIds;
  final Future<String> Function() nodeId;
  final SosRepository _repository;
  final SosDeliveryService _deliveries;
  final Duration interval;

  Timer? _timer;
  Future<void>? _pumping;
  bool _pumpAgain = false;

  void start() {
    _timer ??= Timer.periodic(interval, (_) => _guard(tick));
    _guard(tick);
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// `TransferReceiver.onSosStored`: [sos] is newly stored from a peer.
  void onSosStored(SosMessage sos) => _guard(() => relay(sos));

  /// Queues a newly received SOS for nearby peers and sends it.
  Future<void> relay(SosMessage sos) async {
    // Forward only what is durably stored on this phone.
    if (await _repository.getSosById(sos.id) == null) return;
    await queue(sos);
    await pump();
  }

  /// Queues stored [sos] for every eligible peer in range. Returns how many
  /// deliveries were newly queued.
  Future<int> queue(SosMessage sos) async {
    final peers = peerIds();
    if (peers.isEmpty) return 0;
    final own = await nodeId();
    // A relay must be able to add itself to the route; the origin already is.
    if (!sos.hasVisited(own) && !sos.canForward) return 0;
    final targets = [
      for (final peer in peers)
        if (!sos.hasVisited(peer)) peer,
    ];
    if (targets.isEmpty) return 0;
    final ids = await _deliveries.queueSosForDelivery(sos, targets);
    return ids?.length ?? 0;
  }

  /// Queues every live stored SOS for the peers in range, then sends.
  Future<void> tick() async {
    if (peerIds().isEmpty) return;
    for (final status in const [
      SosStatus.pending,
      SosStatus.forwarded,
      SosStatus.uploaded,
    ]) {
      for (final sos in await _repository.getSosByStatus(status)) {
        await queue(sos);
      }
    }
    await pump();
  }

  /// Attempts every due delivery to a peer in range, one at a time. A call
  /// during a run makes that run go round once more and returns it.
  Future<void> pump() {
    final running = _pumping;
    if (running != null) {
      _pumpAgain = true;
      return running;
    }
    return _pumping = _drain().whenComplete(() => _pumping = null);
  }

  Future<void> _drain() async {
    do {
      _pumpAgain = false;
      await _pumpOnce();
    } while (_pumpAgain);
  }

  Future<void> _pumpOnce() async {
    final inRange = peerIds().toSet();
    if (inRange.isEmpty) return;
    final expired = {
      for (final sos in await _repository.getSosByStatus(SosStatus.expired))
        sos.id,
    };
    final due = [
      ...await _deliveries.getPendingDeliveries(),
      ...await _deliveries.getFailedDeliveries(),
    ];
    for (final row in due) {
      // Absent peers are skipped, not failed, so their backoff does not grow
      // while they are away.
      if (!inRange.contains(row['recipient_node_id'])) continue;
      if (expired.contains(row['sos_id'])) continue;
      await _deliveries.attemptDelivery(row['id'] as int, transport);
    }
  }

  void _guard(Future<void> Function() step) {
    step().catchError((Object error, StackTrace stack) {
      log('SOS relay step failed', error: error, stackTrace: stack);
    });
  }
}
