import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';

const sosId = '9f1c2a7b-e04d-4c1f-8a3b-6d5e2c1f0a9b';

/// An SOS JSON (Member 1 contract shape) padded to exactly [size] UTF-8
/// bytes. The padding uses 2-byte characters so frames split them mid-char.
Uint8List sosPayload(int size) {
  final sos = <String, Object?>{
    'id': sosId,
    'originDeviceId': '3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12',
    'createdAt': '2026-01-02T03:04:05.000Z',
    'category': 'Medical',
    'description': '',
    'peopleAffected': 1,
    'additionalInfo': null,
    'latitude': 18.52043,
    'longitude': 73.85674,
    'route': ['3f2b8c1e-9a4d-4f6b-8e2a-1c5d7b9e0f12'],
    'hopCount': 0,
    'maxHops': 10,
  };
  final pad = size - utf8.encode(jsonEncode(sos)).length;
  sos['description'] = 'é' * (pad ~/ 2) + 'x' * (pad % 2);
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(sos)));
  if (bytes.length != size) {
    throw StateError('padding produced ${bytes.length} bytes');
  }
  return bytes;
}

OutgoingTransfer outgoing(Uint8List message, {int payload = 180}) =>
    OutgoingTransfer(
      transferId: 0xC0FFEE,
      messageId: sosId,
      message: message,
      framePayloadSize: payload,
    );

/// The receiver as it would run on the phone: every frame crosses the "air"
/// as encoded bytes and is decoded on the other side.
IncomingTransfer receiverFor(OutgoingTransfer tx) =>
    IncomingTransfer(decodeFrame(encodeFrame(tx.start)) as StartFrame);

FrameOutcome deliver(IncomingTransfer rx, DataFrame frame) =>
    rx.add(decodeFrame(encodeFrame(frame)) as DataFrame);

void main() {
  group('dynamic frame sizing from the negotiated MTU', () {
    // DATA overhead is 15 bytes: header 7 + index 2 + length 2 + crc 4.
    final expected = {
      0: 5, // unknown/bogus MTU is treated as the 23-byte minimum
      23: 5,
      27: 9,
      64: 46,
      185: 167,
      247: 180, // capped by the configured 180
      517: 180,
    };
    expected.forEach((mtu, payload) {
      test('MTU $mtu -> $payload payload bytes', () {
        expect(
          dataPayloadSize(
            negotiatedMtu: mtu,
            configuredMaxPayload: TransferConfig.normalFramePayload,
          ),
          payload,
        );
      });
    });

    test('degraded and poor presets apply when the MTU allows them', () {
      expect(
        dataPayloadSize(
          negotiatedMtu: 247,
          configuredMaxPayload: TransferConfig.degradedFramePayload,
        ),
        100,
      );
      expect(
        dataPayloadSize(
          negotiatedMtu: 247,
          configuredMaxPayload: TransferConfig.poorFramePayload,
        ),
        50,
      );
      expect(
        dataPayloadSize(negotiatedMtu: 517, configuredMaxPayload: 1000),
        512 - 15,
      );
    });

    test('every DATA frame fits one write at each MTU; START fits from 63', () {
      final message = sosPayload(1128);
      for (final mtu in [23, 27, 64, 185, 247, 517]) {
        final size = dataPayloadSize(
          negotiatedMtu: mtu,
          configuredMaxPayload: TransferConfig.normalFramePayload,
        );
        final tx = outgoing(message, payload: size);
        for (final frame in tx.frames) {
          expect(
            encodeFrame(frame).length,
            lessThanOrEqualTo(maxWriteBytes(mtu)),
          );
        }
        // START with a UUID message ID is 60 bytes.
        expect(encodeFrame(tx.start).length, 60);
        expect(encodeFrame(tx.start).length <= maxWriteBytes(mtu), mtu >= 63);
      }
    });
  });

  group('SOS sizes from the audit, byte-for-byte', () {
    for (final entry in {375: 3, 531: 3, 1128: 7}.entries) {
      test('${entry.key}-byte SOS -> ${entry.value} frames of <=180 bytes', () {
        final message = sosPayload(entry.key);
        final tx = outgoing(message);
        expect(tx.frames, hasLength(entry.value));
        expect(
          tx.frames.last.payload.length,
          entry.key - 180 * (entry.value - 1),
        );

        final rx = receiverFor(tx);
        for (final frame in tx.frames) {
          expect(deliver(rx, frame), FrameOutcome.accepted);
        }
        expect(rx.assemble(), message);
        expect(utf8.decode(rx.assemble()), utf8.decode(message));
      });
    }

    test('1128-byte SOS reassembles at every MTU', () {
      final message = sosPayload(1128);
      for (final mtu in [23, 27, 64, 185, 247, 517]) {
        final tx = outgoing(
          message,
          payload: dataPayloadSize(
            negotiatedMtu: mtu,
            configuredMaxPayload: 180,
          ),
        );
        final rx = receiverFor(tx);
        for (final f in tx.frames) {
          deliver(rx, f);
        }
        expect(rx.assemble(), message, reason: 'MTU $mtu');
      }
    });
  });

  test('frames 1,2,3,6,7 arrive; only 4 and 5 are requested, then exact '
      'reconstruction', () {
    final message = sosPayload(1128);
    final tx = outgoing(message);
    expect(tx.frames, hasLength(7));
    final rx = receiverFor(tx);

    // Indices are 0-based: frames 4 and 5 are indices 3 and 4.
    for (final i in [0, 1, 2, 5, 6]) {
      deliver(rx, tx.frames[i]);
    }
    expect(rx.isComplete, isFalse);
    expect(() => rx.assemble(), throwsStateError); // never forward partial
    expect(rx.missingIndices, [3, 4]);

    // The NACK crosses the air too.
    final nack = decodeFrame(
      encodeFrame(
        NackFrame(transferId: tx.start.transferId, missing: rx.missingRanges()),
      ),
    ) as NackFrame;
    expect(nack.missing, [FrameRange(3, 2)]);

    final resent = tx.framesIn(nack.missing);
    expect(resent.map((f) => f.index), [3, 4]);
    for (final frame in resent) {
      expect(deliver(rx, frame), FrameOutcome.accepted);
    }
    expect(rx.receivedCount, 7);
    expect(rx.assemble(), message);
  });

  test('multiple scattered gaps, and NACK limited to what fits', () {
    final message = sosPayload(1128);
    final tx = outgoing(message, payload: 50); // 23 frames
    final rx = receiverFor(tx);
    for (final f in tx.frames.where((f) => f.index.isEven)) {
      deliver(rx, f);
    }
    expect(rx.missingRanges(), hasLength(11));
    expect(rx.missingRanges(maxRanges: 2), [
      FrameRange(1, 1),
      FrameRange(3, 1),
    ]);

    while (!rx.isComplete) {
      for (final f in tx.framesIn(rx.missingRanges(maxRanges: 2))) {
        deliver(rx, f);
      }
    }
    expect(rx.assemble(), message);
  });

  test('duplicate frames are ignored and change nothing', () {
    final tx = outgoing(sosPayload(531));
    final rx = receiverFor(tx);
    expect(deliver(rx, tx.frames[0]), FrameOutcome.accepted);
    expect(deliver(rx, tx.frames[0]), FrameOutcome.duplicate);
    expect(rx.receivedCount, 1);
  });

  test('a repeat with different bytes is rejected and the original kept', () {
    final message = sosPayload(531);
    final tx = outgoing(message);
    final rx = receiverFor(tx);
    deliver(rx, tx.frames[0]);
    final forged = Uint8List.fromList(tx.frames[0].payload)..[0] ^= 0xFF;
    expect(
      () => rx.add(DataFrame(transferId: 0xC0FFEE, index: 0, payload: forged)),
      throwsFormatException,
    );
    for (final f in tx.frames.skip(1)) {
      deliver(rx, f);
    }
    expect(rx.assemble(), message);
  });

  test('out-of-order delivery reassembles exactly', () {
    final message = sosPayload(1128);
    final tx = outgoing(message, payload: 50);
    final rx = receiverFor(tx);
    final shuffled = [...tx.frames]..shuffle(Random(42));
    for (final f in shuffled) {
      deliver(rx, f);
    }
    expect(rx.assemble(), message);
  });

  test('a corrupted frame is dropped, reported missing, then recovered', () {
    final message = sosPayload(1128);
    final tx = outgoing(message);
    final rx = receiverFor(tx);
    for (final frame in tx.frames) {
      final bytes = encodeFrame(frame);
      if (frame.index == 2) bytes[20] ^= 0x10; // radio corruption
      try {
        rx.add(decodeFrame(bytes) as DataFrame);
      } on FormatException {
        // Rejected frame: the receiver simply does not have it.
      }
    }
    expect(rx.missingIndices, [2]);
    for (final f in tx.framesIn(rx.missingRanges())) {
      deliver(rx, f);
    }
    expect(rx.assemble(), message);
  });

  test('message checksum mismatch discards the whole transfer', () {
    final message = sosPayload(375);
    final tx = outgoing(message);
    final rx = receiverFor(tx);
    // Each frame is individually valid, but one carries the wrong content.
    final wrong = Uint8List.fromList(tx.frames[1].payload)..[5] ^= 0x01;
    deliver(rx, tx.frames[0]);
    rx.add(DataFrame(transferId: 0xC0FFEE, index: 1, payload: wrong));
    deliver(rx, tx.frames[2]);
    expect(() => rx.assemble(), throwsFormatException);
    expect(rx.receivedCount, 0);
    expect(rx.missingIndices, [0, 1, 2]);

    for (final f in tx.frames) {
      deliver(rx, f);
    }
    expect(rx.assemble(), message);
  });

  test('disconnect after 3 of 7 frames resumes with only the missing 4 '
      '(in memory; persistence is Phase 4)', () {
    final message = sosPayload(1128);
    final tx = outgoing(message);
    final rx = receiverFor(tx);
    for (final f in tx.frames.take(3)) {
      deliver(rx, f);
    }

    // Reconnection: sender asks to resume; receiver answers with its gaps.
    final resume = decodeFrame(
      encodeFrame(ResumeFrame(transferId: tx.start.transferId)),
    );
    expect(resume.transferId, rx.start.transferId);
    expect(rx.missingRanges(), [FrameRange(3, 4)]);

    final resent = tx.framesIn(rx.missingRanges());
    expect(resent.map((f) => f.index), [3, 4, 5, 6]);
    for (final f in resent) {
      expect(deliver(rx, f), FrameOutcome.accepted);
    }
    expect(rx.assemble(), message);
  });

  test('a complete transfer received again stays complete and identical', () {
    final message = sosPayload(531);
    final tx = outgoing(message);
    final rx = receiverFor(tx);
    for (final f in tx.frames) {
      deliver(rx, f);
    }
    for (final f in tx.frames) {
      expect(deliver(rx, f), FrameOutcome.duplicate);
    }
    expect(rx.assemble(), message);
  });

  group('invalid frames for a transfer are rejected', () {
    final tx = outgoing(sosPayload(1128));

    test('frame from another transfer', () {
      final rx = receiverFor(tx);
      expect(
        () => rx.add(
          DataFrame(transferId: 1, index: 0, payload: tx.frames[0].payload),
        ),
        throwsFormatException,
      );
    });

    test('index beyond the frame count', () {
      final rx = receiverFor(tx);
      expect(
        () => rx.add(
          DataFrame(transferId: 0xC0FFEE, index: 7, payload: Uint8List(48)),
        ),
        throwsFormatException,
      );
    });

    test('wrong payload length (short middle frame, long last frame)', () {
      final rx = receiverFor(tx);
      expect(
        () => rx.add(
          DataFrame(transferId: 0xC0FFEE, index: 0, payload: Uint8List(179)),
        ),
        throwsFormatException,
      );
      expect(
        () => rx.add(
          DataFrame(transferId: 0xC0FFEE, index: 6, payload: Uint8List(49)),
        ),
        throwsFormatException,
      );
      expect(rx.receivedCount, 0);
    });

    test('NACK range outside the transfer', () {
      expect(() => tx.framesIn([FrameRange(5, 3)]), throwsFormatException);
    });
  });

  group('size limits', () {
    test('incoming START over the message or frame limit is refused', () {
      StartFrame start(int length, int size) => StartFrame(
        transferId: 1,
        messageId: sosId,
        totalLength: length,
        frameCount: (length + size - 1) ~/ size,
        framePayloadSize: size,
        messageCrc: 0,
      );
      expect(() => IncomingTransfer(start(4097, 180)), throwsFormatException);
      expect(() => IncomingTransfer(start(4096, 2)), throwsFormatException);
      expect(() => IncomingTransfer(start(1000, 600)), throwsFormatException);
      expect(IncomingTransfer(start(4096, 180)).missingIndices, hasLength(23));
    });

    test('outgoing message that is empty or too large is refused', () {
      expect(() => outgoing(Uint8List(0)), throwsArgumentError);
      expect(() => outgoing(Uint8List(4097)), throwsArgumentError);
      expect(() => outgoing(Uint8List(4096), payload: 2), throwsArgumentError);
    });
  });
}
