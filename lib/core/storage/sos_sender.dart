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

/// Interface for sending SOS messages to recipients.
///
/// This is a transport-independent contract. Implementations may use BLE,
/// WiFi, or other communication methods.
///
/// Note: Local sending success does NOT guarantee remote receipt confirmation.
abstract class SosSender {
  /// Attempt to send an SOS message to a specific recipient.
  ///
  /// Returns a [SendResult] indicating success or failure with optional error.
  /// The caller is responsible for interpreting and acting on the result.
  Future<SendResult> sendSos(
    SosMessage sos,
    String recipientNodeId,
  );
}
