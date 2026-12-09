import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../../../core/ble/ble_advertise_service.dart';
import '../../../core/ble/ble_connection_service.dart';
import '../../../core/ble/ble_constants.dart';
import '../../../core/ble/ble_peer_directory.dart';
import '../../../core/ble/ble_permissions.dart';
import '../../../core/ble/ble_transport_service.dart';
import '../../../core/device/device_identity.dart';
import '../../../core/location/location_service.dart';
import '../../sos/models/sos_message.dart';
import '../../sos/services/sos_creation_service.dart';

/// Shows nearby HERP peers and the BLE transport's state.
///
/// A read-only consumer: [BleTransportService] owns scanning, advertising
/// and the GATT server for the whole app. This screen never starts or stops
/// them, so opening and closing it leaves the transport running.
class NearbyDevicesScreen extends StatefulWidget {
  const NearbyDevicesScreen({
    super.key,
    this.transport,
    this.advertiseService,
    this.connectionService,
    this.locationService,
    this.creationService,
    this.permissions,
    this.deviceIdentity,
  });

  final BleTransportService? transport;

  /// Source of raw incoming writes for the legacy JSON relay below.
  final BleAdvertiseService? advertiseService;
  final BleConnectionService? connectionService;
  final LocationService? locationService;
  final SosCreationService? creationService;
  final BlePermissions? permissions;
  final DeviceIdentityProvider? deviceIdentity;

  @override
  State<NearbyDevicesScreen> createState() => _NearbyDevicesScreenState();
}

class _NearbyDevicesScreenState extends State<NearbyDevicesScreen> {
  late final BleTransportService _transport =
      widget.transport ?? BleTransportService.instance;
  late final BleAdvertiseService _advertiseService =
      widget.advertiseService ?? BleAdvertiseService.shared;
  late final BlePermissions _permissions =
      widget.permissions ?? BlePermissions();
  late final DeviceIdentityProvider _nodeIdentity =
      widget.deviceIdentity ?? PersistentDeviceIdentityProvider.shared;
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

  final Set<String> _handledSosIds = {};
  final Set<String> _relayingSosIds = {};

  StreamSubscription<Uint8List>? _receivedDataSubscription;

  String? _localNodeId;
  String? _permissionRationale;
  BlePermissionResult? _lastPermissionResult;
  String? _receivedMessage;
  String? _transferStatus;
  String? _sendingNodeId;

  String? _locationMessage;
  bool _gettingLocation = false;

  @override
  void initState() {
    super.initState();
    _transport.status.addListener(_rebuild);
    _transport.nearbyPeers.addListener(_rebuild);
    // Shares the transport's single native write listener (onGattWrite).
    _receivedDataSubscription = _advertiseService.receivedData.listen(
      _handleIncomingSos,
    );
    unawaited(_loadIdentityAndPermissions());
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  List<BlePeer> get _peers =>
      [..._transport.nearbyPeers.value]
        ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));

  Future<void> _loadIdentityAndPermissions() async {
    final nodeId = await _nodeIdentity.getDeviceId();
    final rationale = await _permissions.getPermissionRationale();
    // Only checks; the transport already asked once at app start.
    final permission = await _permissions.checkPermissions();
    if (!mounted) return;
    setState(() {
      _localNodeId = nodeId;
      _permissionRationale = rationale;
      _lastPermissionResult = permission;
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

      // Copy the peers because discovery may update while sending.
      final nearbyPeers = _peers;

      for (final peer in nearbyPeers) {
        if (!mounted) break;

        // Route entries are persistent HERP node IDs, never MAC addresses.
        if (forwardedSos.hasVisited(peer.nodeId)) continue;

        final status = await _connectionService.sendSosMessage(
          BluetoothDevice.fromId(peer.remoteId),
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

  /// Asks for the BLE permissions again. The transport notices the grant on
  /// its next watchdog check; this screen starts nothing itself.
  Future<void> _requestPermissions() async {
    final result = await _permissions.ensurePermissions();
    final rationale = await _permissions.getPermissionRationale();
    if (!mounted) return;
    setState(() {
      _lastPermissionResult = result;
      _permissionRationale = rationale;
    });
  }

  Future<void> _sendTestMessage(BlePeer peer) async {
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

      final message = await _connectionService.sendSosMessage(
        BluetoothDevice.fromId(peer.remoteId),
        sos,
      );

      if (!mounted) return;

      setState(() {
        _transferStatus = '${_shortId(peer.nodeId)}: $message';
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
    // Listeners only: the transport, scan and advertisement outlive the screen.
    _transport.status.removeListener(_rebuild);
    _transport.nearbyPeers.removeListener(_rebuild);
    _receivedDataSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = _transport.status.value;
    final running = status.state == BleTransportState.running;
    final starting = status.state == BleTransportState.starting;
    final peers = _peers;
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
                running ? Icons.bluetooth : Icons.bluetooth_disabled,
              ),
              title: Text('BLE relay: ${_statusLabel(status.state)}'),
              subtitle: Text(
                _localNodeId == null
                    ? 'Discovery works locally without internet.'
                    : 'This node: ${_shortId(_localNodeId!)}',
              ),
            ),
          ),
          for (final problem in status.problems)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                problem,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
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
                          onPressed: _requestPermissions,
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
          if (starting) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(),
          ],
          const SizedBox(height: 24),
          Text(
            'Discovered HERP peers (${peers.length})',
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
          if (peers.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  'No HERP peers found yet. Another phone running HERP must '
                  'be nearby with Bluetooth on.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ...peers.map((peer) {
            return Card(
              child: ListTile(
                leading: const Icon(Icons.smartphone),
                title: Text(_shortId(peer.nodeId)),
                subtitle: Text(
                  'Node ID: ${peer.nodeId}\n'
                  'RSSI: ${peer.rssi} dBm · Seen ${_formatLastSeen(peer.lastSeen)}',
                ),
                isThreeLine: true,
                trailing: IconButton(
                  tooltip: 'Send test message',
                  onPressed: _sendingNodeId == peer.nodeId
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

  static String _statusLabel(BleTransportState state) => switch (state) {
    BleTransportState.stopped => 'Stopped',
    BleTransportState.starting => 'Starting...',
    BleTransportState.running => 'Running',
    BleTransportState.failed => 'Needs attention',
  };

  static String _shortId(String nodeId) =>
      'HERP-${nodeId.substring(0, nodeId.length < 8 ? nodeId.length : 8).toUpperCase()}';

  String _formatLastSeen(DateTime lastSeen) {
    final seconds = DateTime.now().difference(lastSeen).inSeconds;
    if (seconds <= 2) return 'just now';
    if (seconds < 60) return '${seconds}s ago';
    final minutes = seconds ~/ 60;
    return '${minutes}m ago';
  }
}
