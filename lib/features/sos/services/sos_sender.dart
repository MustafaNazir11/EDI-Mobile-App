import '../models/sos_message.dart';

/// What the sending interface can honestly say about an SOS.
///
/// There is deliberately no "delivered" or "received" status here. Neither can
/// be established by the phone that creates the SOS (the BLE write is not
/// acknowledged by the receiver).
enum SosSendStatus {
  /// The sending interface accepted the SOS for transmission. This does not
  /// mean any other phone has received it.
  accepted,

  /// The SOS was not handed to any transport.
  notSent,
}

class SosSendResult {
  final SosSendStatus status;
  final String message;

  const SosSendResult.accepted(this.message) : status = SosSendStatus.accepted;
  const SosSendResult.notSent(this.message) : status = SosSendStatus.notSent;

  bool get isAccepted => status == SosSendStatus.accepted;
}

/// Integration boundary between SOS creation (Member 1) and transmission
/// (Members 2 and 3). Implementations must not throw for ordinary failures;
/// return [SosSendResult.notSent] instead.
abstract class SosSender {
  Future<SosSendResult> send(SosMessage sos);
}

/// Default sender until BLE dispatch is wired in. It sends nothing and says so.
class UnavailableSosSender implements SosSender {
  const UnavailableSosSender();

  @override
  Future<SosSendResult> send(SosMessage sos) async {
    return const SosSendResult.notSent(
      'No transmission channel is connected to the emergency form yet.',
    );
  }
}
