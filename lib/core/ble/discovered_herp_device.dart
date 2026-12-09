import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../device/device_identity.dart';
import 'ble_constants.dart';

/// Encodes and decodes HERP's compact BLE scan-response discovery token.
///
/// Because a full 16-byte UUID v4 cannot fit alongside a 128-bit service UUID in
/// a legacy 31-byte Android BLE packet, the scan response carries an 11-byte
/// `serviceData` payload (`'HP' + 0x01 + first 8 bytes of UUID v4`). Full
/// node-ID verification happens over GATT before a peer is confirmed.
class HerpDiscoveryCodec {
  HerpDiscoveryCodec._();

  /// Encodes [nodeId] (a UUID v4) into an 11-byte scan-response payload.
  static Uint8List encodeDiscoveryPayload(String nodeId) {
    final normalized = nodeId.trim().toLowerCase();
    if (!isUuid(normalized)) {
      throw ArgumentError.value(nodeId, 'nodeId', 'Expected a valid UUID v4.');
    }

    final hex = normalized.replaceAll('-', '');
    final bytes = Uint8List(BleConstants.discoveryPayloadLength);
    for (var i = 0; i < BleConstants.discoveryMagicBytes.length; i++) {
      bytes[i] = BleConstants.discoveryMagicBytes[i];
    }

    final offset = BleConstants.discoveryMagicBytes.length;
    for (var i = 0; i < BleConstants.discoveryTokenByteLength; i++) {
      final byteHex = hex.substring(i * 2, i * 2 + 2);
      bytes[offset + i] = int.parse(byteHex, radix: 16);
    }
    return bytes;
  }

  /// Extracts the 16-char lowercase hex prefix from a scan-response payload,
  /// or returns `null` if the payload is not a valid HERP discovery token.
  static String? decodeTokenPrefixHex(List<int> payload) {
    if (payload.length != BleConstants.discoveryPayloadLength) {
      return null;
    }

    for (var i = 0; i < BleConstants.discoveryMagicBytes.length; i++) {
      if (payload[i] != BleConstants.discoveryMagicBytes[i]) {
        return null;
      }
    }

    final buffer = StringBuffer();
    for (
      var i = BleConstants.discoveryMagicBytes.length;
      i < payload.length;
      i++
    ) {
      final byte = payload[i];
      if (byte < 0 || byte > 255) return null;
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// Returns `true` when [nodeId] starts with the decoded [prefixHex].
  static bool nodeIdMatchesPrefix(String nodeId, String prefixHex) {
    final normalized = nodeId.trim().toLowerCase();
    if (!isUuid(normalized)) return false;
    final cleanPrefix = prefixHex.trim().toLowerCase();
    if (cleanPrefix.length != BleConstants.discoveryTokenByteLength * 2) {
      return false;
    }
    return normalized.replaceAll('-', '').startsWith(cleanPrefix);
  }

  /// Returns a compact display identifier derived from the persistent [nodeId].
  static String formatShortNodeId(String nodeId) {
    final trimmed = nodeId.trim();
    if (trimmed.length >= 8) {
      return 'HERP-${trimmed.substring(0, 8).toUpperCase()}';
    }
    return 'HERP-${trimmed.toUpperCase()}';
  }
}

/// Represents a verified nearby HERP peer discovered over BLE.
///
/// Peers are deduplicated and tracked by [nodeId] (from
/// `PersistentDeviceIdentityProvider`), never by rotating BLE [remoteId].
class DiscoveredHerpDevice {
  const DiscoveredHerpDevice({
    required this.nodeId,
    required this.remoteId,
    required this.rssi,
    required this.firstSeen,
    required this.lastSeen,
    this.device,
    this.advertisedName,
    this.tokenPrefixHex,
  });

  /// Verified persistent HERP UUID v4 node ID.
  final String nodeId;

  /// Latest `flutter_blue_plus` device handle for Member 3 connections.
  final BluetoothDevice? device;

  /// Most recently observed Bluetooth MAC / remote ID (may rotate over time).
  final String remoteId;

  /// Optional advertised or platform name, if provided.
  final String? advertisedName;

  /// Compact 16-hex-char prefix observed in scan response, if present.
  final String? tokenPrefixHex;

  /// Most recent signal strength in dBm.
  final int rssi;

  /// Timestamp when this peer was first verified in the current scan session.
  final DateTime firstSeen;

  /// Timestamp of the most recent valid advertisement from this peer.
  final DateTime lastSeen;

  /// Short human-friendly identifier based on the persistent [nodeId].
  String get shortNodeId => HerpDiscoveryCodec.formatShortNodeId(nodeId);

  DiscoveredHerpDevice copyWith({
    BluetoothDevice? device,
    String? remoteId,
    String? advertisedName,
    String? tokenPrefixHex,
    int? rssi,
    DateTime? firstSeen,
    DateTime? lastSeen,
  }) {
    return DiscoveredHerpDevice(
      nodeId: nodeId,
      device: device ?? this.device,
      remoteId: remoteId ?? this.remoteId,
      advertisedName: advertisedName ?? this.advertisedName,
      tokenPrefixHex: tokenPrefixHex ?? this.tokenPrefixHex,
      rssi: rssi ?? this.rssi,
      firstSeen: firstSeen ?? this.firstSeen,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }
}
