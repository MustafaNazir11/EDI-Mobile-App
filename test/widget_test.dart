import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:herp_mobile/main.dart';

void main() {
  testWidgets('Citizen home opens the incident reporting screen', (
    tester,
  ) async {
    await tester.pumpWidget(const MyApp());

    expect(find.text('Hello, Citizen'), findsOneWidget);
    expect(find.text('Emergency Services'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1000));
    await tester.pumpAndSettle();
    expect(find.text('Recent Incidents'), findsOneWidget);
    expect(find.text('Medical assistance'), findsOneWidget);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 1000));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Report Emergency'));
    await tester.pumpAndSettle();

    expect(find.text('Report Emergency'), findsWidgets);
    expect(find.text('Submit Emergency Report'), findsOneWidget);
  });
}
