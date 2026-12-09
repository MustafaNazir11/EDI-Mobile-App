import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../../../core/ble/ble_advertise_service.dart';
import '../../../core/ble/ble_connection_service.dart';
import '../../../core/ble/ble_constants.dart';
import '../../../core/ble/ble_permissions.dart';
import '../../../core/ble/ble_scan_service.dart';
import '../../../core/ble/discovered_herp_device.dart';
import '../../../core/device/device_identity.dart';
import '../../../core/location/location_service.dart';
import '../../sos/models/sos_message.dart';
import '../../sos/services/sos_creation_service.dart';

class NearbyDevicesScreen extends StatefulWidget {
  const NearbyDevicesScreen({
    super.key,
    this.scanService,
    this.advertiseService,
    this.connectionService,
    this.locationService,
    this.creationService,
    this.permissions,
    this.deviceIdentity,
    this.autoStartRelay = true,
  });

  final BleScanService? scanService;
  final BleAdvertiseService? advertiseService;
  final BleConnectionService? connectionService;
  final LocationService? locationService;
  final SosCreationService? creationService;
  final BlePermissions? permissions;
  final DeviceIdentityProvider? deviceIdentity;
  final bool autoStartRelay;

  @override
  State<NearbyDevicesScreen> createState() => _NearbyDevicesScreenState();
}

class _NearbyDevicesScreenState extends State<NearbyDevicesScreen> {
  late final BlePermissions _permissions =
      widget.permissions ?? BlePermissions();
  late final DeviceIdentityProvider _nodeIdentity =
      widget.deviceIdentity ?? PersistentDeviceIdentityProvider.shared;
  late final BleScanService _bleService =
      widget.scanService ??
      BleScanService(permissions: _permissions, deviceIdentity: _nodeIdentity);
  late final BleAdvertiseService _advertiseService =
      widget.advertiseService ??
      BleAdvertiseService(
        permissions: _permissions,
        deviceIdentity: _nodeIdentity,
      );
  late final BleConnectionService _connectionService =
      widget.connectionService ?? BleConnectionService();
  late final LocationService _locationService =
      widget.locationService ?? LocationService();
  late final SosCreationService _creationService =
      widget.creationService ??
      SosCreationService(
        locationService: _locationService,
        deviceIdentity: _nodeIdentity,
      );

  late final bool _shouldDisposeScanService = widget.scanService == null;
  late final bool _shouldDisposeAdvertiseService =
      widget.advertiseService == null;

  final Set<String> _handledSosIds = {};
  final Set<String> _relayingSosIds = {};

  StreamSubscription<Uint8List>? _receivedDataSubscription;
  StreamSubscription<List<DiscoveredHerpDevice>>? _peersSubscription;
  StreamSubscription<BleDiscoveryState>? _discoveryStateSubscription;
  StreamSubscription<BleAdvertiseStatus>? _advertiseStatusSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterSubscription;

  List<DiscoveredHerpDevice> _peers = const [];
  late BleDiscoveryState _discoveryState = _bleService.currentState;
  late BleAdvertiseStatus _advertiseStatus = _advertiseService.currentStatus;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;

  String? _localNodeId;
  String? _permissionRationale;
  BlePermissionResult? _lastPermissionResult;
  String? _receivedMessage;
  String? _transferStatus;
  String? _sendingNodeId;
  String? _scanError;
  String? _advertiseUiError;
  bool _isStartingScan = false;
  bool _isAdvertisingBusy = false;

  String? _locationMessage;
  bool _gettingLocation = false;

  @override
  void initState() {
    super.initState();

    _peers = _bleService.currentPeers;
    _adapterState = _discoveryState.adapterState;

    _peersSubscription = _bleService.peersStream.listen((peers) {
      if (!mounted) return;
      setState(() {
        _peers = peers;
      });
    });

    _discoveryStateSubscription = _bleService.stateStream.listen((state) {
      if (!mounted) return;
      setState(() {
        _discoveryState = state;
        _adapterState = state.adapterState;
        if (state.status == BleDiscoveryStatus.error) {
          _scanError = state.errorMessage;
        } else {
          _scanError = null;
        }
      });
    });

    _advertiseStatusSubscription = _advertiseService.statusStream.listen((
      status,
    ) {
      if (!mounted) return;
      setState(() {
        _advertiseStatus = status;
        _advertiseUiError = null;
      });
    });

    _adapterSubscription = _bleService.adapterState.listen((state) {
      if (!mounted) return;
      setState(() => _adapterState = state);
    });

    _receivedDataSubscription = _advertiseService.receivedData.listen(
      _handleIncomingSos,
    );

    unawaited(_loadIdentityAndRationale());
    if (widget.autoStartRelay) {
      unawaited(_startRelayMode());
    }
  }

  Future<void> _loadIdentityAndRationale() async {
    final nodeId = await _nodeIdentity.getDeviceId();
    final rationale = await _permissions.getPermissionRationale();
    if (!mounted) return;
    setState(() {
      _localNodeId = nodeId;
      _permissionRationale = rationale;
    });
  }

  Future<void> _handleIncomingSos(Uint8List data) async {
    try {
      final rawMessage = utf8.decode(data);
      final sos = SosMessage.decode(rawMessage);

      // Handle each SOS only once during this app session.
      if (!_handledSosIds.add(sos.id)) return;

      if (!mounted) return;

      setState(() {
        _receivedMessage =
            'SOS received!\n'
            'ID: ${sos.id}\n'
            'Origin: ${sos.originDeviceId}\n'
            'Category: ${sos.category ?? "Unknown"}\n'
            'Description: ${sos.description ?? "None"}\n'
            'Hops: ${sos.hopCount}\n'
            'Latitude: ${sos.latitude ?? "Unavailable"}\n'
            'Longitude: ${sos.longitude ?? "Unavailable"}';
      });

      debugPrint('HERP received SOS: ${sos.id}');

      // Forward without waiting for the UI or requiring a button tap.
      await _forwardSos(sos);
    } catch (e) {
      debugPrint('HERP received invalid SOS data: $e');
    }
  }

  Future<void> _forwardSos(SosMessage sos) async {
    if (!_relayingSosIds.add(sos.id)) return;

    try {
      final relayDeviceId = await _nodeIdentity.getDeviceId();

      // Prevent this relay (or the origin) from appearing twice in the route.
      if (sos.hasVisited(relayDeviceId)) return;

      if (!sos.canForward) {
        debugPrint('HERP: maximum SOS hops reached: ${sos.id}');
        return;
      }

      final forwardedSos = sos.forwardedBy(relayDeviceId);

      // Copy verified peers because discovery may update while sending.
      final nearbyPeers = List<DiscoveredHerpDevice>.from(_peers);

      for (final peer in nearbyPeers) {
        if (!mounted) break;

        // Route entries are persistent HERP node IDs, never MAC addresses.
        if (forwardedSos.hasVisited(peer.nodeId)) continue;
        final device = peer.device;
        if (device == null) continue;

        final status = await _connectionService.sendSosMessage(
          device,
          forwardedSos,
        );

        debugPrint(
          'HERP relay ${sos.id} -> ${peer.nodeId} (${peer.remoteId}): $status',
        );
      }
    } catch (e) {
      debugPrint('HERP forwarding failed for ${sos.id}: $e');
    } finally {
      _relayingSosIds.remove(sos.id);
    }
  }

  Future<bool> _ensureBlePermissions() async {
    final result = await _permissions.ensurePermissions();
    final rationale = await _permissions.getPermissionRationale();
    if (!mounted) return false;
    setState(() {
      _lastPermissionResult = result;
      _permissionRationale = rationale;
    });
    return result.isGranted;
  }

  Future<void> _startAdvertising() async {
    setState(() {
      _isAdvertisingBusy = true;
      _advertiseUiError = null;
    });

    try {
      final granted = await _ensureBlePermissions();
      if (!mounted) return;
      if (!granted) {
        setState(() {
          _advertiseUiError =
              _lastPermissionResult?.message ??
              'Required Bluetooth permissions were not granted.';
        });
        return;
      }
      await _advertiseService.startAdvertising();
    } catch (error) {
      debugPrint('HERP UI advertising start error: $error');
      if (!mounted) return;
      setState(() {
        _advertiseUiError = BleErrorFormatter.format(
          error,
          isAdvertising: true,
          fallback: 'BLE advertising could not be started. Please check Bluetooth and required permissions, then try again.',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _isAdvertisingBusy = false);
      }
    }
  }

  Future<void> _stopAdvertising() async {
    setState(() {
      _advertiseUiError = null;
    });
    try {
      await _advertiseService.stopAdvertising();
    } catch (error) {
      debugPrint('HERP UI advertising stop error: $error');
      if (!mounted) return;
      setState(() {
        _advertiseUiError = BleErrorFormatter.format(
          error,
          isAdvertising: true,
          fallback: 'Could not stop BLE advertising cleanly. Please try again.',
        );
      });
    }
  }

  Future<void> _startScan() async {
    setState(() {
      _scanError = null;
      _isStartingScan = true;
    });

    try {
      final granted = await _ensureBlePermissions();
      if (!granted) {
        return;
      }
      await _bleService.startScan();
    } catch (error) {
      debugPrint('HERP UI scan start error: $error');
      if (mounted) {
        final status = _bleService.currentState.status;
        final handledByStatus =
            status == BleDiscoveryStatus.pausedBluetoothOff ||
            status == BleDiscoveryStatus.permissionDenied ||
            status == BleDiscoveryStatus.locationServiceDisabled;
        setState(() {
          _scanError = handledByStatus
              ? null
              : BleErrorFormatter.format(
                  error,
                  fallback: 'BLE scanning could not be started. Please check Bluetooth and permissions, then try again.',
                );
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isStartingScan = false);
      }
    }
  }

  Future<void> _stopScan() async {
    setState(() {
      _scanError = null;
    });
    try {
      await _bleService.stopScan();
    } catch (error) {
      debugPrint('HERP UI scan stop error: $error');
      if (mounted) {
        setState(() {
          _scanError = BleErrorFormatter.format(
            error,
            fallback: 'Could not stop BLE scanning cleanly. Please try again.',
          );
        });
      }
    }
  }

  Future<void> _startRelayMode() async {
    final granted = await _ensureBlePermissions();
    if (!mounted) return;
    if (!granted) {
      return;
    }

    await _startAdvertising();
    if (!mounted) return;
    await _startScan();
  }

  Future<void> _sendTestMessage(DiscoveredHerpDevice peer) async {
    final device = peer.device;
    if (device == null) {
      setState(() {
        _transferStatus =
            '${peer.shortNodeId}: No BLE device handle available.';
      });
      return;
    }

    setState(() {
      _sendingNodeId = peer.nodeId;
      _transferStatus = null;
    });

    try {
      // Location is optional; the SOS is created even when GPS is unavailable.
      final created = await _creationService.createSos(
        category: 'Test',
        description: 'Test SOS sent from Nearby Devices',
      );
      final sos = created.sos;

      _handledSosIds.add(sos.id);

      final message = await _connectionService.sendSosMessage(device, sos);

      if (!mounted) return;

      setState(() {
        _transferStatus = '${peer.shortNodeId}: $message';
      });
    } catch (error) {
      debugPrint('HERP SOS transfer error: $error');
      if (!mounted) return;

      setState(() {
        _transferStatus = BleErrorFormatter.format(
          error,
          fallback:
              'SOS transfer failed. Please check Bluetooth and try again.',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _sendingNodeId = null);
      }
    }
  }

  Future<void> _getLocation() async {
    setState(() {
      _gettingLocation = true;
      _locationMessage = null;
    });

    try {
      final location = await _locationService.getCurrentLocation();

      if (!mounted) return;

      setState(() {
        _locationMessage =
            'Latitude: ${location.latitude}\n'
            'Longitude: ${location.longitude}';
      });
    } catch (e) {
      debugPrint('HERP location error: $e');
      if (!mounted) return;

      setState(() {
        _locationMessage = BleErrorFormatter.format(
          e,
          fallback: 'Could not get GPS location. Please try again.',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _gettingLocation = false);
      }
    }
  }

  @override
  void dispose() {
    _peersSubscription?.cancel();
    _discoveryStateSubscription?.cancel();
    _advertiseStatusSubscription?.cancel();
    _adapterSubscription?.cancel();
    _receivedDataSubscription?.cancel();
    if (_shouldDisposeScanService) {
      unawaited(_bleService.dispose());
    } else {
      unawaited(_bleService.stopScan());
    }
    if (_shouldDisposeAdvertiseService) {
      unawaited(_advertiseService.dispose());
    } else {
      unawaited(_advertiseService.stopAdvertising());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bluetoothOn = _adapterState == BluetoothAdapterState.on;
    final isScanning = _discoveryState.isScanning;
    final isAdvertising = _advertiseStatus.isAdvertising;
    final permissionBlocked =
        _lastPermissionResult != null && !_lastPermissionResult!.isGranted;

    return Scaffold(
      appBar: AppBar(title: const Text('Nearby HERP Devices')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: Icon(
                bluetoothOn ? Icons.bluetooth : Icons.bluetooth_disabled,
              ),
              title: Text(
                bluetoothOn ? 'Bluetooth is enabled' : 'Bluetooth is not ready',
              ),
              subtitle: Text(
                _localNodeId == null
                    ? 'Discovery works locally without internet.'
                    : 'This node: ${HerpDiscoveryCodec.formatShortNodeId(_localNodeId!)}',
              ),
            ),
          ),
          if (permissionBlocked) ...[
            const SizedBox(height: 12),
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _lastPermissionResult?.state ==
                              BlePermissionState.locationServiceDisabled
                          ? 'Location Services Required'
                          : 'Bluetooth Permission Required',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _lastPermissionResult?.message ??
                          _permissionRationale ??
                          'HERP needs Bluetooth permissions to discover peers.',
                    ),
                    if (_permissionRationale != null &&
                        _lastPermissionResult?.message != null) ...[
                      const SizedBox(height: 6),
                      Text(
                        _permissionRationale!,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      children: [
                        FilledButton(
                          onPressed: _startRelayMode,
                          child: const Text('Grant Permissions'),
                        ),
                        if (_lastPermissionResult?.state ==
                            BlePermissionState.permanentlyDenied)
                          OutlinedButton(
                            onPressed: _permissions.openSettings,
                            child: const Text('Open App Settings'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'SOS Location',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: _gettingLocation ? null : _getLocation,
                    icon: const Icon(Icons.my_location),
                    label: Text(
                      _gettingLocation
                          ? 'Getting location...'
                          : 'Get GPS location',
                    ),
                  ),
                  if (_locationMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(_locationMessage!),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _isStartingScan || isScanning ? null : _startScan,
                  icon: const Icon(Icons.search),
                  label: const Text('Start scan'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed:
                      isScanning ||
                          _discoveryState.status == BleDiscoveryStatus.error ||
                          _discoveryState.status == BleDiscoveryStatus.starting
                      ? _stopScan
                      : null,
                  icon: const Icon(Icons.stop),
                  label: const Text('Stop scan'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _isAdvertisingBusy || isAdvertising
                      ? null
                      : _startAdvertising,
                  icon: const Icon(Icons.bluetooth_searching),
                  label: const Text('Start Advertising'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: isAdvertising ? _stopAdvertising : null,
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('Stop Advertising'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Discovery: ${_discoveryLabel(_discoveryState.status)}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  if (_discoverySubtitle(isScanning) case final discText?) ...[
                    const SizedBox(height: 2),
                    Text(
                      discText,
                      style: _isDiscoveryError()
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 6),
                  Text(
                    'Advertising: ${_advertisingStatusLabel(_advertiseStatus)}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  if (_advertisingSubtitle(_advertiseStatus)
                      case final advText?) ...[
                    const SizedBox(height: 2),
                    Text(
                      advText,
                      style: _isAdvertisingError(_advertiseStatus)
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (_isStartingScan || isScanning) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(),
          ],
          const SizedBox(height: 24),
          Text(
            'Discovered HERP peers (${_peers.length})',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          if (_transferStatus != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(_transferStatus!),
              ),
            ),
          if (_receivedMessage != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.mark_email_read),
                title: const Text('Received BLE message'),
                subtitle: Text(_receivedMessage!),
              ),
            ),
          if (_peers.isEmpty && !isScanning && !_isStartingScan)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  'No verified HERP peers found yet. '
                  'Another phone must advertise the HERP service UUID and '
                  'node identity characteristic.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ..._peers.map((peer) {
            return Card(
              child: ListTile(
                leading: const Icon(Icons.smartphone),
                title: Text(peer.shortNodeId),
                subtitle: Text(
                  'Node ID: ${peer.nodeId}\n'
                  'RSSI: ${peer.rssi} dBm · Seen ${_formatLastSeen(peer.lastSeen)}',
                ),
                isThreeLine: true,
                trailing: IconButton(
                  tooltip: 'Send test message',
                  onPressed:
                      _sendingNodeId == peer.nodeId || peer.device == null
                      ? null
                      : () => _sendTestMessage(peer),
                  icon: const Icon(Icons.send),
                ),
              ),
            );
          }),
        ],
      ),
    );
  }

  String _discoveryLabel(BleDiscoveryStatus status) {
    return switch (status) {
      BleDiscoveryStatus.idle => 'Stopped',
      BleDiscoveryStatus.starting => 'Starting...',
      BleDiscoveryStatus.scanning => 'Scanning continuously',
      BleDiscoveryStatus.pausedBluetoothOff => 'Paused (Bluetooth off)',
      BleDiscoveryStatus.permissionDenied => 'Permission denied',
      BleDiscoveryStatus.locationServiceDisabled =>
        'Location services disabled',
      BleDiscoveryStatus.error => 'Failed',
    };
  }

  bool _isDiscoveryError() {
    if (_discoveryState.status == BleDiscoveryStatus.error) return true;
    return _scanError != null &&
        _discoveryState.status != BleDiscoveryStatus.idle;
  }

  String? _discoverySubtitle(bool isScanning) {
    if (_isDiscoveryError()) {
      return _scanError ?? _discoveryState.errorMessage;
    }
    if (_isStartingScan || isScanning) {
      return 'Searching for nearby HERP devices.';
    }
    if (_discoveryState.status == BleDiscoveryStatus.pausedBluetoothOff) {
      return 'Bluetooth is turned off. Discovery will resume when enabled.';
    }
    return null;
  }

  bool _isAdvertisingError(BleAdvertiseStatus status) {
    if (status.isAdvertising || _isAdvertisingBusy) return false;
    if (status.peripheralState == PeripheralState.poweredOff) return false;
    return _advertiseUiError != null || status.error != null;
  }

  String _advertisingStatusLabel(BleAdvertiseStatus status) {
    if (_isAdvertisingBusy) return 'Starting...';
    if (status.isAdvertising) {
      return status.peripheralState == PeripheralState.connected
          ? 'Active (peer connected)'
          : 'Active';
    }
    if (status.peripheralState == PeripheralState.poweredOff) {
      return 'Paused (Bluetooth off)';
    }
    if (_advertiseUiError != null || status.error != null) {
      return switch (status.peripheralState) {
        PeripheralState.unsupported => 'Unsupported',
        PeripheralState.unauthorized ||
        PeripheralState.shouldShowRequestPermissionRationale =>
          'Permission denied',
        PeripheralState.locationServicesDisabled =>
          'Location services disabled',
        _ => 'Failed',
      };
    }
    return 'Inactive';
  }

  String? _advertisingSubtitle(BleAdvertiseStatus status) {
    if (_isAdvertisingError(status)) {
      return _advertiseUiError ?? status.error;
    }
    if (status.isAdvertising) {
      if (status.message != null) return status.message;
      if (status.nodeId != null) {
        return 'Advertising active as ${HerpDiscoveryCodec.formatShortNodeId(status.nodeId!)}';
      }
      return null;
    }
    if (status.peripheralState == PeripheralState.poweredOff) {
      return 'Bluetooth is turned off. Advertising will start when enabled.';
    }
    return null;
  }

  String _formatLastSeen(DateTime lastSeen) {
    final seconds = DateTime.now().difference(lastSeen).inSeconds;
    if (seconds <= 2) return 'just now';
    if (seconds < 60) return '${seconds}s ago';
    final minutes = seconds ~/ 60;
    return '${minutes}m ago';
  }
}
