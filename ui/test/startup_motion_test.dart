import 'dart:convert';
import 'package:cpv/core.dart';
import 'package:cpv/expressive_theme.dart';
import 'package:cpv/startup_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('small and large catalog responses decode in order', () async {
    final large = jsonEncode({
      'id': 2,
      'result': List.filled(10000, 'catalog entry'),
    });
    final replies = await Stream.fromIterable([
      '{"id":1}',
      large,
      'invalid',
      '{"id":3}',
    ]).asyncMap(decodeCoreReply).toList();
    expect(replies.map((e) => e?['id']), [1, 2, null, 3]);
    expect(replies[1]!['result'], hasLength(10000));
  });
  testWidgets('startup renders before any backend is available', (
    tester,
  ) async {
    await tester.pumpWidget(const StartupView());
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('press feedback preserves hit box and honors reduced motion', (
    tester,
  ) async {
    for (final reduced in [false, true]) {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ExpressiveTheme.build(
            ExpressiveTheme.seeds.first,
            Brightness.light,
            'tonalSpot',
          ),
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => taps++,
                  child: const Text('Press'),
                ),
              ),
            ),
          ),
        ),
      );
      final button = find.byType(FilledButton);
      final bounds = tester.getRect(button);
      final gesture = await tester.startGesture(bounds.center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final scale = find.descendant(
        of: button,
        matching: find.byType(AnimatedScale),
      );
      if (reduced) {
        expect(scale, findsNothing);
      } else {
        expect(tester.widget<AnimatedScale>(scale).scale, lessThan(1));
      }
      expect(tester.getRect(button), bounds);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(taps, 1);
    }
  });
}
