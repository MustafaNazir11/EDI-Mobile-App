import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:herp_mobile/core/auth/auth_service.dart';

/// Base exception for backend client errors.
class BackendException implements Exception {
  const BackendException({this.statusCode, this.message, this.error});

  final int? statusCode;
  final String? message;
  final dynamic error;

  @override
  String toString() {
    if (message != null) {
      return message!;
    }
    return 'BackendException(statusCode: $statusCode, error: $error)';
  }
}

/// Backend API client for HERP REST API.
///
/// Handles authentication, timeouts, and error processing.
class BackendClient {
  BackendClient._privateConstructor();

  static final BackendClient instance = BackendClient._privateConstructor();

  final AuthService _auth = AuthService.instance;

  static const Duration _connectionTimeout = Duration(seconds: 10);
  static const Duration _responseTimeout = Duration(seconds: 15);

  /// Base URL for the backend API.
  /// Configure this in production via environment variables.
  final Uri _baseUrl = Uri.parse('http://localhost:8000/api/v1');

  /// Create an incident via POST /api/v1/incidents.
  ///
  /// Returns the backend incident ID on success.
  /// Throws BackendException on failure.
  Future<int> createIncident({
    required String title,
    required String description,
    required String type,
    double? latitude,
    double? longitude,
    String? address,
    Map<String, dynamic>? details,
  }) async {
    final url = _baseUrl.replace(path: '/incidents');

    final response = await _authenticatedPost(
      url,
      data: {
        'title': title,
        'description': description,
        'type': type,
        if (latitude != null) 'latitude': latitude,
        if (longitude != null) 'longitude': longitude,
        if (address != null) 'address': address,
        if (details != null) 'details': details,
      },
    );

    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final id = data['id'] as int?;
    if (id == null) {
      throw const BackendException(
        message: 'Backend response missing incident ID',
      );
    }
    return id;
  }

  /// Create an incident via POST /api/v1/incidents and return response data.
  ///
  /// Returns the backend incident ID and full response data on success.
  /// Used when we need to verify the response format before committing to an upload.
  /// Throws BackendException on failure or malformed response.
  Future<Map<String, dynamic>> createIncidentWithResponse({
    required String title,
    required String description,
    required String type,
    double? latitude,
    double? longitude,
    String? address,
    Map<String, dynamic>? details,
  }) async {
    final url = _baseUrl.replace(path: '/incidents');

    final response = await _authenticatedPost(
      url,
      data: {
        'title': title,
        'description': description,
        'type': type,
        if (latitude != null) 'latitude': latitude,
        if (longitude != null) 'longitude': longitude,
        if (address != null) 'address': address,
        if (details != null) 'details': details,
      },
    );

    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final id = data['id'] as int?;
    if (id == null) {
      throw const BackendException(
        message: 'Backend response missing incident ID',
      );
    }
    return data;
  }

  /// Make an authenticated POST request.
  Future<http.Response> _authenticatedPost(
    Uri url, {
    required Map<String, dynamic> data,
  }) async {
    final token = await _auth.getToken();
    if (token == null) {
      throw const BackendException(
        message: 'Not authenticated. Please log in.',
      );
    }

    final client = http.Client();

    try {
      final response = await client
          .post(
            url,
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode(data),
          )
          .timeout(_responseTimeout);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        return response;
      }

      if (response.statusCode == 401 || response.statusCode == 403) {
        // Clear invalid token
        await _auth.clearToken();
        throw const BackendException(
          message: 'Authentication required. Please log in.',
        );
      }

      // Parse error response
      dynamic error;
      try {
        error = jsonDecode(response.body);
      } catch (_) {
        error = response.body;
      }

      throw BackendException(
        statusCode: response.statusCode,
        message: 'Backend request failed',
        error: error,
      );
    } on TimeoutException catch (_) {
      throw const BackendException(
        message: 'Request timeout. Please check your connection.',
      );
    } catch (e) {
      throw BackendException(message: 'Network error: $e');
    } finally {
      client.close();
    }
  }

  /// Check if the backend is reachable.
  ///
  /// Returns true if the backend responds with 200.
  Future<bool> checkHealth() async {
    final url = Uri.parse('http://localhost:8000/api/v1/incidents');
    final client = http.Client();

    try {
      final response = await client.get(url).timeout(_connectionTimeout);
      return response.statusCode == 200;
    } catch (e) {
      return false;
    } finally {
      client.close();
    }
  }
}
