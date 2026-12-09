import 'dart:async';

import 'package:herp_mobile/core/storage/sos_repository.dart';
import 'package:herp_mobile/core/network/connectivity_service.dart';
import 'package:herp_mobile/core/auth/auth_service.dart';
import 'package:herp_mobile/core/sos/backend_sender.dart';
import 'package:herp_mobile/core/transport/sos_peer_transport.dart';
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
  // Injectable for tests, like BackendSosSender.client.
  late Future<bool> Function() isLoggedIn = AuthService.instance.isLoggedIn;
  late ConnectivityService connectivity = ConnectivityService.instance;
  late SosPeerTransport backend = BackendSosSender.instance;

  // Connectivity monitoring
  StreamSubscription? _connectivitySubscription;

  // Upload processing guard
  bool _isProcessingUploads = false;

  // Retry timer for scheduled retries
  Timer? _retryTimer;

  /// Initialize the upload service.
  ///
  /// Start monitoring connectivity and authentication state.
  Future<void> init() async {
    await connectivity.start();
    _connectivitySubscription = connectivity.status.listen(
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

    if (!await isLoggedIn()) {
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

  /// Attempt to upload a single SOS message. Failures are recorded by
  /// [BackendSosSender] (retry time, auth required, permanent failure), so
  /// one failure never stops the other uploads.
  Future<void> _attemptSingleUpload(SosMessage sos) async {
    await backend.sendSos(sos, 'backend');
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
