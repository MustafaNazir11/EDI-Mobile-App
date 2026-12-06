import 'package:flutter/material.dart';

import 'core/storage/database_service.dart';
import 'core/storage/recovery_service.dart';
import 'core/theme/app_theme.dart';
import 'features/home/screens/home_screen.dart';

void main() async {
  // Initialize Flutter binding
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize database service
  final databaseService = DatabaseService.instance;
  await databaseService.database;

  // Initialize recovery service
  final recoveryService = RecoveryService.instance;
  await recoveryService.init();

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HERP',
      theme: AppTheme.lightTheme,
      home: const HomeScreen(),
    );
  }
}
