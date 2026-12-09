import 'dart:math';
import 'dart:typed_data';

import 'ble_frame.dart';

/// Limits for one transfer. Payload presets are starting points, to be tuned
/// by physical-device testing; smaller frames reduce the cost of a lost frame,
/// they do not remove interference.
class TransferConfig {
  const TransferConfig({
    this.maxFramePayload = normalFramePayload,
    this.maxMessageBytes = 4096,
    this.maxFrameCount = 1024,
  });

  static const int normalFramePayload = 180;
  static const int degradedFramePayload = 100;
  static const int poorFramePayload = 50;

  final int maxFramePayload;
  final int maxMessageBytes;
  final int maxFrameCount;
}

/// The ATT minimum; the MTU every BLE link is guaranteed to have.
const int bleMinimumMtu = 23;

/// Largest single GATT write for [negotiatedMtu]. Values below the BLE minimum
/// (an unknown or bogus MTU) are treated as the minimum.
int maxWriteBytes(int negotiatedMtu) =>
    min(max(negotiatedMtu, bleMinimumMtu) - 3, maxFrameBytes);

/// DATA payload bytes per frame:
/// `min(configuredMaxPayload, negotiatedMtu - 3 - DATA overhead)`.
/// Always at least 5 bytes (the 23-byte MTU case).
int dataPayloadSize({
  required int negotiatedMtu,
  required int configuredMaxPayload,
}) {
  if (configuredMaxPayload < 1) {
    throw ArgumentError.value(configuredMaxPayload, 'configuredMaxPayload');
  }
  return min(
    configuredMaxPayload,
    maxWriteBytes(negotiatedMtu) - frameOverhead - dataFieldsSize,
  );
}

int _frameCount(int length, int framePayloadSize) =>
    (length + framePayloadSize - 1) ~/ framePayloadSize;

/// Sender side: one message split into a START frame and DATA frames.
class OutgoingTransfer {
  OutgoingTransfer._(this.start, this.frames);

  factory OutgoingTransfer({
    required int transferId,
    required String messageId,
    required Uint8List message,
    required int framePayloadSize,
    TransferConfig config = const TransferConfig(),
  }) {
    if (message.isEmpty || message.length > config.maxMessageBytes) {
      throw ArgumentError(
        'Message must be 1-${config.maxMessageBytes} bytes, '
        'got ${message.length}.',
      );
    }
    if (framePayloadSize < 1 || framePayloadSize > maxFrameBytes) {
      throw ArgumentError.value(framePayloadSize, 'framePayloadSize');
    }
    final count = _frameCount(message.length, framePayloadSize);
    if (count > config.maxFrameCount) {
      throw ArgumentError(
        '$count frames exceeds the limit of ${config.maxFrameCount}.',
      );
    }

    final bytes = Uint8List.fromList(message);
    final frames = List<DataFrame>.unmodifiable([
      for (var i = 0; i < count; i++)
        DataFrame(
          transferId: transferId,
          index: i,
          payload: Uint8List.sublistView(
            bytes,
            i * framePayloadSize,
            min((i + 1) * framePayloadSize, bytes.length),
          ),
        ),
    ]);
    return OutgoingTransfer._(
      StartFrame(
        transferId: transferId,
        messageId: messageId,
        totalLength: bytes.length,
        frameCount: count,
        framePayloadSize: framePayloadSize,
        messageCrc: crc32(bytes),
      ),
      frames,
    );
  }

  final StartFrame start;
  final List<DataFrame> frames;

  /// The frames a NACK asks for, and only those. Throws [FormatException] for
  /// ranges outside this transfer.
  List<DataFrame> framesIn(Iterable<FrameRange> ranges) {
    final result = <DataFrame>[];
    for (final range in ranges) {
      if (range.end > frames.length) {
        throw FormatException('NACK range $range is outside the transfer.');
      }
      result.addAll(frames.getRange(range.start, range.end));
    }
    return result;
  }
}

enum FrameOutcome { accepted, duplicate }

/// Receiver side: collects DATA frames for one START, tracks what is missing,
/// and rebuilds the message only when every frame is present and the message
/// CRC matches.
class IncomingTransfer {
  IncomingTransfer._(this.start)
    : _frames = List<Uint8List?>.filled(start.frameCount, null);

  /// Throws [FormatException] when [start] exceeds the configured limits.
  factory IncomingTransfer(
    StartFrame start, {
    TransferConfig config = const TransferConfig(),
  }) {
    if (start.totalLength > config.maxMessageBytes) {
      throw FormatException(
        'Message of ${start.totalLength} bytes exceeds the limit.',
      );
    }
    if (start.frameCount > config.maxFrameCount) {
      throw FormatException('${start.frameCount} frames exceeds the limit.');
    }
    if (start.framePayloadSize >
        maxFrameBytes - frameOverhead - dataFieldsSize) {
      throw const FormatException('Frame payload size cannot fit one write.');
    }
    return IncomingTransfer._(start);
  }

  final StartFrame start;
  final List<Uint8List?> _frames;
  int _received = 0;

  int get receivedCount => _received;
  bool get isComplete => _received == start.frameCount;

  int _expectedLength(int index) => index == start.frameCount - 1
      ? start.totalLength - start.framePayloadSize * (start.frameCount - 1)
      : start.framePayloadSize;

  /// Stores [frame]. A repeat of a stored frame is reported as a duplicate
  /// and changes nothing. Throws [FormatException] for a frame of another
  /// transfer, an index out of range, a wrong payload length, or a repeat
  /// whose bytes differ from the stored frame (the stored frame is kept).
  FrameOutcome add(DataFrame frame) {
    if (frame.transferId != start.transferId) {
      throw const FormatException('DATA frame belongs to another transfer.');
    }
    if (frame.index >= start.frameCount) {
      throw const FormatException('DATA frame index is out of range.');
    }
    if (frame.payload.length != _expectedLength(frame.index)) {
      throw const FormatException('DATA frame has the wrong payload length.');
    }
    final existing = _frames[frame.index];
    if (existing != null) {
      for (var i = 0; i < existing.length; i++) {
        if (existing[i] != frame.payload[i]) {
          throw const FormatException(
            'DATA frame conflicts with one already received.',
          );
        }
      }
      return FrameOutcome.duplicate;
    }
    _frames[frame.index] = frame.payload;
    _received++;
    return FrameOutcome.accepted;
  }

  List<int> get missingIndices => [
    for (var i = 0; i < _frames.length; i++)
      if (_frames[i] == null) i,
  ];

  /// Missing frames as contiguous ranges, at most [maxRanges] of them (the
  /// first ones), so a NACK can be sized to fit one write.
  List<FrameRange> missingRanges({int maxRanges = 255}) {
    final ranges = <FrameRange>[];
    var i = 0;
    while (i < _frames.length && ranges.length < maxRanges) {
      if (_frames[i] != null) {
        i++;
        continue;
      }
      final first = i;
      while (i < _frames.length && _frames[i] == null) {
        i++;
      }
      ranges.add(FrameRange(first, i - first));
    }
    return ranges;
  }

  /// The complete message. Throws [StateError] while frames are missing, so an
  /// incomplete SOS can never be returned or forwarded. On a message CRC
  /// mismatch every stored frame is discarded and [FormatException] is thrown.
  Uint8List assemble() {
    if (!isComplete) {
      throw StateError('Transfer is incomplete and must not be forwarded.');
    }
    final message = Uint8List(start.totalLength);
    var offset = 0;
    for (final payload in _frames) {
      message.setAll(offset, payload!);
      offset += payload.length;
    }
    if (crc32(message) != start.messageCrc) {
      _frames.fillRange(0, _frames.length, null);
      _received = 0;
      throw const FormatException(
        'Message checksum mismatch; transfer discarded.',
      );
    }
    return message;
  }
}
