import 'dart:typed_data';

/// The sender's (GATT client's) view of one connection to a receiver.
///
/// Phase 2a only has a fake in tests; the GATT implementation comes in
/// Phase 2d. Replies from the receiver are notifications that every
/// subscribed sender sees, so they always carry a transfer ID to filter on.
abstract interface class FrameLink {
  /// The negotiated ATT MTU as read back after connecting (not the requested
  /// value). A single plain write may carry at most `mtu - 3` bytes.
  int get mtu;

  /// Raw reply frames from the receiver. Done when the link disconnects.
  Stream<Uint8List> get incoming;

  /// Writes one frame with response. `long` uses a prepared (long) write of
  /// up to 512 bytes; only START ever needs it. Throws if the link is gone.
  Future<void> write(Uint8List frame, {bool long = false});

  Future<void> close();
}
