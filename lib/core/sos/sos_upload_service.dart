import 'dart:async';

import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/network/connectivity_service.dart';
import 'package:herp_mobile/core/auth/auth_service.dart';
import 'package:herp_mobile/core/network/backend_client.dart';
import 'package:herp_mobile/features/sos/models/sos_message.dart';

/// Service for uploading pending SOS messages to the backend.
///
/// Monitors connectivity and authentication status,
/// then attempts backend upload with exponential backoff retry.
class SosUploadService {
  SosUploadService._privateConstructor();

  static final SosUploadService instance =
      SosUploadService._privateConstructor();

  final SosRepository _repository = SosRepository.instance;
  final AuthService _auth = AuthService.instance;

  // Connectivity monitoring
  StreamSubscription? _connectivitySubscription;
  final ConnectivityService _connectivityService = ConnectivityService.instance;

  // Upload processing guard
  bool _isProcessingUploads = false;

  // Retry timer for scheduled retries
  Timer? _retryTimer;

  /// Initialize the upload service.
  ///
  /// Start monitoring connectivity and authentication state.
  Future<void> init() async {
    await _connectivityService.start();
    _connectivitySubscription = _connectivityService.status.listen(
      _onConnectivityChange,
    );

    // Check for pending uploads on startup
    _attemptPendingUploads();
  }

  /// Stop monitoring.
  void dispose() {
    _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  /// Handle connectivity status changes.
  void _onConnectivityChange(ConnectivityStatus status) async {
    if (status == ConnectivityStatus.internet) {
      _attemptPendingUploads();
    }
  }

  /// Attempt to upload all pending SOS messages.
  ///
  /// Only uploads if user is authenticated and internet is available.
  Future<void> _attemptPendingUploads() async {
    if (_isProcessingUploads) {
      return;
    }

    final isLoggedIn = await _auth.isLoggedIn();
    if (!isLoggedIn) {
      // Check if we have auth_required uploads - pause them
      return;
    }

    _isProcessingUploads = true;

    try {
      // Get pending SOS messages eligible for upload
      final pendingSos = await _repository.getPendingUploadSos();

      for (final sos in pendingSos) {
        // Attempt backend upload directly
        await _attemptSingleUpload(sos);
      }
    } finally {
      _isProcessingUploads = false;
    }

    // Check for scheduled retries
    _scheduleNextRetry();
  }

  /// Attempt to upload a single SOS message.
  Future<void> _attemptSingleUpload(SosMessage sos) async {
    final client = BackendClient.instance;
    final backendIncidentId = await client.createIncident(
      title: 'Emergency SOS from ${sos.originDeviceId}',
      description: 'Automatic SOS from emergency device',
      type: 'other',
      latitude: sos.latitude,
      longitude: sos.longitude,
      address: null,
      details: null,
    );

    // Mark as uploaded
    await _repository.markBackendUploadSucceeded(
      sos.id,
      backendIncidentId.toString(),
    );
  }

  /// Schedule the next retry for failed uploads.
  Future<void> _scheduleNextRetry() async {
    _retryTimer?.cancel();
    _retryTimer = null;

    final nextRetryAt = await _repository.getNextBackendUploadRetryAt();
    if (nextRetryAt != null) {
      final delay = nextRetryAt.difference(DateTime.now());
      if (delay.inMilliseconds > 0) {
        _retryTimer = Timer(delay, _attemptPendingUploads);
      } else {
        // Already past the retry time
        _attemptPendingUploads();
      }
    }
  }

  /// Manually trigger upload attempt.
  ///
  /// Use this after login/logout or when user initiates upload.
  Future<void> attemptUploads() async {
    _attemptPendingUploads();
  }
}
