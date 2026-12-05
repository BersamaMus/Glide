import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glide/services/browser.dart';
import 'package:glide/services/library_index.dart';
import 'package:glide/services/places.dart';
import 'package:glide/widgets/picture_grid.dart';
import 'package:native_imaging/native_imaging.dart';
import 'package:path/path.dart' as p;

/// A grid with hundreds of headings, as Memories has (one for each day of
/// each year): only the few near the screen have their tiles made, however
/// far it's scrolled, and the rest still take their room and can be tapped
/// once there.
void main() {
  late Directory folder;
  late Browser browser;

  /// One picture in each of 400 months, so 400 headings.
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('long_grid_test');
    for (var i = 0; i < 400; i++) {
      final file = File(p.join(folder.path, 'm$i.jpg'));
      await file.writeAsString('');
      await file.setLastModified(DateTime(1990 + i ~/ 12, i % 12 + 1, 5));
    }
    PhotoLibrary.forgetAll();
    await LibraryIndex.at(File(p.join(folder.path, '.index', 'index.json')));
    PhotoLibrary.readDates = (paths) async => [for (final _ in paths) DateTaken.none];
    browser = Browser(PhotoLibrary(folder.path));
    await browser.open(browser.location);
    while (browser.updating) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  });

  tearDown(() async {
    browser.dispose();
    PhotoLibrary.forgetAll();
    await LibraryIndex.idle();
    await folder.delete(recursive: true);
  });

  /// Done with: the thumbnails' time limits, run out (see filter_test.dart).
  Future<void> done(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(seconds: 21));
    }
  }

  testWidgets('only the months near the screen have tiles, scrolled all the way down and back', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PictureGrid(browser: browser, onOpen: (_) {}))));
    await tester.pump();
    expect(browser.pictures, hasLength(400));

    // Tiles made, on screen or not.
    int tiles() => find
        .byWidgetPredicate((widget) => widget.runtimeType.toString() == '_PictureTile', skipOffstage: false)
        .evaluate()
        .length;
    final atFirst = tiles();
    expect(atFirst, inInclusiveRange(1, 30));

    // Down to the end, a screen and a half at a time: the oldest is there,
    // and can be tapped.
    final position = tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    while (position.pixels < position.maxScrollExtent) {
      position.jumpTo((position.pixels + 1200).clamp(0, position.maxScrollExtent));
      await tester.pump();
    }
    expect(tiles(), lessThanOrEqualTo(60));
    final oldest = browser.pictures.last;
    await tester.tap(find.byKey(ValueKey(oldest.id)));
    await tester.pump();
    expect(browser.focused?.id, oldest.id);

    // And back up, a little at a time: the months passed let go of theirs.
    while (position.pixels > 0) {
      position.jumpTo((position.pixels - 150).clamp(0, position.maxScrollExtent));
      await tester.pump();
    }
    // (Without letting go, it was all 400.)
    expect(tiles(), inInclusiveRange(1, 30));
    expect(find.byKey(ValueKey(browser.pictures.first.id)), findsOneWidget);

    await done(tester);
  });
}
