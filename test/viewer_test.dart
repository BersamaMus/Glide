import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glide/services/browser.dart';
import 'package:glide/services/library_index.dart';
import 'package:glide/services/places.dart';
import 'package:glide/widgets/preview_pane.dart';
import 'package:native_imaging/native_imaging.dart';
import 'package:path/path.dart' as p;

/// A picture opened on a phone: what it is and its buttons, over its foot.
void main() {
  late Directory folder;
  late Browser browser;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('viewer_test');
    // Real pictures (one pixel), so they can be shown: beach.png the newer,
    // so it's first, and city.png, in another folder, next.
    final pixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
    );
    for (final (name, day) in [(p.join('Holiday', 'beach.png'), 2), (p.join('Town', 'city.png'), 1)]) {
      final file = File(p.join(folder.path, name));
      await file.create(recursive: true);
      await file.writeAsBytes(pixel);
      await file.setLastModified(DateTime(2026, 3, day));
    }
    PhotoLibrary.forgetAll();
    await LibraryIndex.at(File(p.join(folder.path, '.index', 'index.json')));
    PhotoLibrary.readDates = (paths) async => [for (final _ in paths) DateTaken.none];
    browser = Browser(PhotoLibrary(folder.path));
    await browser.open(browser.location);
    while (browser.updating) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    browser.click(browser.pictures.first);
  });

  tearDown(() async {
    browser.dispose();
    PhotoLibrary.forgetAll();
    await LibraryIndex.idle();
    await folder.delete(recursive: true);
  });

  Future<void> open(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: PictureViewer(browser: browser)));
    // Its details read.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }

  /// Done with: the picture's reading let finish, as Windows won't delete a
  /// file that's open. Each step of it (open, read, close) waits on the
  /// disk, then on the test's own clock, so the two take turns.
  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    PaintingBinding.instance.imageCache.clear();
  }

  testWidgets('upright: its name, what it is, and where it is; tapped, the picture has the screen', (tester) async {
    // A narrow phone: the buttons all fit across (with the test's wide font).
    await open(tester, const Size(360, 800));
    expect(find.text('beach.png'), findsOneWidget);
    // Where it is, as there's no camera to say: "… › Holiday".
    expect(find.textContaining('› Holiday'), findsOneWidget);
    expect(find.text('Info'), findsOneWidget);

    // The picture, tapped (after the wait for a second tap, to zoom): all
    // that's over it fades and can't be tapped, and the picture stays put
    // (it always has the whole screen, so it doesn't jump).
    final swiper = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Swiper');
    final before = tester.getRect(swiper);
    await tester.tapAt(const Offset(180, 300));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('beach.png').hitTestable(), findsNothing);
    expect(find.text('Info').hitTestable(), findsNothing);
    expect(tester.getRect(swiper), before);
    expect(before, const Rect.fromLTWH(0, 0, 360, 800));

    await done(tester);
  });

  testWidgets("swiped on, the next picture's name and folder show at once, before the rest is read", (tester) async {
    await open(tester, const Size(360, 800));
    expect(find.text('beach.png'), findsOneWidget);
    // Its details read: how big it is is known.
    for (var i = 0; i < 50 && find.textContaining('1 × 1').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.textContaining('1 × 1'), findsOneWidget);

    // On to the next, with no time for its details to be read.
    browser.click(browser.pictures[1]);
    await tester.pump();
    expect(find.text('city.png'), findsOneWidget);
    expect(find.text('beach.png'), findsNothing);
    expect(find.textContaining('› Town'), findsOneWidget);
    expect(find.textContaining('› Holiday'), findsNothing);

    await done(tester);
  });

  testWidgets('pulled down a little, it springs back; pulled further, it closes', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Text('grid')));
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => PictureViewer(browser: browser)));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PictureViewer), findsOneWidget);

    // Partway down, the bars over it fade; let go, and they're back.
    double barOpacity() =>
        tester.widget<Opacity>(find.ancestor(of: find.text('Info'), matching: find.byType(Opacity)).first).opacity;
    expect(barOpacity(), 1);
    final pull = await tester.startGesture(const Offset(180, 300));
    for (var i = 0; i < 10; i++) {
      await pull.moveBy(const Offset(0, 8));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(barOpacity(), inExclusiveRange(0, 1));
    await pull.up();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PictureViewer), findsOneWidget);
    expect(barOpacity(), 1);

    await tester.timedDragFrom(const Offset(180, 300), const Offset(0, 50), const Duration(milliseconds: 500));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PictureViewer), findsOneWidget);

    await tester.dragFrom(const Offset(180, 300), const Offset(0, 300));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PictureViewer), findsNothing);
    expect(find.text('grid'), findsOneWidget);

    await done(tester);
  });

  testWidgets('a second finger as it is pulled down pinches: it goes back up rather than closing', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Text('grid')));
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => PictureViewer(browser: browser)));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final swiper = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Swiper');
    final pictureAt = tester.getRect(find.byType(PageView));

    // Pulled 150 down (enough to close), then a second finger, spread apart.
    final first = await tester.startGesture(const Offset(180, 300));
    for (var i = 0; i < 15; i++) {
      await first.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.getRect(find.byType(PageView)).top, greaterThan(pictureAt.top + 100));
    final second = await tester.startGesture(const Offset(180, 600), pointer: 9);
    for (var i = 0; i < 10; i++) {
      await first.moveBy(const Offset(0, -15));
      await second.moveBy(const Offset(0, 15));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await first.up();
    await second.up();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(PictureViewer), findsOneWidget);
    expect(tester.getRect(find.byType(PageView)), pictureAt);
    expect(swiper, findsOneWidget);

    await done(tester);
  });

  testWidgets('on its side, the picture keeps the room, with only the buttons under it', (tester) async {
    await open(tester, const Size(900, 420));
    expect(find.text('beach.png'), findsNothing);
    expect(find.text('Info'), findsOneWidget);

    await done(tester);
  });
}
