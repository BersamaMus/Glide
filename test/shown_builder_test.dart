import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glide/widgets/shown_builder.dart';

/// What's under a page opened over it (the grid, under a picture opened
/// full screen) isn't built again on every change, but is once it's back.
void main() {
  testWidgets('under another page, left as it was; back on top, up to date', (tester) async {
    final count = ValueNotifier(0);
    addTearDown(count.dispose);
    var builds = 0;
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: ShownListenableBuilder(
          listenable: count,
          builder: (_, _) {
            builds++;
            return Text('count ${count.value}');
          },
        ),
      ),
    );
    expect(find.text('count 0'), findsOneWidget);

    // On top: built on each change.
    count.value = 1;
    await tester.pump();
    expect(find.text('count 1'), findsOneWidget);

    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Text('over it')));
    await tester.pumpAndSettle();
    final before = builds;
    for (var i = 2; i <= 5; i++) {
      count.value = i;
      await tester.pump();
    }
    expect(builds, before);

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('count 5'), findsOneWidget);
  });

  testWidgets('under another page, built again when what holds it is (resized, say)', (tester) async {
    final count = ValueNotifier(0);
    addTearDown(count.dispose);
    final navigator = GlobalKey<NavigatorState>();
    final width = ValueNotifier(100.0);
    addTearDown(width.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: ValueListenableBuilder(
          valueListenable: width,
          builder: (_, w, _) => ShownListenableBuilder(
            listenable: count,
            builder: (_, _) => Text('width $w, count ${count.value}'),
          ),
        ),
      ),
    );
    navigator.currentState!.push(
      PageRouteBuilder<void>(opaque: false, pageBuilder: (_, _, _) => const SizedBox.shrink()),
    );
    await tester.pumpAndSettle();

    // Its own changes wait; what's above it building it again doesn't.
    count.value = 1;
    await tester.pump();
    expect(find.text('width 100.0, count 0'), findsOneWidget);
    width.value = 200;
    await tester.pump();
    expect(find.text('width 200.0, count 1'), findsOneWidget);
  });

  testWidgets('a change as it goes away is let be', (tester) async {
    final count = ValueNotifier(0);
    addTearDown(count.dispose);
    final shown = ValueNotifier(true);
    addTearDown(shown.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder(
          valueListenable: shown,
          builder: (_, on, _) => on
              ? ShownListenableBuilder(listenable: count, builder: (_, _) => Text('count ${count.value}'))
              : const SizedBox.shrink(),
        ),
      ),
    );
    // Taken away, and a change told in the same frame, before it's disposed.
    shown.value = false;
    await tester.pump(Duration.zero, EnginePhase.build);
    count.value = 1;
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
