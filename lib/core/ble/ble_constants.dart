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
