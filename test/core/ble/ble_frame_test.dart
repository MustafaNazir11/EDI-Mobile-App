import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';

/// Builds raw frame bytes with a valid CRC, to test validation behind it.
Uint8List withCrc(List<int> body) {
  final bytes = Uint8List(body.length + 4)..setAll(0, body);
  ByteData.sublistView(bytes).setUint32(body.length, crc32(body));
  return bytes;
}

const header = [frameMagic, protocolVersion];
const id1 = [0, 0, 0, 1]; // transferId 1

Uint8List roundTrip(BleFrame frame) {
  final bytes = encodeFrame(frame);
  final again = encodeFrame(decodeFrame(bytes));
  expect(again, bytes, reason: '${frame.type} must survive encode/decode');
  return bytes;
}

void main() {
  test('crc32 matches the standard check value', () {
    expect(crc32(ascii.encode('123456789')), 0xCBF43926);
  });

  test('every frame type round-trips with its fields', () {
    final start = decodeFrame(
      roundTrip(
        StartFrame(
          transferId: 0xFFFFFFFF,
          messageId: '9f1c2a7b-e04d-4c1f-8a3b-6d5e2c1f0a9b',
          totalLength: 1128,
          frameCount: 7,
          framePayloadSize: 180,
          messageCrc: 0xDEADBEEF,
        ),
      ),
    ) as StartFrame;
    expect(start.transferId, 0xFFFFFFFF);
    expect(start.messageId, '9f1c2a7b-e04d-4c1f-8a3b-6d5e2c1f0a9b');
    expect(start.totalLength, 1128);
    expect(start.frameCount, 7);
    expect(start.framePayloadSize, 180);
    expect(start.messageCrc, 0xDEADBEEF);

    final data = decodeFrame(
      roundTrip(
        DataFrame(
          transferId: 7,
          index: 6,
          payload: Uint8List.fromList([1, 2, 3]),
        ),
      ),
    ) as DataFrame;
    expect(data.index, 6);
    expect(data.payload, [1, 2, 3]);

    final nack = decodeFrame(
      roundTrip(
        NackFrame(transferId: 7, missing: [FrameRange(3, 2), FrameRange(9, 1)]),
      ),
    ) as NackFrame;
    expect(nack.missing, [FrameRange(3, 2), FrameRange(9, 1)]);

    for (final status in StartAckStatus.values) {
      final f = decodeFrame(
        roundTrip(StartAckFrame(transferId: 7, status: status)),
      ) as StartAckFrame;
      expect(f.status, status);
    }
    for (final status in MessageAckStatus.values) {
      final f = decodeFrame(
        roundTrip(MessageAckFrame(transferId: 7, status: status)),
      ) as MessageAckFrame;
      expect(f.status, status);
    }
    for (final reason in CancelReason.values) {
      final f = decodeFrame(
        roundTrip(CancelFrame(transferId: 7, reason: reason)),
      ) as CancelFrame;
      expect(f.reason, reason);
    }
    expect(
      (decodeFrame(
        roundTrip(FrameAckFrame(transferId: 7, index: 4)),
      ) as FrameAckFrame).index,
      4,
    );
    expect(decodeFrame(roundTrip(EndFrame(transferId: 7))), isA<EndFrame>());
    expect(
      decodeFrame(roundTrip(ResumeFrame(transferId: 7))),
      isA<ResumeFrame>(),
    );
  });

  test('DATA frame layout: header, index, length, payload, crc', () {
    final bytes = encodeFrame(
      DataFrame(
        transferId: 0x01020304,
        index: 0x0506,
        payload: Uint8List.fromList([0xAA, 0xBB]),
      ),
    );
    expect(bytes.length, frameOverhead + dataFieldsSize + 2);
    expect(bytes.sublist(0, 13), [
      0x48, 1, 3, 1, 2, 3, 4, 0x05, 0x06, 0x00, 0x02, 0xAA, 0xBB, //
    ]);
  });

  test('every single-bit corruption of a frame is rejected', () {
    final good = encodeFrame(
      DataFrame(
        transferId: 99,
        index: 2,
        payload: Uint8List.fromList(utf8.encode('{"id":"x"}')),
      ),
    );
    for (var bit = 0; bit < good.length * 8; bit++) {
      final bad = Uint8List.fromList(good);
      bad[bit ~/ 8] ^= 1 << (bit % 8);
      expect(
        () => decodeFrame(bad),
        throwsFormatException,
        reason: 'bit $bit flipped',
      );
    }
  });

  group('malformed frames are rejected', () {
    final cases = <String, Uint8List>{
      'empty': Uint8List(0),
      'shorter than the overhead': Uint8List.fromList([0x48, 1, 3, 0]),
      'longer than one attribute': withCrc([
        ...header, 3, ...id1, 0, 0, 0x01, 0xF4, ...List.filled(500, 0), //
      ]),
      'wrong magic': withCrc([0x00, 1, 6, ...id1]),
      'unsupported version': withCrc([0x48, 2, 6, ...id1]),
      'unknown type': withCrc([...header, 42, ...id1]),
      'zero transfer ID': withCrc([...header, 6, 0, 0, 0, 0]),
      'trailing bytes': withCrc([...header, 6, ...id1, 0]),
      'truncated DATA payload': withCrc([...header, 3, ...id1, 0, 0, 0, 5, 1]),
      'empty DATA payload': withCrc([...header, 3, ...id1, 0, 0, 0, 0]),
      'NACK with no ranges': withCrc([...header, 5, ...id1, 0]),
      'NACK range of zero frames': withCrc([
        ...header,
        5,
        ...id1,
        1,
        0,
        3,
        0,
        0,
      ]),
      'unknown START_ACK status': withCrc([...header, 2, ...id1, 9]),
      'unknown CANCEL reason': withCrc([...header, 9, ...id1, 200]),
      'START with frame count not matching length': withCrc([
        ...header, 1, ...id1, 1, 0x41, //
        0, 0, 0x04, 0x68, 0, 6, 0, 180, 0, 0, 0, 0, // 1128 bytes, 6 frames
      ]),
      'START with invalid UTF-8 message ID': withCrc([
        ...header, 1, ...id1, 1, 0xFF, //
        0, 0, 0, 10, 0, 1, 0, 10, 0, 0, 0, 0,
      ]),
      'START with empty message ID': withCrc([
        ...header, 1, ...id1, 0, //
        0, 0, 0, 10, 0, 1, 0, 10, 0, 0, 0, 0,
      ]),
    };
    cases.forEach((name, bytes) {
      test(name, () => expect(() => decodeFrame(bytes), throwsFormatException));
    });
  });

  test('frames cannot be built with invalid fields', () {
    expect(() => EndFrame(transferId: 0), throwsFormatException);
    expect(
      () => DataFrame(transferId: 1, index: 0, payload: Uint8List(0)),
      throwsFormatException,
    );
    expect(
      () => StartFrame(
        transferId: 1,
        messageId: 'x' * (maxMessageIdBytes + 1),
        totalLength: 10,
        frameCount: 1,
        framePayloadSize: 10,
        messageCrc: 0,
      ),
      throwsFormatException,
    );
  });
}
