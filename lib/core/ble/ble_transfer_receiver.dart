import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/core/storage/partial_transfer_store.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Receiver (GATT server) side of the chunked transfer protocol.
///
/// Writes carry no sender identity and replies are notified to every
/// subscribed sender, so everything is keyed by transfer ID. Every reply fits
/// 20 bytes (the payload of a 23-byte MTU), because the receiver cannot know
/// each sender's MTU and a longer notification would be truncated.
///
/// FRAME_ACK is sent only after the frame is stored, and MESSAGE_ACK only
/// after the complete SOS passed the message CRC and [SosMessage.decode] and
/// was stored. When storage fails no reply is sent; the sender times out and
/// retries.
class TransferReceiver {
  TransferReceiver({
    required this.store,
    required this.notify,
    this.config = const TransferConfig(),
    DateTime Function()? now,
    this.onSosStored,
  }) : _now = now ?? DateTime.now;

  /// 7 header + 1 count + 2 x 4 range + 4 CRC = 20 bytes.
  static const int maxNackRanges = 2;

  final PartialTransferStore store;

  /// Sends one reply frame to every subscribed sender.
  final Future<void> Function(Uint8List frame) notify;

  final TransferConfig config;
  final DateTime Function() _now;

  /// Called once for each SOS that was newly stored.
  final void Function(SosMessage sos)? onSosStored;

  Future<void> _tail = Future.value();

  /// Queues one written frame. Frames are processed strictly one at a time,
  /// storage included, so eviction and completion never interleave with a
  /// frame. The returned future completes when this frame is processed.
  Future<void> handle(Uint8List bytes) =>
      _tail = _tail.then((_) => _process(bytes));

  Future<void> _process(Uint8List bytes) async {
    final BleFrame frame;
    try {
      frame = decodeFrame(bytes);
    } on Object {
      // Corrupt or foreign bytes: no trustworthy transfer ID to answer, and
      // one bad write must never break the queue.
      return;
    }
    try {
      switch (frame) {
        case StartFrame():
          await _onStart(frame);
        case DataFrame():
          await _onData(frame);
        case EndFrame() || ResumeFrame():
          await _replyState(frame.transferId);
        default:
          break; // Receiver-to-sender frame types; not ours to answer.
      }
    } on Object catch (error, stack) {
      // Storage failed: send nothing, so the sender retries.
      log(
        'Transfer ${frame.transferId} failed',
        error: error,
        stackTrace: stack,
      );
    }
  }

  Future<void> _onStart(StartFrame start) async {
    final id = start.transferId;
    try {
      IncomingTransfer(start, config: config);
    } on FormatException {
      return _send(CancelFrame(transferId: id, reason: CancelReason.tooLarge));
    }
    if (await store.isSosKnown(start.messageId)) {
      await store.discardSos(start.messageId);
      return _send(
        StartAckFrame(transferId: id, status: StartAckStatus.alreadyComplete),
      );
    }
    switch (await store.begin(start, _now())) {
      case BeginResult.created || BeginResult.reset:
        await _send(
          StartAckFrame(transferId: id, status: StartAckStatus.accepted),
        );
      case BeginResult.collision || BeginResult.full:
        await _send(
          StartAckFrame(transferId: id, status: StartAckStatus.rejected),
        );
      case BeginResult.resumed:
        await _replyState(id);
    }
  }

  Future<void> _onData(DataFrame frame) async {
    final id = frame.transferId;
    switch (await store.addFrame(frame, _now())) {
      case FrameStoreResult.stored || FrameStoreResult.duplicate:
        await _send(FrameAckFrame(transferId: id, index: frame.index));
      case FrameStoreResult.invalid:
        await store.discard(id);
        await _send(CancelFrame(transferId: id, reason: CancelReason.corrupt));
      case FrameStoreResult.unknownTransfer:
        await _send(CancelFrame(transferId: id, reason: CancelReason.expired));
    }
  }

  /// Answer to END, RESUME and a resumed START: what is still missing, or the
  /// completed message.
  Future<void> _replyState(int id) async {
    final incoming = await store.load(id);
    if (incoming == null) {
      return _send(CancelFrame(transferId: id, reason: CancelReason.expired));
    }
    if (!incoming.isComplete) {
      return _send(
        NackFrame(
          transferId: id,
          missing: incoming.missingRanges(maxRanges: maxNackRanges),
        ),
      );
    }
    await _complete(incoming);
  }

  Future<void> _complete(IncomingTransfer incoming) async {
    final id = incoming.start.transferId;
    final Uint8List bytes;
    try {
      bytes = incoming.assemble();
    } on FormatException {
      await store.discard(id);
      return _send(CancelFrame(transferId: id, reason: CancelReason.corrupt));
    }
    SosMessage? sos;
    try {
      sos = SosMessage.decode(utf8.decode(bytes));
    } on FormatException {
      sos = null;
    } on TypeError {
      sos = null; // JSON that is not an object.
    }
    if (sos == null || sos.id != incoming.start.messageId) {
      await store.discard(id);
      return _send(CancelFrame(transferId: id, reason: CancelReason.invalid));
    }
    final stored = await store.complete(sos);
    await _send(
      MessageAckFrame(
        transferId: id,
        status: stored ? MessageAckStatus.stored : MessageAckStatus.duplicate,
      ),
    );
    if (stored) {
      try {
        onSosStored?.call(sos);
      } on Object catch (error, stack) {
        log('onSosStored failed', error: error, stackTrace: stack);
      }
    }
  }

  Future<void> _send(BleFrame frame) async {
    try {
      await notify(encodeFrame(frame));
    } on Object catch (error) {
      // The plugin throws when no sender is subscribed; the sender retries.
      log('Reply ${frame.type.name} not sent: $error');
    }
  }
}
