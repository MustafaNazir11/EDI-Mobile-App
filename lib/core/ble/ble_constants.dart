import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';

/// Centralized BLE constants, UUIDs, advertising parameters, and scan lifecycle
/// configuration for HERP Member 2 discovery and Member 3 GATT transport.
class BleConstants {
  BleConstants._();

  /// Primary HERP BLE GATT & advertising service UUID.
  static const String herpServiceUuid = '7d2f3a10-6b84-4c91-a2e7-5f0d8b3c1001';

  /// HERP GATT characteristic UUID used to serve and verify the peer's
  /// persistent UUID v4 node ID (`PersistentDeviceIdentityProvider.shared`).
  static const String nodeIdentityCharacteristicUuid =
      '7d2f3a10-6b84-4c91-a2e7-5f0d8b3c1002';

  /// GATT characteristic UUID used for peripheral-to-central notifications.
  static const String sosTxCharacteristicUuid = defaultTxCharacteristicUuid;

  /// GATT characteristic UUID used by Member 3 (`BleConnectionService`) to
  /// write SOS payloads to a receiving HERP device.
  static const String sosRxCharacteristicUuid = defaultRxCharacteristicUuid;

  /// Magic header + protocol version (`'HP'` + `0x01`) prefixed to the compact
  /// discovery token inside BLE scan response service data.
  static const List<int> discoveryMagicBytes = <int>[0x48, 0x50, 0x01];

  /// Number of leading UUID bytes included in the compact scan-response token.
  ///
  /// Android's 128-bit `serviceData` AD record adds 18 bytes of overhead
  /// (1 len + 1 type + 16 UUID). Adding 3 magic bytes + 8 token bytes = 29 bytes,
  /// fitting within Android's 31-byte legacy scan response packet.
  static const int discoveryTokenByteLength = 8;

  /// Total byte length of the scan-response discovery payload.
  static const int discoveryPayloadLength = 11;

  /// Short local name used on platforms that advertise a custom local name.
  /// On Android legacy packets, `includeDeviceName` is omitted so long adapter
  /// names never overflow the 31-byte limit.
  static const String shortAdvertisedName = 'HERP';

  /// Default duration after which a peer with no fresh advertisements is
  /// considered stale and removed from the active nearby-devices list.
  static const Duration defaultStaleDeviceTimeout = Duration(seconds: 30);

  /// Interval at which stale peer pruning runs while discovery is active.
  static const Duration staleCleanupInterval = Duration(seconds: 5);

  /// Process every advertisement from matching HERP devices while scanning
  /// continuously so `lastSeen` and RSSI stay fresh.
  static const int scanContinuousDivisor = 1;

  /// Maximum wait when connecting to verify a newly seen peer's full node ID.
  static const Duration gattVerificationTimeout = Duration(seconds: 10);

  /// Cooldown before retrying GATT node-ID verification on the same `remoteId`
  /// after a transient connection/read failure.
  static const Duration verificationRetryCooldown = Duration(seconds: 15);

  /// Delay before restarting scan/advertising after Bluetooth turns back ON.
  static const Duration bluetoothRecoveryDelay = Duration(milliseconds: 800);

  /// Delay before retrying scan after an unexpected scan error.
  static const Duration scanErrorRetryDelay = Duration(seconds: 3);

  /// Maximum consecutive automatic scan restarts on transient errors.
  static const int maxScanErrorRetries = 3;
}

/// Converts raw BLE/platform exceptions into concise user-facing messages
/// without exposing Java exceptions or stack traces.
class BleErrorFormatter {
  BleErrorFormatter._();

  static String format(
    Object error, {
    required String fallback,
    bool isAdvertising = false,
  }) {
    if (error is PlatformException) {
      final combined =
          '${error.code} ${error.message ?? ''} ${error.details ?? ''} ${error.stacktrace ?? ''}'
              .toLowerCase();

      if (combined.contains('advertise_failed_feature_unsupported') ||
          combined.contains('unsupported')) {
        return 'BLE advertising is not supported on this device.';
      }
      if (combined.contains('advertise_failed_data_too_large')) {
        return 'BLE advertising data exceeded the packet limit. Please restart advertising and try again.';
      }
      if (combined.contains('advertise_failed_too_many_advertisers')) {
        return 'Too many BLE advertisers are active on this device. Close other Bluetooth apps and try again.';
      }
      if (combined.contains('advertise_failed_already_started')) {
        return 'BLE advertising is already active.';
      }
      if (combined.contains('nullpointerexception') ||
          combined.contains('advertise_failed_internal_error')) {
        return isAdvertising
            ? 'BLE advertising could not be started on this device. Please check Bluetooth and try again.'
            : fallback;
      }
      if (combined.contains('securityexception') ||
          combined.contains('permission') ||
          combined.contains('unauthorized') ||
          combined.contains('denied')) {
        return 'Required Bluetooth permissions are missing. Please grant Nearby Devices permissions and try again.';
      }
      if (combined.contains('location')) {
        return 'Location Services are turned off. Please enable Location and try again.';
      }
      if (combined.contains('bluetooth') &&
          (combined.contains('off') ||
              combined.contains('disabled') ||
              combined.contains('turnedoff'))) {
        return 'Bluetooth is turned off. Please enable Bluetooth and try again.';
      }
      return fallback;
    }

    if (error is TimeoutException) {
      return 'The Bluetooth operation timed out. Please try again.';
    }

    var text = error.toString().trim();
    for (final prefix in const ['Exception: ', 'StateError: ', 'Bad state: ']) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
      }
    }

    final lower = text.toLowerCase();
    final looksTechnical =
        text.isEmpty ||
        text.contains('\n') ||
        text.length > 160 ||
        lower.contains('platformexception(') ||
        lower.contains('java.') ||
        lower.contains('kotlin.') ||
        lower.contains('nullpointerexception') ||
        lower.contains('#0 ');

    return looksTechnical ? fallback : text;
  }
}
