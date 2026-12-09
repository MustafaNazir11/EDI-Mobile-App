import 'dart:typed_data';

import 'package:herp_mobile/core/ble/ble_frame.dart';
import 'package:herp_mobile/core/ble/ble_transfer.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Limits on incomplete incoming transfers.
///
/// Payload storage is bounded by [maxTransfers] x
/// `TransferConfig.maxMessageBytes` (16 x 4 KB = 64 KB of frame payload).
/// That bounds partial-transfer payloads only; it is not a limit on the size
/// of the SQLite database.
class PartialTransferLimits {
  const PartialTransferLimits({
    this.maxTransfers = 16,
    this.activeProtection = const Duration(seconds: 15),
    this.idleExpiry = const Duration(minutes: 30),
  });

  final int maxTransfers;

  /// A transfer updated within this window is never evicted. Prototype
  /// policy: it is longer than every sender timeout, and a sender whose
  /// transfer is evicted anyway recovers by restarting from START.
  final Duration activeProtection;

  /// Transfers idle longer than this are removed by [PartialTransferStore.purge].
  final Duration idleExpiry;
}

enum BeginResult {
  /// New transfer stored.
  created,

  /// Same transfer ID and same message and frame size: frames are kept.
  resumed,

  /// Same message re-split with another frame size: old frames dropped.
  reset,

  /// The transfer ID is held by a different message.
  collision,

  /// At [PartialTransferLimits.maxTransfers] and nothing may be evicted.
  full,
}

enum FrameStoreResult {
  stored,
  duplicate,

  /// Wrong index or length for this transfer, or different bytes for a frame
  /// already stored.
  invalid,

  /// No partial transfer with this ID (never started, evicted or expired).
  unknownTransfer,
}

/// Receiver-side storage of incomplete transfers and the hand-off of a
/// completed SOS to durable storage. Every method is atomic: when it throws,
/// nothing has changed.
abstract interface class PartialTransferStore {
  /// Whether [sosId] is already stored, or was seen and expired.
  Future<bool> isSosKnown(String sosId);

  /// Starts or re-joins the transfer announced by [start]. May evict the
  /// least recently updated transfer that is not under active protection.
  Future<BeginResult> begin(StartFrame start, DateTime now);

  Future<FrameStoreResult> addFrame(DataFrame frame, DateTime now);

  /// A fresh copy of the stored frames, or null for an unknown transfer.
  Future<IncomingTransfer?> load(int transferId);

  Future<void> discard(int transferId);

  /// Removes every partial transfer of [sosId].
  Future<void> discardSos(String sosId);

  /// In one step: stores [sos] unless it is already known, and removes every
  /// partial transfer of `sos.id`. Returns true if the SOS was newly stored.
  Future<bool> complete(SosMessage sos);

  /// Removes transfers idle longer than the idle expiry. Returns the count.
  Future<int> purge(DateTime now);
}

class _Partial {
  _Partial(this.start, this.updatedAt);

  final StartFrame start;
  final Map<int, Uint8List> frames = {};
  DateTime updatedAt;
}

/// Phase 2a store. Nothing survives a restart; SQLite replaces it in 2b.
class InMemoryPartialTransferStore implements PartialTransferStore {
  InMemoryPartialTransferStore({
    this.limits = const PartialTransferLimits(),
    Iterable<String> seenSosIds = const [],
  }) : seenSosIds = {...seenSosIds};

  final PartialTransferLimits limits;

  /// Stand-in for the `sos` table.
  final Map<String, SosMessage> storedSos = {};

  /// Stand-in for the `seen_ids` table.
  final Set<String> seenSosIds;

  final Map<int, _Partial> _partials = {};

  int get partialCount => _partials.length;

  @override
  Future<bool> isSosKnown(String sosId) async =>
      storedSos.containsKey(sosId) || seenSosIds.contains(sosId);

  @override
  Future<BeginResult> begin(StartFrame start, DateTime now) async {
    final existing = _partials[start.transferId];
    if (existing != null) {
      final old = existing.start;
      if (old.messageId != start.messageId ||
          old.totalLength != start.totalLength ||
          old.messageCrc != start.messageCrc) {
        return BeginResult.collision;
      }
      if (old.framePayloadSize == start.framePayloadSize) {
        existing.updatedAt = now;
        return BeginResult.resumed;
      }
      _partials[start.transferId] = _Partial(start, now);
      return BeginResult.reset;
    }
    if (_partials.length >= limits.maxTransfers && !_evictOne(now)) {
      return BeginResult.full;
    }
    _partials[start.transferId] = _Partial(start, now);
    return BeginResult.created;
  }

  bool _evictOne(DateTime now) {
    final cutoff = now.subtract(limits.activeProtection);
    MapEntry<int, _Partial>? oldest;
    for (final entry in _partials.entries) {
      if (!entry.value.updatedAt.isBefore(cutoff)) continue;
      if (oldest == null ||
          entry.value.updatedAt.isBefore(oldest.value.updatedAt)) {
        oldest = entry;
      }
    }
    if (oldest == null) return false;
    _partials.remove(oldest.key);
    return true;
  }

  @override
  Future<FrameStoreResult> addFrame(DataFrame frame, DateTime now) async {
    final partial = _partials[frame.transferId];
    if (partial == null) return FrameStoreResult.unknownTransfer;
    final start = partial.start;
    final expectedLength = frame.index == start.frameCount - 1
        ? start.totalLength - start.framePayloadSize * (start.frameCount - 1)
        : start.framePayloadSize;
    if (frame.index >= start.frameCount ||
        frame.payload.length != expectedLength) {
      return FrameStoreResult.invalid;
    }
    final existing = partial.frames[frame.index];
    if (existing != null) {
      for (var i = 0; i < existing.length; i++) {
        if (existing[i] != frame.payload[i]) return FrameStoreResult.invalid;
      }
      return FrameStoreResult.duplicate;
    }
    partial.frames[frame.index] = Uint8List.fromList(frame.payload);
    partial.updatedAt = now;
    return FrameStoreResult.stored;
  }

  @override
  Future<IncomingTransfer?> load(int transferId) async {
    final partial = _partials[transferId];
    if (partial == null) return null;
    final start = partial.start;
    // Limits were enforced when the transfer was accepted.
    final incoming = IncomingTransfer(
      start,
      config: TransferConfig(
        maxMessageBytes: start.totalLength,
        maxFrameCount: start.frameCount,
      ),
    );
    for (final entry in partial.frames.entries) {
      incoming.add(
        DataFrame(
          transferId: transferId,
          index: entry.key,
          payload: entry.value,
        ),
      );
    }
    return incoming;
  }

  @override
  Future<void> discard(int transferId) async => _partials.remove(transferId);

  @override
  Future<void> discardSos(String sosId) async =>
      _partials.removeWhere((_, p) => p.start.messageId == sosId);

  @override
  Future<bool> complete(SosMessage sos) async {
    final known = await isSosKnown(sos.id);
    if (!known) storedSos[sos.id] = sos;
    await discardSos(sos.id);
    return !known;
  }

  @override
  Future<int> purge(DateTime now) async {
    final cutoff = now.subtract(limits.idleExpiry);
    final before = _partials.length;
    _partials.removeWhere((_, p) => p.updatedAt.isBefore(cutoff));
    return before - _partials.length;
  }
}
