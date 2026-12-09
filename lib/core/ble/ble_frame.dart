import 'dart:convert';
import 'dart:typed_data';

/// Wire format for HERP chunked BLE transfers, protocol version 1.
///
/// Every frame is one GATT write or notification:
///
///     magic(1) version(1) type(1) transferId(4) body(...) crc32(4)
///
/// Integers are big-endian. The CRC-32 covers everything before it. It
/// detects corruption only; it does not authenticate the sender.
///
/// The SOS message ID appears only in START. Every other frame refers to the
/// transfer by its 4-byte transfer ID, so DATA frames carry no repeated
/// metadata and still fit the 23-byte minimum MTU.
const int frameMagic = 0x48; // 'H'
const int protocolVersion = 1;

/// magic + version + type + transferId.
const int frameHeaderSize = 7;
const int frameCrcSize = 4;
const int frameOverhead = frameHeaderSize + frameCrcSize;

/// DATA body before the payload: frameIndex(2) payloadLength(2).
const int dataFieldsSize = 4;

const int maxMessageIdBytes = 64;

/// Android refuses attribute values longer than 512 bytes.
const int maxFrameBytes = 512;

const int _u16Max = 0xFFFF;
const int _u32Max = 0xFFFFFFFF;

void _check(bool ok, String message) {
  if (!ok) throw FormatException(message);
}

enum FrameType {
  start(1),
  startAck(2),
  data(3),
  frameAck(4),
  nack(5),
  end(6),
  messageAck(7),
  resume(8),
  cancel(9);

  const FrameType(this.code);
  final int code;

  static FrameType fromCode(int code) {
    for (final type in values) {
      if (type.code == code) return type;
    }
    throw FormatException('Unknown frame type $code.');
  }
}

/// Receiver's answer to START (or to RESUME).
enum StartAckStatus { accepted, alreadyComplete, rejected }

/// MESSAGE_ACK is sent only after the SOS is stored persistently.
enum MessageAckStatus { stored, duplicate }

enum CancelReason { senderAborted, expired, invalid, tooLarge, corrupt }

T _enumAt<T>(List<T> values, int index, String name) {
  _check(index < values.length, 'Unknown $name $index.');
  return values[index];
}

/// A contiguous run of frame indices, used by NACK to request missing frames.
class FrameRange {
  FrameRange(this.start, this.count) {
    _check(start >= 0 && start <= _u16Max, 'Range start is out of range.');
    _check(
      count >= 1 && start + count <= _u16Max + 1,
      'Range count is invalid.',
    );
  }

  final int start;
  final int count;
  int get end => start + count;

  @override
  bool operator ==(Object other) =>
      other is FrameRange && other.start == start && other.count == count;

  @override
  int get hashCode => Object.hash(start, count);

  @override
  String toString() => 'FrameRange($start, $count)';
}

sealed class BleFrame {
  BleFrame(this.transferId) {
    _check(
      transferId > 0 && transferId <= _u32Max,
      'Transfer ID must be a non-zero uint32.',
    );
  }

  final int transferId;
  FrameType get type;
  void _writeBody(BytesBuilder out);
}

/// Announces a transfer: which message, how long, how it is split, and the
/// CRC-32 of the complete message.
final class StartFrame extends BleFrame {
  StartFrame({
    required int transferId,
    required this.messageId,
    required this.totalLength,
    required this.frameCount,
    required this.framePayloadSize,
    required this.messageCrc,
  }) : _idBytes = utf8.encode(messageId),
       super(transferId) {
    _check(
      _idBytes.isNotEmpty && _idBytes.length <= maxMessageIdBytes,
      'Message ID must be 1-$maxMessageIdBytes UTF-8 bytes.',
    );
    _check(totalLength > 0 && totalLength <= _u32Max, 'Invalid total length.');
    _check(
      framePayloadSize > 0 && framePayloadSize <= _u16Max,
      'Invalid frame payload size.',
    );
    _check(frameCount > 0 && frameCount <= _u16Max, 'Invalid frame count.');
    _check(
      frameCount == (totalLength + framePayloadSize - 1) ~/ framePayloadSize,
      'START frame count does not match length and frame size.',
    );
    _check(messageCrc >= 0 && messageCrc <= _u32Max, 'Invalid message CRC.');
  }

  factory StartFrame._read(_Reader r, int transferId) {
    final id = utf8.decode(r.bytes(r.u8()));
    return StartFrame(
      transferId: transferId,
      messageId: id,
      totalLength: r.u32(),
      frameCount: r.u16(),
      framePayloadSize: r.u16(),
      messageCrc: r.u32(),
    );
  }

  final String messageId;
  final List<int> _idBytes;
  final int totalLength;
  final int frameCount;
  final int framePayloadSize;
  final int messageCrc;

  @override
  FrameType get type => FrameType.start;

  @override
  void _writeBody(BytesBuilder out) {
    out.addByte(_idBytes.length);
    out.add(_idBytes);
    _addU32(out, totalLength);
    _addU16(out, frameCount);
    _addU16(out, framePayloadSize);
    _addU32(out, messageCrc);
  }
}

final class StartAckFrame extends BleFrame {
  StartAckFrame({required int transferId, required this.status})
    : super(transferId);

  final StartAckStatus status;

  @override
  FrameType get type => FrameType.startAck;

  @override
  void _writeBody(BytesBuilder out) => out.addByte(status.index);
}

final class DataFrame extends BleFrame {
  DataFrame({
    required int transferId,
    required this.index,
    required this.payload,
  }) : super(transferId) {
    _check(index >= 0 && index < _u16Max, 'Frame index is out of range.');
    _check(
      payload.isNotEmpty && payload.length <= _u16Max,
      'Frame payload length is invalid.',
    );
  }

  final int index;
  final Uint8List payload;

  @override
  FrameType get type => FrameType.data;

  @override
  void _writeBody(BytesBuilder out) {
    _addU16(out, index);
    _addU16(out, payload.length);
    out.add(payload);
  }
}

final class FrameAckFrame extends BleFrame {
  FrameAckFrame({required int transferId, required this.index})
    : super(transferId) {
    _check(index >= 0 && index < _u16Max, 'Frame index is out of range.');
  }

  final int index;

  @override
  FrameType get type => FrameType.frameAck;

  @override
  void _writeBody(BytesBuilder out) => _addU16(out, index);
}

/// Lists the frames the receiver still needs. The receiver keeps every frame
/// it already has; the sender retransmits only these ranges.
final class NackFrame extends BleFrame {
  NackFrame({required int transferId, required List<FrameRange> missing})
    : missing = List.unmodifiable(missing),
      super(transferId) {
    _check(
      missing.isNotEmpty && missing.length <= 255,
      'NACK must list 1-255 ranges.',
    );
  }

  final List<FrameRange> missing;

  @override
  FrameType get type => FrameType.nack;

  @override
  void _writeBody(BytesBuilder out) {
    out.addByte(missing.length);
    for (final range in missing) {
      _addU16(out, range.start);
      _addU16(out, range.count);
    }
  }
}

final class EndFrame extends BleFrame {
  EndFrame({required int transferId}) : super(transferId);

  @override
  FrameType get type => FrameType.end;

  @override
  void _writeBody(BytesBuilder out) {}
}

final class MessageAckFrame extends BleFrame {
  MessageAckFrame({required int transferId, required this.status})
    : super(transferId);

  final MessageAckStatus status;

  @override
  FrameType get type => FrameType.messageAck;

  @override
  void _writeBody(BytesBuilder out) => out.addByte(status.index);
}

/// Sender asks for the receiver's state of an existing transfer after a
/// reconnection; the receiver answers with NACK (or START_ACK).
final class ResumeFrame extends BleFrame {
  ResumeFrame({required int transferId}) : super(transferId);

  @override
  FrameType get type => FrameType.resume;

  @override
  void _writeBody(BytesBuilder out) {}
}

final class CancelFrame extends BleFrame {
  CancelFrame({required int transferId, required this.reason})
    : super(transferId);

  final CancelReason reason;

  @override
  FrameType get type => FrameType.cancel;

  @override
  void _writeBody(BytesBuilder out) => out.addByte(reason.index);
}

Uint8List encodeFrame(BleFrame frame) {
  final out = BytesBuilder(copy: false)
    ..addByte(frameMagic)
    ..addByte(protocolVersion)
    ..addByte(frame.type.code);
  _addU32(out, frame.transferId);
  frame._writeBody(out);
  final body = out.takeBytes();
  final bytes = Uint8List(body.length + frameCrcSize)..setAll(0, body);
  ByteData.sublistView(bytes).setUint32(body.length, crc32(body));
  return bytes;
}

/// Decodes and fully validates one frame. Throws [FormatException] for any
/// frame that is truncated, oversized, corrupt, of an unknown version or type,
/// or has inconsistent fields or trailing bytes.
BleFrame decodeFrame(Uint8List bytes) {
  _check(bytes.length >= frameOverhead, 'Frame is too short.');
  _check(bytes.length <= maxFrameBytes, 'Frame is too long.');
  final data = ByteData.sublistView(bytes);
  final crcAt = bytes.length - frameCrcSize;
  _check(
    data.getUint32(crcAt) == crc32(bytes, 0, crcAt),
    'Frame checksum mismatch.',
  );
  _check(bytes[0] == frameMagic, 'Not a HERP frame.');
  _check(
    bytes[1] == protocolVersion,
    'Unsupported protocol version ${bytes[1]}.',
  );
  final type = FrameType.fromCode(bytes[2]);
  final id = data.getUint32(3);
  final r = _Reader(data, frameHeaderSize, crcAt);

  final BleFrame frame = switch (type) {
    FrameType.start => StartFrame._read(r, id),
    FrameType.startAck => StartAckFrame(
      transferId: id,
      status: _enumAt(StartAckStatus.values, r.u8(), 'START_ACK status'),
    ),
    FrameType.data => DataFrame(
      transferId: id,
      index: r.u16(),
      payload: r.bytes(r.u16()),
    ),
    FrameType.frameAck => FrameAckFrame(transferId: id, index: r.u16()),
    FrameType.nack => NackFrame(
      transferId: id,
      missing: List.generate(r.u8(), (_) => FrameRange(r.u16(), r.u16())),
    ),
    FrameType.end => EndFrame(transferId: id),
    FrameType.messageAck => MessageAckFrame(
      transferId: id,
      status: _enumAt(MessageAckStatus.values, r.u8(), 'MESSAGE_ACK status'),
    ),
    FrameType.resume => ResumeFrame(transferId: id),
    FrameType.cancel => CancelFrame(
      transferId: id,
      reason: _enumAt(CancelReason.values, r.u8(), 'CANCEL reason'),
    ),
  };
  r.done();
  return frame;
}

final Uint32List _crcTable = () {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  return table;
}();

/// CRC-32 (IEEE 802.3, as used by zip and PNG) of `bytes[start, end)`.
int crc32(List<int> bytes, [int start = 0, int? end]) {
  var c = 0xFFFFFFFF;
  final stop = end ?? bytes.length;
  for (var i = start; i < stop; i++) {
    c = _crcTable[(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}

void _addU16(BytesBuilder out, int v) => out
  ..addByte((v >> 8) & 0xFF)
  ..addByte(v & 0xFF);

void _addU32(BytesBuilder out, int v) {
  _addU16(out, (v >> 16) & 0xFFFF);
  _addU16(out, v & 0xFFFF);
}

class _Reader {
  _Reader(this._data, this._offset, this._end);

  final ByteData _data;
  int _offset;
  final int _end;

  void _need(int n) => _check(_offset + n <= _end, 'Frame body is truncated.');

  int u8() {
    _need(1);
    return _data.getUint8(_offset++);
  }

  int u16() {
    _need(2);
    final v = _data.getUint16(_offset);
    _offset += 2;
    return v;
  }

  int u32() {
    _need(4);
    final v = _data.getUint32(_offset);
    _offset += 4;
    return v;
  }

  Uint8List bytes(int n) {
    _need(n);
    final v = Uint8List.fromList(
      Uint8List.sublistView(_data, _offset, _offset + n),
    );
    _offset += n;
    return v;
  }

  void done() =>
      _check(_offset == _end, 'Frame has unexpected trailing bytes.');
}
