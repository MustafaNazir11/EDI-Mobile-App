import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Result of a sending attempt.
class SendResult {
  const SendResult({
    required this.success,
    this.error,
  });

  /// Whether the local sending operation succeeded.
  final bool success;

  /// Optional error description if sending failed.
  final String? error;

  @override
  String toString() {
    if (success) {
      return 'SendResult(success: true)';
    }
    return 'SendResult(success: false, error: $error)';
  }
}

/// Delivers one SOS to one recipient node (a BLE peer, or `'backend'`).
///
/// Used by `SosDeliveryService.attemptDelivery`, which owns retry and backoff.
/// Not to be confused with Member 1's form-facing `SosSender`
/// (`lib/features/sos/services/sos_sender.dart`), which accepts a newly
/// created SOS for sending without naming a recipient.
///
/// Note: Local sending success does NOT guarantee remote receipt confirmation.
abstract class SosPeerTransport {
  /// Attempt to send an SOS message to a specific recipient.
  ///
  /// Returns a [SendResult] indicating success or failure with optional error.
  /// The caller is responsible for interpreting and acting on the result.
  Future<SendResult> sendSos(
    SosMessage sos,
    String recipientNodeId,
  );
}
