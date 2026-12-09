import 'dart:async';
import 'dart:developer';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_gatt_link.dart';
import 'package:herp_mobile/core/ble/ble_peer_directory.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';

/// What one send to a peer achieved. Only [TransferOutcome.delivered] and
/// [TransferOutcome.alreadyDelivered] mean the peer durably stored the SOS
/// (application-level MESSAGE_ACK or START_ACK(alreadyComplete)); successful
/// GATT writes alone never do.
typedef BleSendResult = ({TransferOutcome outcome, String? error});

/// Sends encoded SOS messages to HERP peers by node ID.
///
/// One outgoing connection at a time: sends queue behind each other, up to
/// [maxQueued]; beyond that a send fails at once instead of piling up. Each
/// send connects, runs the Phase 2a [TransferSender], and disconnects. A
/// failed connection attempt is retried [connectAttempts] - 1 times, since
/// Android connects often fail once and then succeed. A transfer cut short
/// resumes on the next send: the same SOS bytes give the same transfer ID.
class BlePeerConnector {
  BlePeerConnector({
    required this.directory,
    required this.connector,
    TransferSender? sender,
    this.maxQueued = 4,
    this.connectAttempts = 2,
  }) : _sender = sender ?? TransferSender();

  final BlePeerDirectory directory;
  final GattConnector connector;
  final TransferSender _sender;
  final int maxQueued;
  final int connectAttempts;

  Future<void> _tail = Future.value();
  int _queued = 0;

  int get queued => _queued;

  Future<BleSendResult> send({
    required String nodeId,
    required String sosId,
    required Uint8List payload,
  }) {
    if (_queued >= maxQueued) {
      return Future.value((
        outcome: TransferOutcome.failed,
        error: 'BLE send queue is full; try again later.',
      ));
    }
    _queued++;
    final result = _tail.then(
      (_) => _sendNow(nodeId: nodeId, sosId: sosId, payload: payload),
    );
    _tail = result.then((_) {});
    return result.whenComplete(() => _queued--);
  }

  Future<BleSendResult> _sendNow({
    required String nodeId,
    required String sosId,
    required Uint8List payload,
  }) async {
    final peer = directory.peer(nodeId);
    if (peer == null) {
      return (
        outcome: TransferOutcome.failed,
        error: 'Peer $nodeId is not in range.',
      );
    }
    GattFrameLink? link;
    Object? lastError;
    for (
      var attempt = 0;
      attempt < connectAttempts && link == null;
      attempt++
    ) {
      try {
        link = GattFrameLink(await connector.connect(peer.remoteId));
      } on NotHerpPeerException catch (error) {
        return (outcome: TransferOutcome.failed, error: '$error');
      } on Object catch (error) {
        lastError = error;
        log('Connect to $nodeId failed (attempt ${attempt + 1}): $error');
      }
    }
    if (link == null) {
      return (
        outcome: TransferOutcome.failed,
        error: 'Could not connect to $nodeId: $lastError',
      );
    }
    try {
      final outcome = await _sender.send(
        link: link,
        sosId: sosId,
        payload: payload,
      );
      return (
        outcome: outcome,
        error: switch (outcome) {
          TransferOutcome.failed => 'Transfer to $nodeId did not complete.',
          TransferOutcome.rejected => 'Peer $nodeId refused the transfer.',
          _ => null,
        },
      );
    } on Object catch (error) {
      return (outcome: TransferOutcome.failed, error: '$error');
    } finally {
      await link.close();
    }
  }
}
