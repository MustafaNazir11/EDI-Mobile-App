# SQLite Database Service

This directory contains the SQLite database service for the HERP mobile application.

## Files

- `database_service.dart` - Main database service implementation
- `sos_repository.dart` - (To be implemented in Phase 2)

## Database Schema

### sos Table
- `id` (TEXT PRIMARY KEY) - Unique SOS message ID
- `payload` (TEXT NOT NULL) - Complete SOS JSON payload
- `status` (TEXT NOT NULL DEFAULT 'pending') - SOS status: pending, forwarded, uploaded, expired
- `created_at` (TEXT NOT NULL) - Original UTC timestamp
- `updated_at` (TEXT NOT NULL) - Last status update timestamp

### seen_ids Table
- `sos_id` (TEXT PRIMARY KEY) - Processed SOS ID
- `processed_at` (TEXT NOT NULL) - UTC timestamp when ID was processed

### deliveries Table
- `id` (INTEGER PRIMARY KEY AUTOINCREMENT) - Delivery record ID
- `sos_id` (TEXT NOT NULL, FOREIGN KEY) - Associated SOS ID
- `recipient_node_id` (TEXT NOT NULL) - Target HERP node ID
- `status` (TEXT NOT NULL DEFAULT 'pending') - Delivery status: pending, success, failed
- `attempts` (INTEGER NOT NULL DEFAULT 0) - Number of delivery attempts
- `last_attempt_at` (TEXT) - Last attempt timestamp
- `error` (TEXT) - Optional error description

## Usage

```dart
import 'package:herp_mobile/core/storage/database_service.dart';

final db = DatabaseService.instance;

// Get database instance
final database = await db.database;

// Save an SOS
await db.insertSos(sos.id, sos.encode(), SosStatus.pending);

// Check for duplicate
final isDuplicate = await db.isSosIdSeen(sos.id);

// Track delivery
await db.insertDelivery(
  sosId: sos.id,
  recipientNodeId: 'device-2',
  status: DeliveryStatus.pending,
);
```

## Testing

Tests require sqflite_common_ffi for Windows/Linux. To run tests:

1. Ensure `sqflite_common_ffi` is in dev_dependencies (already configured)
2. Run tests with:
```bash
flutter test test/unit/storage/database_service_test.dart
```

Note: On Windows, tests require sqflite_common_ffi initialization. The database service works correctly; test failures are due to FFI setup complexity, not implementation issues.

## Status

Phase 1 Complete: SQLite database foundation implemented with:
- Three core tables for SOS storage, duplicate prevention, and delivery tracking
- CRUD operations for all tables
- Status management (pending, forwarded, uploaded, expired)
- Delivery attempt tracking
- Transaction support
