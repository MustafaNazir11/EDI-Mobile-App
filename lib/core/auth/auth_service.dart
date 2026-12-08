import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

/// Exception thrown when authentication fails.
class AuthException implements Exception {
  const AuthException(this.message);

  final String message;

  @override
  String toString() => 'AuthException: $message';
}

/// Authentication service for managing user sessions and JWT tokens.
///
/// Uses flutter_secure_storage for secure token persistence.
class AuthService {
  AuthService._privateConstructor();

  static final AuthService instance = AuthService._privateConstructor();

  static const String _tokenKey = 'auth_token';
  static const Duration _tokenExpiryBuffer = Duration(minutes: 5);

  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  /// Get the current access token.
  ///
  /// Returns null if no token is stored.
  Future<String?> getToken() async {
    return await _storage.read(key: _tokenKey);
  }

  /// Store the access token.
  Future<void> setToken(String token) async {
    await _storage.write(key: _tokenKey, value: token);
  }

  /// Clear the access token (logout).
  Future<void> clearToken() async {
    await _storage.delete(key: _tokenKey);
  }

  /// Check if the user is logged in.
  Future<bool> isLoggedIn() async {
    final token = await getToken();
    return token != null && token.isNotEmpty;
  }

  /// Login with email and password.
  ///
  /// Returns the access token on success.
  /// Throws AuthException on authentication failure.
  Future<String> login(String email, String password) async {
    final url = Uri.parse('http://localhost:8000/api/v1/auth/login');
    final response = await http.post(
      url,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'email': email, 'password': password}),
    );

    if (response.statusCode == 200) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final accessToken = data['access_token'] as String?;
      if (accessToken == null || accessToken.isEmpty) {
        throw const AuthException('Invalid access token in response');
      }
      await setToken(accessToken);
      return accessToken;
    }

    if (response.statusCode == 401) {
      throw const AuthException('Invalid email or password');
    }
    if (response.statusCode == 403) {
      throw const AuthException('Email not verified');
    }

    throw AuthException('Login failed with status ${response.statusCode}');
  }

  /// Register a new user.
  ///
  /// Returns success message on success.
  /// Throws AuthException on registration failure.
  Future<String> register(String email, String password) async {
    final url = Uri.parse('http://localhost:8000/api/v1/auth/register');
    final response = await http.post(
      url,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'email': email, 'password': password}),
    );

    if (response.statusCode == 201) {
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final msg = data['msg'] as String?;
      return msg ?? 'Registration successful';
    }

    if (response.statusCode == 400) {
      throw const AuthException('Email already registered');
    }

    throw AuthException(
      'Registration failed with status ${response.statusCode}',
    );
  }

  /// Verify if the current token is still valid.
  ///
  /// Returns true if token is valid and not expired (with buffer).
  Future<bool> isTokenValid() async {
    final token = await getToken();
    if (token == null || token.isEmpty) {
      return false;
    }

    try {
      final parts = token.split('.');
      if (parts.length != 3) {
        return false;
      }

      final payloadJson = _decodeBase64(parts[1]);
      final payload = _parseJwtPayload(payloadJson);

      final exp = payload['exp'] as int?;
      if (exp == null) {
        return false;
      }

      final expiry = DateTime.fromMillisecondsSinceEpoch(exp * 1000);
      final bufferTime = DateTime.now().add(_tokenExpiryBuffer);

      return bufferTime.isBefore(expiry);
    } catch (e) {
      return false;
    }
  }

  String _decodeBase64(String base64) {
    // Add padding if needed
    final remainder = base64.length % 4;
    if (remainder > 0) {
      base64 += '=' * (4 - remainder);
    }
    return utf8.decode(base64Decode(base64));
  }

  List<int> base64Decode(String base64) {
    // Simple base64 decoding implementation
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    final bits = <int>[];
    final result = <int>[];

    for (int i = 0; i < base64.length; i++) {
      final char = base64[i];
      final value = chars.indexOf(char);
      if (value == -1 && char != '=') continue;

      if (char != '=') {
        for (int shift = 5; shift >= 0; shift--) {
          bits.add((value >> shift) & 1);
        }
      }

      if (bits.length == 8) {
        int byte = 0;
        for (int bit = 0; bit < 8; bit++) {
          byte = (byte << 1) | bits[bit];
        }
        result.add(byte);
        bits.clear();
      }
    }

    return result;
  }

  Map<String, dynamic> _parseJwtPayload(String json) {
    // Simple JSON parser for JWT payload
    return jsonDecode(json) as Map<String, dynamic>;
  }
}
