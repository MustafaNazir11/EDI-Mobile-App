import 'dart:convert';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_peer_connector.dart';
import 'package:herp_mobile/core/ble/ble_transfer_sender.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Sends one SOS to one HERP peer over BLE, for `SosDeliveryService`.
///
/// A relay appends its own node ID to the route before sending
/// ([SosMessage.forwardedBy]); the origin sends the SOS as created. Success
/// means the peer answered MESSAGE_ACK or START_ACK(alreadyComplete), i.e. it
/// durably stored the SOS. Timeouts, disconnects and refusals are failures;
/// `SosDeliveryService` schedules the retry, and the same bytes resume the
/// same transfer.
class BleSosPeerTransport implements SosPeerTransport {
  BleSosPeerTransport({required this.peers, required this.nodeId});

  /// The running connector, or null while the BLE transport is stopped.
  final BlePeerConnector? Function() peers;

  /// This phone's persistent HERP node ID.
  final Future<String> Function() nodeId;

  @override
  Future<SendResult> sendSos(SosMessage sos, String recipientNodeId) async {
    final connector = peers();
    if (connector == null) {
      return const SendResult(success: false, error: 'BLE is not running.');
    }
    if (sos.hasVisited(recipientNodeId)) {
      return SendResult(
        success: false,
        error: 'Peer $recipientNodeId already handled this SOS.',
      );
    }
    final own = await nodeId();
    final SosMessage outgoing;
    try {
      outgoing = sos.hasVisited(own) ? sos : sos.forwardedBy(own);
    } on StateError catch (error) {
      return SendResult(success: false, error: error.message);
    }
    final result = await connector.send(
      nodeId: recipientNodeId,
      sosId: sos.id,
      payload: Uint8List.fromList(utf8.encode(outgoing.encode())),
    );
    return switch (result.outcome) {
      TransferOutcome.delivered ||
      TransferOutcome.alreadyDelivered => const SendResult(success: true),
      _ => SendResult(
        success: false,
        error: result.error ?? 'BLE transfer ${result.outcome.name}.',
      ),
    };
  }
}
