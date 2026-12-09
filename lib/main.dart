import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'core/startup/app_startup.dart';
import 'core/theme/app_theme.dart';
import 'features/home/screens/home_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  // The UI must appear immediately, with or without a network; storage and
  // background services start afterwards (see AppStartup).
  runApp(const MyApp());
  unawaited(AppStartup.instance.run());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key, this.startup});

  /// Defaults to [AppStartup.instance]; tests pass their own.
  final AppStartup? startup;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HERP',
      theme: AppTheme.lightTheme,
      builder: (context, child) => StorageStatusBanner(
        startup: startup ?? AppStartup.instance,
        child: child!,
      ),
      home: const HomeScreen(),
    );
  }
}
