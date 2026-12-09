import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_frame_link.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';

/// Deterministic transfer ID for sending [payload] (the exact bytes on the
/// wire) of SOS [sosId]:
///
///     crc32("HERPTX1" ‖ utf8(sosId) ‖ 0x00 ‖ u32be(len) ‖ payload ‖ u8(salt))
///
/// with 0 mapped to 1. The same SOS bytes give the same ID across reconnects
/// and restarts, so a receiver can resume; different bytes (another route,
/// new coordinates) give another ID, so frames of different payloads never
/// mix. The MTU and frame size are deliberately not inputs. [salt] (0-255)
/// moves to another ID when the receiver reports a collision.
int transferIdFor({
  required String sosId,
  required List<int> payload,
  int salt = 0,
}) {
  RangeError.checkValueInInterval(salt, 0, 255, 'salt');
  final length = payload.length;
  final input = BytesBuilder(copy: false)
    ..add(ascii.encode('HERPTX1'))
    ..add(utf8.encode(sosId))
    ..addByte(0)
    ..add([
      (length >> 24) & 0xFF,
      (length >> 16) & 0xFF,
      (length >> 8) & 0xFF,
      length & 0xFF,
    ])
    ..add(payload)
    ..addByte(salt);
  final id = crc32(input.takeBytes());
  return id == 0 ? 1 : id;
}

/// Sender timeouts. Defaults are starting points for physical-device tuning.
class SenderTimeouts {
  const SenderTimeouts({
    this.startAck = const Duration(seconds: 3),
    this.startAttempts = 3,
    this.windowStall = const Duration(seconds: 2),
    this.messageAck = const Duration(seconds: 5),
    this.maxResyncs = 5,
    this.overall = const Duration(seconds: 60),
  });

  final Duration startAck;
  final int startAttempts;

  /// No FRAME_ACK for this long: the window has stalled, ask with RESUME.
  final Duration windowStall;

  /// Wait for the answer to END or RESUME.
  final Duration messageAck;

  /// RESUME rounds and START restarts allowed in one attempt.
  final int maxResyncs;

  final Duration overall;
}

enum TransferOutcome {
  /// MESSAGE_ACK received: the receiver stored the SOS (or already had it).
  delivered,

  /// START_ACK(alreadyComplete): the receiver already had this SOS.
  alreadyDelivered,

  /// The receiver refused every salt (full, or colliding IDs). Back off.
  rejected,

  /// Timeout, disconnect, write failure or an unrecoverable CANCEL.
  failed,
}

/// Sender (GATT client) side of the chunked transfer protocol.
///
/// Keeps no persistent state. After a restart the same SOS bytes give the
/// same transfer ID, START is answered with a NACK, and only the missing
/// frames are sent.
class TransferSender {
  TransferSender({
    this.config = const TransferConfig(),
    this.timeouts = const SenderTimeouts(),
    this.maxSalt = 2,
    this.initialWindow = 4,
  });

  final TransferConfig config;
  final SenderTimeouts timeouts;
  final int maxSalt;

  /// Unacknowledged DATA frames allowed; halves on every stall, down to 1.
  final int initialWindow;

  // In memory only: salt and frame size of an unfinished send, keyed by the
  // salt-0 ID, so a retry in this process resumes instead of restarting.
  final Map<int, ({int salt, int framePayloadSize})> _unfinished = {};

  /// Sends [payload], the encoded SOS [sosId], over [link]. Does not close
  /// the link. Throws [ArgumentError] if [payload] exceeds the configured
  /// limits, since no retry can ever send it.
  Future<TransferOutcome> send({
    required FrameLink link,
    required String sosId,
    required Uint8List payload,
  }) async {
    final baseId = transferIdFor(sosId: sosId, payload: payload);
    final hint = _unfinished[baseId];
    final maxPayload = dataPayloadSize(
      negotiatedMtu: link.mtu,
      configuredMaxPayload: config.maxFramePayload,
    );
    final frameSize = hint != null && hint.framePayloadSize <= maxPayload
        ? hint.framePayloadSize
        : maxPayload;

    final session = _Session(link, timeouts, initialWindow);
    try {
      for (var salt = hint?.salt ?? 0; salt <= maxSalt; salt++) {
        final transfer = OutgoingTransfer(
          transferId: salt == 0
              ? baseId
              : transferIdFor(sosId: sosId, payload: payload, salt: salt),
          messageId: sosId,
          message: payload,
          framePayloadSize: frameSize,
          config: config,
        );
        final outcome = await session.run(transfer);
        switch (outcome) {
          case TransferOutcome.rejected:
            continue;
          case TransferOutcome.failed:
            _unfinished[baseId] = (salt: salt, framePayloadSize: frameSize);
          case TransferOutcome.delivered || TransferOutcome.alreadyDelivered:
            _unfinished.remove(baseId);
        }
        return outcome;
      }
      return TransferOutcome.rejected;
    } finally {
      session.dispose();
    }
  }
}

/// One `send` call: the reply inbox, the overall deadline and the window.
class _Session {
  _Session(this._link, this._timeouts, this._window) {
    _subscription = _link.incoming.listen(
      _onBytes,
      onDone: _onClosed,
      onError: (Object _) {},
    );
    _overall = Timer(_timeouts.overall, () {
      _expired = true;
      _wake(null);
    });
  }

  final FrameLink _link;
  final SenderTimeouts _timeouts;
  int _window;

  late final StreamSubscription<Uint8List> _subscription;
  late final Timer _overall;
  final Queue<BleFrame> _inbox = Queue();
  Completer<BleFrame?>? _waiter;
  Timer? _waitTimer;
  int _transferId = 0;
  bool _closed = false;
  bool _expired = false;

  bool get _dead => _closed || _expired;

  void _onBytes(Uint8List bytes) {
    final BleFrame frame;
    try {
      frame = decodeFrame(bytes);
    } on FormatException {
      return;
    }
    // Replies are broadcast to every sender on the receiver: keep ours only.
    if (frame.transferId != _transferId) return;
    if (_waiter != null) {
      _wake(frame);
    } else {
      _inbox.add(frame);
    }
  }

  void _onClosed() {
    _closed = true;
    _wake(null);
  }

  void _wake(BleFrame? frame) {
    final waiter = _waiter;
    if (waiter == null) return;
    _waiter = null;
    _waitTimer?.cancel();
    waiter.complete(frame);
  }

  /// The next reply for the current transfer, or null on timeout or when the
  /// session is dead.
  Future<BleFrame?> _next(Duration timeout) {
    if (_inbox.isNotEmpty) return Future.value(_inbox.removeFirst());
    if (_dead) return Future.value(null);
    final waiter = _waiter = Completer<BleFrame?>();
    _waitTimer = Timer(timeout, () => _wake(null));
    return waiter.future;
  }

  Future<bool> _write(BleFrame frame, {bool long = false}) async {
    if (_dead) return false;
    try {
      await _link.write(encodeFrame(frame), long: long);
      return true;
    } on Object {
      _closed = true; // A failed write means the link is unusable.
      return false;
    }
  }

  Future<BleFrame?> _request(
    BleFrame frame,
    Duration timeout, {
    int attempts = 1,
    bool long = false,
  }) async {
    for (var i = 0; i < attempts; i++) {
      if (!await _write(frame, long: long)) return null;
      final reply = await _next(timeout);
      if (reply != null || _dead) return reply;
    }
    return null;
  }

  Future<TransferOutcome> run(OutgoingTransfer transfer) async {
    final start = transfer.start;
    final id = _transferId = start.transferId;
    _inbox.clear();
    final longStart = encodeFrame(start).length > maxWriteBytes(_link.mtu);
    Future<BleFrame?> sendStart() => _request(
      start,
      _timeouts.startAck,
      attempts: _timeouts.startAttempts,
      long: longStart,
    );

    var reply = await sendStart();
    var resyncs = 0;
    // True until the reply to the latest START is handled. Replies arrive in
    // order and START is never answered with CANCEL(expired/corrupt), so such
    // a CANCEL meanwhile answers a frame sent before the restart: stale.
    var awaitingStart = true;
    while (true) {
      if (_dead) return TransferOutcome.failed;
      final List<DataFrame> toSend;
      switch (reply) {
        case null:
          // Stall or lost answer: ask the receiver where it stands.
          awaitingStart = false;
          if (++resyncs > _timeouts.maxResyncs) return TransferOutcome.failed;
          reply = await _request(
            ResumeFrame(transferId: id),
            _timeouts.messageAck,
          );
          continue;
        case MessageAckFrame():
          return TransferOutcome.delivered;
        case StartAckFrame(status: StartAckStatus.alreadyComplete):
          return TransferOutcome.alreadyDelivered;
        case StartAckFrame(status: StartAckStatus.rejected):
          return TransferOutcome.rejected;
        case StartAckFrame(status: StartAckStatus.accepted):
          toSend = transfer.frames;
        case NackFrame(:final missing):
          try {
            toSend = transfer.framesIn(missing);
          } on FormatException {
            return TransferOutcome.failed;
          }
        case CancelFrame(reason: CancelReason.expired || CancelReason.corrupt)
            when awaitingStart:
          reply = await _next(_timeouts.startAck);
          continue;
        case CancelFrame(reason: CancelReason.expired || CancelReason.corrupt):
          // The receiver dropped its partial transfer: start over.
          if (++resyncs > _timeouts.maxResyncs) return TransferOutcome.failed;
          awaitingStart = true;
          reply = await sendStart();
          continue;
        case CancelFrame():
          return TransferOutcome.failed;
        default:
          // A late FRAME_ACK, or a type receivers never send.
          reply = await _next(_timeouts.messageAck);
          continue;
      }
      awaitingStart = false;
      final (:allAcked, :interrupt) = await _sendWindowed(toSend);
      reply = allAcked
          ? await _request(EndFrame(transferId: id), _timeouts.messageAck)
          : interrupt;
    }
  }

  /// Sends [frames] with at most [_window] unacknowledged. Stops early on a
  /// stall (interrupt null) or on any other reply, which it returns.
  Future<({bool allAcked, BleFrame? interrupt})> _sendWindowed(
    List<DataFrame> frames,
  ) async {
    final inFlight = <int>{};
    var next = 0;
    while (next < frames.length || inFlight.isNotEmpty) {
      while (next < frames.length && inFlight.length < _window) {
        final frame = frames[next++];
        if (!await _write(frame)) return (allAcked: false, interrupt: null);
        inFlight.add(frame.index);
      }
      final reply = await _next(_timeouts.windowStall);
      switch (reply) {
        case null:
          _window = max(1, _window ~/ 2);
          return (allAcked: false, interrupt: null);
        case FrameAckFrame(:final index):
          inFlight.remove(index);
        case StartAckFrame(status: StartAckStatus.accepted):
          break; // Late answer to a repeated START.
        default:
          return (allAcked: false, interrupt: reply);
      }
    }
    return (allAcked: true, interrupt: null);
  }

  void dispose() {
    _overall.cancel();
    _waitTimer?.cancel();
    _wake(null);
    _subscription.cancel();
  }
}
