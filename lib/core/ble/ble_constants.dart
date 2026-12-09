import 'dart:async';

import 'package:flutter/services.dart';

class BleConstants {
  BleConstants._();

  // Development UUID for identifying HERP BLE services.
  // The advertising device must use this same UUID.
  static const String herpServiceUuid = '7d2f3a10-6b84-4c91-a2e7-5f0d8b3c1001';

  /// Characteristic a sender writes protocol frames to. The Nordic UART RX
  /// UUID, flutter_ble_peripheral's default, served under the HERP service.
  static const String rxCharacteristicUuid =
      '6e400002-b5a3-f393-e0a9-e50e24dcca9e';

  /// Characteristic the receiver notifies replies on (Nordic UART TX).
  static const String txCharacteristicUuid =
      '6e400003-b5a3-f393-e0a9-e50e24dcca9e';

  /// TEST-ONLY: 0xFFFF is the Bluetooth SIG company ID reserved for internal
  /// testing and must not ship. Production needs an assigned company ID or
  /// another discovery scheme. Its manufacturer data in the scan response is
  /// this phone's 16-byte HERP node ID.
  static const int nodeIdManufacturerId = 0xFFFF;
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
