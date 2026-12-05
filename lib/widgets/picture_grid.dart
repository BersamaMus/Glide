import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:native_imaging/native_imaging.dart';
import 'package:path/path.dart' as p;

import '../services/browser.dart';
import '../services/favourites.dart';
import '../services/places.dart';
import '../theme.dart';
import 'date_scroller.dart';
import 'picture_actions.dart';
import 'shown_builder.dart';

/// The middle pane: a location's pictures, newest first under a heading for
/// each month, as in Photos, below a bar with its name, how far along its
/// looking and sorting are, and (for drives, phones and albums) chips to
/// switch to another. Down its side, a scroller to drag, saying the month
/// it's at (see [DateScroller]).
///
/// Pictures are selected as in File Explorer: click, Ctrl+click, Shift+click,
/// the arrow keys (with Shift), Home and End, Ctrl+A, and Esc. Delete
/// deletes them, F2 renames, E edits, F marks them as favourites (or no
/// longer), Ctrl+C copies them to the clipboard. A favourite's tile has a
/// heart on it.
///
/// With [search], the bar has a search box (on a phone, it's in the bar
/// above instead): Enter or the down arrow goes from it to what it found,
/// and Esc clears it.
class PictureGrid extends StatefulWidget {
  const PictureGrid({super.key, required this.browser, this.onOpen, this.search, this.searchFocus});

  final Browser browser;

  /// What's typed in the search box, which the app hands on to
  /// [Browser.search]; null for no search box here.
  final TextEditingController? search;

  /// The search box's focus: Ctrl+F asks for it.
  final FocusNode? searchFocus;

  /// On a phone, where there's no preview pane beside the grid: opens the
  /// picture tapped on its own page.
  final ValueChanged<Picture>? onOpen;

  static const tileExtent = 168.0;
  static const _spacing = 8.0;
  static const _sidePadding = 20.0;

  /// Narrower than this (a phone, upright: 360 to 480 wide), the grid's
  /// laid out as a phone's gallery: see [_Metrics.phone].
  static const compactWidth = 500.0;

  /// The size (longest side, in pixels) the tiles last got their thumbnails
  /// at. Asked for at this size elsewhere (by the preview, to show while
  /// the picture itself is read), a tile's thumbnail is there already,
  /// rather than got again at another size.
  ///
  /// Told after the grid's drawn, not while it's built, and listened to by
  /// what shows the thumbnails elsewhere: a preview built before the grid
  /// (opened with a picture, or the layout changed) catches up with it.
  /// Each grid tells it only when its own tiles' size changes, so two at
  /// once (one beneath a page pushed over it) don't keep undoing each other.
  static final thumbnailSize = ValueNotifier<int>(256);

  @override
  State<PictureGrid> createState() => _PictureGridState();
}

class _PictureGridState extends State<PictureGrid> {
  final _focus = FocusNode(debugLabel: 'PictureGrid');
  final _scroll = ScrollController();

  final _headerKey = GlobalKey();

  /// The grid's layout, columns and row height, as last laid out.
  var _metrics = _Metrics.pc;

  /// The size this grid last told [PictureGrid.thumbnailSize].
  int? _toldThumbnailSize;
  var _columns = 1;
  var _rowExtent = PictureGrid.tileExtent + _Metrics.pc.captionHeight + PictureGrid._spacing;

  Browser get browser => widget.browser;

  /// What the grid's drawn from: the browser, and which are favourites.
  late final _shown = Listenable.merge([widget.browser, Favourites.instance]);

  @override
  void dispose() {
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _tap(Picture picture) {
    _focus.requestFocus();
    if (browser.picking) return browser.togglePicked(picture);
    final keys = HardwareKeyboard.instance;
    browser.click(picture, toggle: keys.isControlPressed, range: keys.isShiftPressed);
    if (widget.onOpen case final open? when !keys.isControlPressed && !keys.isShiftPressed) open(picture);
  }

  /// On a phone, a long press: starts picking pictures, or picks another.
  void _longPress(Picture picture) {
    if (widget.onOpen == null) return;
    HapticFeedback.selectionClick();
    browser.picking ? browser.togglePicked(picture) : browser.startPicking(picture);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    // Typed into the search box (in the bar, inside the grid): its own.
    // Otherwise E would edit, Delete delete, and Ctrl+A select pictures.
    if (widget.searchFocus?.hasFocus ?? false) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final shift = keys.isShiftPressed;
    void move(int by) {
      browser.moveFocus(by, extend: shift);
      _reveal();
    }

    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowRight:
        move(1);
      case LogicalKeyboardKey.arrowLeft:
        move(-1);
      case LogicalKeyboardKey.arrowDown:
        browser.focusAt(_rowStep(down: true), extend: shift);
        _reveal();
      case LogicalKeyboardKey.arrowUp:
        browser.focusAt(_rowStep(down: false), extend: shift);
        _reveal();
      case LogicalKeyboardKey.home:
        browser.focusEdge(last: false, extend: shift);
        _reveal();
      case LogicalKeyboardKey.end:
        browser.focusEdge(last: true, extend: shift);
        _reveal();
      case LogicalKeyboardKey.keyA when keys.isControlPressed:
        browser.selectAll();
      case LogicalKeyboardKey.keyC when keys.isControlPressed && browser.canCopyToClipboard:
        copyToClipboard(context, browser);
      case LogicalKeyboardKey.escape:
        browser.clearSelection();
      case LogicalKeyboardKey.delete when browser.canDelete:
        deleteSelection(context, browser);
      case LogicalKeyboardKey.f2 when browser.canChangeSelection && browser.selectedCount == 1:
        renameFocused(context, browser);
      case LogicalKeyboardKey.keyE when canEdit(browser):
        editFocused(context, browser);
      // (Ctrl+F is the search's: left to go on to the app.)
      case LogicalKeyboardKey.keyF when !keys.isControlPressed && browser.canFavourite:
        browser.toggleFavourite();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Done typing a search: back to the pictures, with [toResults] (Enter,
  /// or the down arrow) the first it found focused if none is, so the
  /// arrow keys carry on from there.
  void _leaveSearch({required bool toResults}) {
    _focus.requestFocus();
    if (!toResults) return;
    if (browser.focused == null) browser.focusAt(0);
    _reveal();
  }

  // --- Months ---------------------------------------------------------------

  List<_Section>? _sectionsCache;
  List<Picture>? _sectionsFor;

  /// The grid's runs of pictures, one per heading the location puts them
  /// under: a month, or (in Memories) a day in a year.
  List<_Section> get _sections {
    if (identical(_sectionsFor, browser.pictures) && _sectionsCache != null) return _sectionsCache!;
    final pictures = browser.pictures;
    final location = browser.location;
    final sections = <_Section>[];
    var start = 0;
    var group = pictures.isEmpty ? 0 : location.group(pictures.first);
    for (var i = 1; i <= pictures.length; i++) {
      final next = i == pictures.length ? null : location.group(pictures[i]);
      if (next != group) {
        sections.add(_Section(pictures, start, i - start, group, location.groupLabel(group)));
        start = i;
        if (next != null) group = next;
      }
    }
    _sectionsFor = pictures;
    return _sectionsCache = sections;
  }

  /// The picture a row up or down from the focused one, in the same column
  /// where there is one; across into the next or last month's rows.
  int _rowStep({required bool down}) {
    final index = browser.focusedIndex;
    if (index == null) return 0;
    final sections = _sections;
    final s = sections.indexWhere((section) => index < section.start + section.count);
    final section = sections[s];
    final cell = index - section.start;
    final (row, column) = (cell ~/ _columns, cell % _columns);
    int at(_Section section, int row) => section.start + (row * _columns + column).clamp(0, section.count - 1);
    if (down) {
      if ((row + 1) * _columns < section.count) return at(section, row + 1);
      return s + 1 < sections.length ? at(sections[s + 1], 0) : index;
    }
    if (row > 0) return at(section, row - 1);
    if (s == 0) return index;
    final previous = sections[s - 1];
    return at(previous, (previous.count - 1) ~/ _columns);
  }

  List<double> _topsCache = const [];
  (List<_Section>, int, double, _Metrics)? _topsFor;

  /// How tall [section] is: its heading, then its rows of tiles, with room
  /// between them but not after the last, as the grid lays them out.
  double _sectionExtent(_Section section) =>
      _sectionHeaderHeight + ((section.count + _columns - 1) ~/ _columns) * _rowExtent - _metrics.spacing;

  /// Where each of [_sections] starts, down from the end of the header.
  List<double> get _sectionTops {
    final sections = _sections;
    if (_topsFor case (final of, final columns, final row, final metrics)
        when identical(of, sections) && columns == _columns && row == _rowExtent && identical(metrics, _metrics)) {
      return _topsCache;
    }
    final tops = <double>[];
    var top = 0.0;
    for (final section in sections) {
      tops.add(top);
      top += _sectionExtent(section);
    }
    _topsFor = (sections, _columns, _rowExtent, _metrics);
    return _topsCache = tops;
  }

  /// The header's height, as last laid out: 0 before it's been.
  double _headerHeight() {
    final box = _headerKey.currentContext?.findRenderObject() as RenderBox?;
    return box != null && box.hasSize ? box.size.height : 0;
  }

  /// The heading of the pictures at the top of the grid, scrolled [offset]
  /// down (just under the header and their heading, which stay there): what
  /// the scroller says.
  String? _labelAt(double offset) {
    final sections = _sections;
    if (sections.isEmpty) return null;
    final tops = _sectionTops;
    // The last to start at or above it.
    var (low, high) = (0, tops.length - 1);
    while (low < high) {
      final middle = (low + high + 1) ~/ 2;
      if (tops[middle] <= offset) {
        low = middle;
      } else {
        high = middle - 1;
      }
    }
    return sections[low].label;
  }

  /// Scrolls the focused picture into view.
  void _reveal() {
    final index = browser.focusedIndex;
    if (index == null || !_scroll.hasClients) return;
    final header = _headerHeight();
    final sections = _sections;
    final s = sections.indexWhere((section) => index < section.start + section.count);
    if (s < 0) return;
    final section = sections[s];
    final top = header + _sectionTops[s] + _sectionHeaderHeight + ((index - section.start) ~/ _columns) * _rowExtent;
    final bottom = top + _rowExtent;
    final view = _scroll.position;
    // The header and the month's heading stay at the top, over what's
    // scrolled under them: the row's to be below them.
    final covered = header + _sectionHeaderHeight;
    final double? target = top < view.pixels + covered
        ? top - covered
        : bottom > view.pixels + view.viewportDimension
        ? bottom - view.viewportDimension
        : null;
    if (target != null) {
      _scroll.jumpTo(target.clamp(0, view.maxScrollExtent));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _onKey,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final m = _metrics = constraints.maxWidth < PictureGrid.compactWidth ? _Metrics.phone : _Metrics.pc;
          // As SliverGridDelegateWithMaxCrossAxisExtent lays out tiles.
          final width = constraints.maxWidth - 2 * m.sidePadding;
          _columns = (width / (m.tileExtent + m.spacing)).ceil().clamp(1, 1000);
          _rowExtent = (width - m.spacing * (_columns - 1)) / _columns + m.captionHeight + m.spacing;
          return ShownListenableBuilder(
            listenable: _shown,
            builder: (context, _) => DateScroller(
              controller: _scroll,
              compact: m.compact,
              topInset: _headerHeight,
              labelAt: _labelAt,
              child: GestureDetector(
                // A click on empty space clears the selection.
                onTap: () {
                  _focus.requestFocus();
                  browser.clearSelection();
                },
                behavior: HitTestBehavior.translucent,
                child: CustomScrollView(
                  controller: _scroll,
                  // The scroller's in place of the scroll bar a PC would
                  // have (only the grid's: the chips' rows keep theirs).
                  scrollBehavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                  // Tiles are made, and their thumbnails asked for, most of a
                  // screenful before they're scrolled to (rather than a few
                  // rows): at an easy pace they're there to see as they come
                  // into view, not filled in after.
                  scrollCacheExtent: const ScrollCacheExtent.viewport(0.75),
                  slivers: [
                    // Stays put while the pictures scroll under it.
                    PinnedHeaderSliver(
                      child: _Header(
                        key: _headerKey,
                        browser: browser,
                        metrics: m,
                        search: switch ((widget.search, widget.searchFocus)) {
                          (final controller?, final focusNode?) => _SearchField(
                            controller: controller,
                            focusNode: focusNode,
                            onDone: _leaveSearch,
                          ),
                          _ => null,
                        },
                      ),
                    ),
                    ..._content(context),
                    const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  List<Widget> _content(BuildContext context) {
    if (browser.loading) {
      return const [SliverFillRemaining(child: Center(child: CircularProgressIndicator()))];
    }
    if (browser.error case final error?) {
      return [
        SliverFillRemaining(
          child: MessageView(icon: Icons.folder_off_outlined, text: error),
        ),
      ];
    }
    if (browser.pictures.isEmpty) {
      // Still looking, with nothing found yet: the header says so.
      if (browser.work != null) return const [];
      // There are pictures; the search finds none of them.
      if (browser.total > 0 && browser.query.trim().isNotEmpty) {
        return [
          SliverFillRemaining(
            child: MessageView(
              icon: Icons.search_off_rounded,
              text:
                  'Nothing here matches “${browser.query.trim()}”.\n'
                  'Search by a picture\'s name, its folder, the camera that took it, '
                  'its type, or the month it was taken (“March 2021”).',
            ),
          ),
        ];
      }
      return [
        SliverFillRemaining(
          child: MessageView(
            icon: Icons.image_not_supported_outlined,
            text: browser.location.emptyText,
            action: switch (browser.location.emptyAction) {
              final action? => (
                label: action.label,
                onPressed: () async {
                  await action.onPressed();
                  await browser.refresh();
                },
              ),
              null => null,
            },
          ),
        ),
      ];
    }
    final m = _metrics;
    // Decoded at about the tiles' size, so thousands of photos stay light.
    final thumbnailSize = (m.tileExtent * MediaQuery.devicePixelRatioOf(context)).round();
    if (thumbnailSize != _toldThumbnailSize) {
      _toldThumbnailSize = thumbnailSize;
      WidgetsBinding.instance.addPostFrameCallback((_) => PictureGrid.thumbnailSize.value = thumbnailSize);
    }
    final sections = _sections;
    final headingStyle = Theme.of(context).textTheme.titleMedium;
    if (_slivers case (final of, final metrics, final size, final columns, final row, final style, final slivers)
        when identical(of, sections) &&
            identical(metrics, m) &&
            size == thumbnailSize &&
            columns == _columns &&
            row == _rowExtent &&
            identical(style, headingStyle)) {
      return slivers;
    }
    final slivers = _sectionSlivers(sections, m, thumbnailSize, headingStyle);
    _slivers = (sections, m, thumbnailSize, _columns, _rowExtent, headingStyle, slivers);
    return slivers;
  }

  /// The months' slivers, as last made, with what they were made from.
  ///
  /// Made again only when the pictures or the layout change, not on every
  /// click: Memories has a heading for each day of each year, thousands of
  /// them, and making them all again each time a picture was swiped to in
  /// the viewer (the grid's still there under it) took a phone a tenth of a
  /// second, a stutter on every swipe. Handed the same slivers, Flutter
  /// leaves them be. What a click does change (which tile is selected or
  /// focused, which are favourites) each tile on screen follows itself, and
  /// only while the grid's page is on top (see [ShownListenableBuilder]).
  (List<_Section>, _Metrics, int, int, double, TextStyle?, List<Widget>)? _slivers;

  List<Widget> _sectionSlivers(List<_Section> sections, _Metrics m, int thumbnailSize, TextStyle? headingStyle) {
    final favourites = Favourites.instance;
    return [
      // A month: its heading stays at the top, under the header, while its
      // pictures scroll, until the next month's pushes it off. Keyed by
      // month, so as months are found and put in above, each month's tiles
      // stay with their pictures (and their thumbnails keep loading) rather
      // than being handed others'. By the group, not its heading: two lots
      // of look-alikes can have the same heading ("2 alike · 3.1 MB").
      for (final section in sections)
        _OnlyNear(
          key: ValueKey(('section', section.group)),
          extent: _sectionExtent(section),
          sliver: SliverMainAxisGroup(
            slivers: [
              PinnedHeaderSliver(
                child: Container(
                  height: _sectionHeaderHeight,
                  color: AppColors.background,
                  padding: EdgeInsets.fromLTRB(m.textIndent, 16, m.sidePadding, 0),
                  child: Text(section.label, style: headingStyle),
                ),
              ),
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: m.sidePadding),
                // Built as they scroll into view: a drive can hold tens of thousands.
                sliver: SliverGrid.builder(
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: m.tileExtent,
                    mainAxisSpacing: m.spacing,
                    crossAxisSpacing: m.spacing,
                    // A square picture, with its name under it on a PC.
                    mainAxisExtent: _rowExtent - m.spacing,
                  ),
                  itemCount: section.count,
                  // Likewise each tile, keyed by its picture.
                  findChildIndexCallback: (key) => switch (key) {
                    ValueKey<String>(:final value) => section.indexOf(value),
                    _ => null,
                  },
                  itemBuilder: (_, i) {
                    final picture = section.pictures[section.start + i];
                    // Following the selection and favourites itself: see [_slivers].
                    return ShownListenableBuilder(
                      key: ValueKey(picture.id),
                      listenable: _shown,
                      builder: (_, _) => _PictureTile(
                        picture: picture,
                        metrics: m,
                        thumbnailSize: thumbnailSize,
                        // On a phone, shown as picked only while picking: the last one
                        // opened is selected too, for the viewer.
                        selected: browser.isSelected(picture) && (!m.compact || browser.picking),
                        focused: !m.compact && picture.id == browser.focused?.id,
                        favourite: picture is LocalPicture && favourites.contains(picture.id),
                        onTap: () => _tap(picture),
                        onLongPress: () => _longPress(picture),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
    ];
  }
}

/// The height of a month's heading.
const _sectionHeaderHeight = 48.0;

/// A month of the grid ([sliver]), laid out only while it's on screen or
/// about to be; elsewhere it's just its [extent], with nothing in it made.
///
/// Flutter's grid always makes its first tile, wherever it is, so each
/// month far down the grid kept a tile (and its thumbnail) at the ready, and
/// was laid out again whenever the grid was. With a few hundred months that
/// went unnoticed, but Memories has a heading for each day of each year:
/// thousands of tiles nobody could see, and a tenth of a second or more each
/// time the grid was laid out (on a swipe in the viewer, or back from it).
/// Their thumbnails were asked for too, after those on screen, and as the
/// newest asked for go first (see [Gallery.thumbnail]), opening Memories on
/// a phone left the screen's tiles empty for seconds, or dropped and tried
/// again later.
class _OnlyNear extends SingleChildRenderObjectWidget {
  const _OnlyNear({super.key, required this.extent, required Widget sliver}) : super(child: sliver);

  /// How tall [sliver] is laid out: see [_PictureGridState._sectionExtent].
  final double extent;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderOnlyNear(extent);

  @override
  void updateRenderObject(BuildContext context, _RenderOnlyNear renderObject) => renderObject.extent = extent;
}

class _RenderOnlyNear extends RenderSliver with RenderObjectWithChildMixin<RenderSliver> {
  _RenderOnlyNear(this._extent);

  double _extent;
  set extent(double value) {
    if (value == _extent) return;
    _extent = value;
    markNeedsLayout();
  }

  /// Whether the month was laid out this time round, so it can be drawn and
  /// tapped: only then.
  var _near = false;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! SliverPhysicalParentData) child.parentData = SliverPhysicalParentData();
  }

  @override
  void performLayout() {
    final child = this.child;
    // What's on screen and kept ready either side of it, from the month's
    // own top: past its end, or not reaching its start, it's not near.
    final from = constraints.scrollOffset + constraints.cacheOrigin;
    final wasNear = _near;
    _near = child != null && from < _extent && from + constraints.remainingCacheExtent > 0;
    if (child == null || !_near) {
      // Just gone out of reach: laid out once more, as if scrolled past, so
      // the grid lets go of all the tiles it had made (it does only as it's
      // laid out, and below the screen it would keep its first). Scrolled
      // all the way through, every month would otherwise keep its tiles.
      if (wasNear) {
        child?.layout(
          constraints.copyWith(
            // Well past its end: just at it, the grid would keep its last row.
            scrollOffset: _extent + constraints.viewportMainAxisExtent,
            overlap: 0,
            cacheOrigin: 0,
            remainingPaintExtent: 0,
            remainingCacheExtent: 0,
          ),
          parentUsesSize: true,
        );
      }
      geometry = SliverGeometry(scrollExtent: _extent, maxPaintExtent: _extent);
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    geometry = child.geometry;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_near && child!.geometry!.visible) context.paintChild(child!, offset);
  }

  @override
  bool hitTestChildren(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) =>
      _near &&
      child!.geometry!.visible &&
      child!.hitTest(result, mainAxisPosition: mainAxisPosition, crossAxisPosition: crossAxisPosition);

  @override
  double childMainAxisPosition(RenderSliver child) => 0;

  @override
  double childScrollOffset(RenderObject child) => 0;

  @override
  void applyPaintTransform(RenderObject child, Matrix4 transform) {}

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (_near && child != null) visitor(child!);
  }
}

/// How the grid's laid out: on a PC, tiles with room between and their
/// names under them; on a phone, as its own gallery, square thumbnails edge
/// to edge, four or so across, without names.
class _Metrics {
  const _Metrics._(this.tileExtent, this.spacing, this.sidePadding, this.captionHeight, this.compact);

  static const pc = _Metrics._(PictureGrid.tileExtent, PictureGrid._spacing, PictureGrid._sidePadding, 26, false);
  static const phone = _Metrics._(100, 2, 0, 0, true);

  /// The widest a tile gets.
  final double tileExtent;
  final double spacing;
  final double sidePadding;

  /// The room under a tile for its name; 0 for none.
  final double captionHeight;
  final bool compact;

  /// Where the header and the months' headings start.
  double get textIndent => compact ? 16 : sidePadding + 4;
}

/// A month of the grid: [count] pictures from [start] in [pictures], under
/// [label].
class _Section {
  _Section(this.pictures, this.start, this.count, this.group, this.label);

  final List<Picture> pictures;
  final int start;
  final int count;

  /// The location's number for its heading (see [Location.group]): each
  /// section's own.
  final int group;
  final String label;

  Map<String, int>? _indexes;

  /// Where the picture [id] is in this month; null if it isn't.
  int? indexOf(String id) => (_indexes ??= {for (var i = 0; i < count; i++) pictures[start + i].id: i})[id];
}

class _Header extends StatelessWidget {
  const _Header({super.key, required this.browser, required this.metrics, this.search});

  final Browser browser;
  final _Metrics metrics;

  /// The search box, beside the title; null for none.
  final Widget? search;

  @override
  Widget build(BuildContext context) {
    final location = browser.location;
    final count = browser.pictures.length;
    final all = browser.total;
    final selected = browser.selectedCount;
    final text = Theme.of(context).textTheme;
    // Pinned over the pictures as they scroll: opaque, with a line under it.
    return DecoratedBox(
      decoration: const BoxDecoration(
        color: AppColors.background,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      child: Padding(
        padding: metrics.compact
            ? EdgeInsets.fromLTRB(metrics.textIndent, 4, 0, 10)
            : EdgeInsets.fromLTRB(metrics.textIndent, 16, 20, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // On a phone, the bar above already says where this is.
            if (!metrics.compact)
              Row(
                children: [
                  Expanded(child: Text(location.title, style: text.headlineSmall, overflow: TextOverflow.ellipsis)),
                  if (search case final search?) ...[
                    const SizedBox(width: 16),
                    SizedBox(width: 260, child: search),
                  ],
                ],
              )
            // A narrow grid beside the preview has no bar above it: the
            // search box goes on a row of its own.
            else if (search case final search?)
              Padding(padding: const EdgeInsets.fromLTRB(0, 8, 16, 8), child: search),
            Text(
              [
                location.subtitle,
                if (count > 0 && count != all)
                  '${_thousands(count)} of ${_thousands(all)} pictures'
                else if (count > 0)
                  '${_thousands(count)} ${count == 1 ? 'picture' : 'pictures'}',
                // On a phone, the bar above says it while picking.
                if (selected > 1 && !metrics.compact) '$selected selected',
              ].join('  ·  '),
              style: text.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
            if (location.switchable) _SourceChips(browser: browser, oneRow: metrics.compact),
            _KindChips(browser: browser, oneRow: metrics.compact),
            _CameraChips(browser: browser, oneRow: metrics.compact),
            _TypeChips(browser: browser, oneRow: metrics.compact),
            if (metrics.compact)
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: _Progress(browser: browser),
              )
            else
              _Progress(browser: browser),
          ],
        ),
      ),
    );
  }
}

/// Looks through the pictures here, by name, folder, camera, kind, type and
/// month (see [Picture.matches]), as it's typed: in the bar over the grid.
/// Enter or the down arrow goes to what it found ([onDone], toResults);
/// Esc clears it, or if it's clear, goes back to the pictures.
class _SearchField extends StatelessWidget {
  const _SearchField({required this.controller, required this.focusNode, required this.onDone});

  final TextEditingController controller;
  final FocusNode focusNode;
  final void Function({required bool toResults}) onDone;

  @override
  Widget build(BuildContext context) {
    final round = BorderRadius.circular(AppRadius.large);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            controller.text.isEmpty ? onDone(toResults: false) : controller.clear(),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => onDone(toResults: true),
      },
      child: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) => TextField(
          controller: controller,
          focusNode: focusNode,
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => onDone(toResults: true),
          style: const TextStyle(fontSize: 14),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'Search',
            hintStyle: const TextStyle(color: AppColors.textTertiary),
            prefixIcon: const Icon(Icons.search_rounded, size: 20, color: AppColors.textSecondary),
            prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 36),
            suffixIcon: value.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear (Esc)',
                    icon: const Icon(Icons.close_rounded, size: 18),
                    color: AppColors.textSecondary,
                    visualDensity: VisualDensity.compact,
                    onPressed: controller.clear,
                  ),
            filled: true,
            fillColor: AppColors.surfaceHigh,
            contentPadding: const EdgeInsets.symmetric(vertical: 10),
            border: OutlineInputBorder(borderRadius: round, borderSide: BorderSide.none),
            enabledBorder: OutlineInputBorder(borderRadius: round, borderSide: BorderSide.none),
            focusedBorder: OutlineInputBorder(
              borderRadius: round,
              borderSide: const BorderSide(color: AppColors.accent),
            ),
          ),
        ),
      ),
    );
  }
}

/// The kinds of picture there are here (JPG, PNG, GIF...), with how many of
/// each, to show only some: none chosen, all are. Only when there's more
/// than one kind to choose between.
class _TypeChips extends StatelessWidget {
  const _TypeChips({required this.browser, required this.oneRow});

  final Browser browser;

  /// In one row that scrolls sideways (on a phone), rather than wrapped.
  final bool oneRow;

  @override
  Widget build(BuildContext context) {
    final counts = browser.typeCounts;
    if (counts.length < 2 && browser.types.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: _Chips(
        oneRow: oneRow,
        spacing: 6,
        children: [
          FilterChip(
            label: const Text('All'),
            selected: browser.types.isEmpty,
            showCheckmark: false,
            visualDensity: VisualDensity.compact,
            onSelected: (_) => browser.showAllTypes(),
          ),
          for (final (type, count) in counts)
            FilterChip(
              label: Text('$type  ${_thousands(count)}'),
              selected: browser.types.contains(type),
              showCheckmark: false,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => browser.toggleType(type),
            ),
        ],
      ),
    );
  }
}

/// The cameras and phones the pictures here were taken on ("Nikon D40",
/// "OPPO Find X9 Pro"), with how many each took, to show only some: none
/// chosen, all are ("All" lets go of every one chosen). Only
/// when there's a choice to make: more than one
/// camera, or one and pictures that don't say (screenshots, downloads).
///
/// The most used few, then a chip for the rest, as a drive's pictures may
/// have come from dozens of cameras: a camera chosen is shown whatever.
class _CameraChips extends StatefulWidget {
  const _CameraChips({required this.browser, required this.oneRow});

  final Browser browser;
  final bool oneRow;

  /// How many are shown before "more".
  static const _few = 6;

  @override
  State<_CameraChips> createState() => _CameraChipsState();
}

class _CameraChipsState extends State<_CameraChips> {
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final browser = widget.browser;
    final counts = browser.cameraCounts;
    final chosen = browser.cameras;
    final choice = counts.length > 1 || (counts.length == 1 && browser.unknownCameraCount > 0);
    if (!choice && chosen.isEmpty) return const SizedBox.shrink();
    // Two or so left over aren't worth a chip of their own to get to.
    final folded = !_all && counts.length > _CameraChips._few + 2;
    final shown = folded
        ? [
            for (final (i, entry) in counts.indexed)
              if (i < _CameraChips._few || chosen.contains(entry.$1)) entry,
          ]
        : counts;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: _Chips(
        oneRow: widget.oneRow,
        spacing: 6,
        children: [
          FilterChip(
            label: const Text('All'),
            selected: chosen.isEmpty,
            showCheckmark: false,
            visualDensity: VisualDensity.compact,
            onSelected: (_) => browser.showAllCameras(),
          ),
          for (final (camera, count) in shown)
            FilterChip(
              label: Text('$camera  ${_thousands(count)}'),
              selected: chosen.contains(camera),
              showCheckmark: false,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => browser.toggleCamera(camera),
            ),
          if (folded)
            ActionChip(
              avatar: const Icon(Icons.expand_more_rounded, size: 16),
              label: Text('${counts.length - shown.length} more'),
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _all = true),
            )
          else if (_all && counts.length > _CameraChips._few + 2)
            ActionChip(
              avatar: const Icon(Icons.expand_less_rounded, size: 16),
              label: const Text('Fewer'),
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _all = false),
            ),
        ],
      ),
    );
  }
}

/// Photos or screenshots, with how many of each (see [pictureKind]): only
/// when there are both.
class _KindChips extends StatelessWidget {
  const _KindChips({required this.browser, required this.oneRow});

  final Browser browser;
  final bool oneRow;

  @override
  Widget build(BuildContext context) {
    final counts = browser.kindCounts;
    if (counts.length < 2 && browser.kind == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: _Chips(
        oneRow: oneRow,
        spacing: 6,
        children: [
          for (final (kind, count) in counts)
            FilterChip(
              avatar: Icon(
                kind == 'Screenshots' ? Icons.screenshot_monitor_rounded : Icons.photo_camera_outlined,
                size: 16,
              ),
              label: Text('$kind  ${_thousands(count)}'),
              selected: browser.kind == kind,
              showCheckmark: false,
              visualDensity: VisualDensity.compact,
              onSelected: (on) => browser.showKind(on ? kind : null),
            ),
        ],
      ),
    );
  }
}

/// Chips wrapped onto as many rows as they need or, with [oneRow], in one
/// that scrolls sideways.
class _Chips extends StatefulWidget {
  const _Chips({required this.oneRow, required this.spacing, required this.children, this.chosen});

  final bool oneRow;
  final double spacing;
  final List<Widget> children;

  /// In one row, the chip that's chosen (an album, say), by its key: scrolled
  /// to whenever another is chosen, so it's in view. (Come back to the
  /// Albums tab on WhatsApp's, the row started at the camera's, and nothing
  /// said WhatsApp's was chosen.)
  final GlobalKey? chosen;

  @override
  State<_Chips> createState() => _ChipsState();
}

class _ChipsState extends State<_Chips> {
  final _scroll = ScrollController();

  /// The chip last scrolled to.
  GlobalKey? _revealed;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls the row so [chip] is all in view, if it isn't.
  void _reveal(GlobalKey chip) {
    final box = chip.currentContext?.findRenderObject() as RenderBox?;
    final row = context.findRenderObject() as RenderBox?;
    if (!mounted || box == null || row == null || !box.hasSize || !_scroll.hasClients) return;
    final left = box.localToGlobal(Offset.zero, ancestor: row).dx;
    final right = left + box.size.width;
    const margin = 16.0;
    final double? to = left < 0
        ? _scroll.offset + left - margin
        : right > row.size.width
        ? _scroll.offset + right - row.size.width + margin
        : null;
    if (to == null) return;
    _scroll.animateTo(
      to.clamp(0, _scroll.position.maxScrollExtent),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final spacing = widget.spacing;
    if (!widget.oneRow) return Wrap(spacing: spacing, runSpacing: spacing, children: widget.children);
    if (widget.chosen case final chosen? when chosen != _revealed) {
      _revealed = chosen;
      // Once it's laid out.
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(chosen));
    }
    return SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.only(right: 16),
      child: Row(
        children: [
          for (final (i, chip) in widget.children.indexed) ...[if (i > 0) SizedBox(width: spacing), chip],
        ],
      ),
    );
  }
}

/// [n] with thousands set apart: 57,821.
String _thousands(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

/// How the looking and sorting are getting on: a bar that moves while
/// pictures are being found (there's no knowing how many are left), and
/// fills as they're sorted; then a tick, for a few seconds, once all's done.
class _Progress extends StatefulWidget {
  const _Progress({required this.browser});

  final Browser browser;

  @override
  State<_Progress> createState() => _ProgressState();
}

class _ProgressState extends State<_Progress> {
  /// What's said now, and how many times what's said has changed: each
  /// change fades in under a key of its own, so one that comes back while
  /// it's still fading out isn't two of the same at once.
  Key? _shown;
  var _changes = 0;

  @override
  Widget build(BuildContext context) {
    final browser = widget.browser;
    final style = Theme.of(context).textTheme.bodySmall;
    final Widget child;
    if (browser.work case final work?) {
      final count = browser.pictures.length;
      final progress = browser.progress;
      child = Column(
        key: ValueKey(work),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(switch (work) {
            Work.looking => 'Looking for pictures…  ${_thousands(count)} found so far',
            Work.sorting => 'Sorting by date taken…  ${((progress ?? 0) * 100).floor()}%',
            Work.cameras => 'Finding which camera took each…  ${((progress ?? 0) * 100).floor()}%',
          }, style: style),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(value: progress, minHeight: 4, backgroundColor: AppColors.surfaceHigh),
          ),
        ],
      );
    } else if (browser.finished case final finished?) {
      child = Row(
        key: const ValueKey('finished'),
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(color: AppColors.accent, shape: BoxShape.circle),
            child: Padding(
              padding: EdgeInsets.all(2),
              child: Icon(Icons.check_rounded, size: 14, color: AppColors.onAccent),
            ),
          ),
          const SizedBox(width: 8),
          Text(finished, style: style?.copyWith(color: AppColors.accent)),
        ],
      );
    } else {
      child = const SizedBox.shrink(key: ValueKey('nothing'));
    }
    if (child.key != _shown) {
      _shown = child.key;
      _changes++;
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 250),
      child: Padding(key: ValueKey((_shown, _changes)), padding: const EdgeInsets.only(top: 12), child: child),
    );
  }
}

/// The drives on this PC, or the phones connected to it, to choose whose
/// pictures to show. Looked for again every few seconds, so a USB drive or a
/// phone shows up when it's plugged in, goes when it's taken out, and opens
/// once it's unlocked.
class _SourceChips extends StatefulWidget {
  const _SourceChips({required this.browser, required this.oneRow});

  final Browser browser;

  /// In one row that scrolls sideways (on a phone), rather than wrapped.
  final bool oneRow;

  @override
  State<_SourceChips> createState() => _SourceChipsState();
}

class _SourceChipsState extends State<_SourceChips> {
  var _sources = const <Location>[];
  late final Timer _timer;
  var _looking = false;

  /// Each chip's key, by its source: the chosen one's is scrolled to.
  final _keys = <Location, GlobalKey>{};

  Browser get browser => widget.browser;

  @override
  void initState() {
    super.initState();
    _look();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _look());
  }

  Future<void> _look() async {
    if (_looking) return;
    _looking = true;
    final current = browser.location;
    List<Location> sources;
    try {
      sources = await current.sources();
    } on Object {
      sources = const [];
    } finally {
      _looking = false;
    }
    // Switched away meanwhile: this was another's.
    if (!mounted || browser.location != current) return;
    if (!listEquals(sources, _sources)) setState(() => _sources = sources);
    if (sources.contains(current)) return;
    // What's showing has gone (unplugged), or changed (a phone unlocked):
    // the same one as it is now, else another, else none.
    final instead =
        sources.where((source) => source.sameSource(current)).firstOrNull ??
        sources.firstOrNull ??
        current.withoutSources;
    if (instead != null && instead != current) await browser.open(instead);
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_sources.isEmpty) return const SizedBox.shrink();
    for (final source in _sources) {
      _keys.putIfAbsent(source, GlobalKey.new);
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _Chips(
        oneRow: widget.oneRow,
        spacing: 8,
        chosen: _keys[browser.location],
        children: [
          for (final source in _sources)
            ChoiceChip(
              key: _keys[source],
              avatar: Icon(source.chipIcon, size: 18),
              label: Text(source.chipLabel),
              selected: source == browser.location,
              onSelected: (_) {
                if (source != browser.location) browser.open(source);
              },
            ),
        ],
      ),
    );
  }
}

/// A tile: a square picture with its name under it, as in Photos; on a
/// phone, just the picture, as in its gallery.
class _Tile extends StatelessWidget {
  const _Tile({
    required this.name,
    required this.metrics,
    required this.onTap,
    this.onLongPress,
    required this.child,
    this.border = BorderSide.none,
  });

  final String name;
  final _Metrics metrics;
  final VoidCallback onTap;

  /// On a phone, to start picking pictures.
  final VoidCallback? onLongPress;
  final Widget child;
  final BorderSide border;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(metrics.compact ? 2 : AppRadius.art);
    final picture = Container(
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: border == BorderSide.none ? null : Border.fromBorderSide(border),
      ),
      child: ClipRRect(borderRadius: radius, child: child),
    );
    if (metrics.captionHeight == 0) {
      return InkWell(onTap: onTap, onLongPress: onLongPress, borderRadius: radius, child: picture);
    }
    return InkWell(
      onTap: onTap,
      borderRadius: radius,
      hoverColor: AppColors.hover,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: picture),
          SizedBox(
            height: metrics.captionHeight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 0),
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PictureTile extends StatelessWidget {
  const _PictureTile({
    required this.picture,
    required this.metrics,
    required this.thumbnailSize,
    required this.selected,
    required this.focused,
    required this.favourite,
    required this.onTap,
    this.onLongPress,
  });

  final Picture picture;
  final _Metrics metrics;

  /// The thumbnail's longest side, in pixels.
  final int thumbnailSize;
  final bool selected;

  /// The one in the preview pane, which the arrow keys move from: outlined
  /// even when Ctrl+click has taken it out of the selection.
  final bool focused;

  /// Marked with a heart: a heart in its corner.
  final bool favourite;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return _Tile(
      name: picture.name,
      metrics: metrics,
      onTap: onTap,
      onLongPress: onLongPress,
      border: selected
          ? const BorderSide(color: AppColors.accent, width: 3)
          : focused
          ? const BorderSide(color: AppColors.textSecondary, width: 1.5)
          : BorderSide.none,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(
            color: AppColors.surface,
            child: _Thumbnail(picture: picture, size: thumbnailSize),
          ),
          if (favourite)
            Positioned(
              left: metrics.compact ? 4 : 6,
              bottom: metrics.compact ? 4 : 6,
              child: Icon(
                Icons.favorite_rounded,
                size: metrics.compact ? 14 : 18,
                color: Colors.white,
                // Seen over a bright picture as well as a dark one.
                shadows: const [Shadow(color: Color(0x99000000), blurRadius: 4)],
              ),
            ),
          if (selected)
            const Positioned(
              top: 8,
              right: 8,
              child: DecoratedBox(
                decoration: BoxDecoration(color: AppColors.accent, shape: BoxShape.circle),
                child: Padding(
                  padding: EdgeInsets.all(2),
                  child: Icon(Icons.check_rounded, size: 16, color: AppColors.onAccent),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A tile's thumbnail. One that wasn't got for want of time (given up on
/// while the PC was busy looking through a drive, or dropped behind newer
/// asks) is asked for again while its tile's still shown, rather than
/// shown as a picture that can't be opened.
class _Thumbnail extends StatefulWidget {
  const _Thumbnail({required this.picture, required this.size});

  final Picture picture;
  final int size;

  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  /// Times it's been asked for again: a new [Image] each time, as the same
  /// picture's image wouldn't be looked for again otherwise.
  var _tries = 0;
  Timer? _retry;

  /// Asked for again at most this many times, a little later each time.
  static const _maxTries = 5;

  @override
  void didUpdateWidget(_Thumbnail old) {
    super.didUpdateWidget(old);
    if (old.picture.id != widget.picture.id || old.size != widget.size) {
      _retry?.cancel();
      _tries = 0;
    }
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  Widget _failed(Object error) {
    final again = error is NativeImagingException && (error.cancelled || error.timedOut) && _tries < _maxTries;
    if (!again) return UndecodableImage(name: widget.picture.name);
    if (_retry?.isActive != true) {
      _retry = Timer(Duration(seconds: 1 << _tries), () {
        if (!mounted) return;
        // The failure's kept otherwise, and handed back as is.
        PaintingBinding.instance.imageCache.evict(widget.picture.thumbnail(widget.size));
        setState(() => _tries++);
      });
    }
    return const SizedBox.expand();
  }

  @override
  Widget build(BuildContext context) => Image(
    key: ValueKey(_tries),
    image: widget.picture.thumbnail(widget.size),
    fit: BoxFit.cover,
    errorBuilder: (_, error, _) => _failed(error),
  );
}

/// In place of a picture that couldn't be drawn (a broken file, or HEIC
/// without Windows' HEIF extension): an icon and its type.
class UndecodableImage extends StatelessWidget {
  const UndecodableImage({super.key, required this.name, this.error, this.explain = false});

  /// The file's name, for its type.
  final String name;
  final Object? error;

  /// Says why, under the icon (in the preview pane, which has the room).
  final bool explain;

  String get _reason {
    if (error case NativeImagingException(missingCodec: true)) {
      return switch (p.extension(name).toLowerCase()) {
        '.heic' || '.heif' =>
          'Windows needs the HEIF Image Extensions and HEVC Video Extensions from the Microsoft Store to show this.',
        '.avif' => 'Windows needs the AV1 Video Extension from the Microsoft Store to show this.',
        _ => 'Windows needs the Raw Image Extension from the Microsoft Store to show this.',
      };
    }
    return 'This picture couldn\'t be opened. It may be damaged.';
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.image_outlined, size: 40, color: AppColors.textTertiary),
            const SizedBox(height: 4),
            Text(
              p.extension(name).replaceFirst('.', '').toUpperCase(),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textTertiary),
            ),
            if (explain) ...[
              const SizedBox(height: 12),
              Text(_reason, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }
}

/// A centred icon and message, for empty and failed folders.
class MessageView extends StatelessWidget {
  const MessageView({super.key, required this.icon, required this.text, this.action});

  final IconData icon;
  final String text;

  /// A button under the message: what can be done about it.
  final EmptyAction? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: AppColors.textTertiary),
            const SizedBox(height: 12),
            Text(text, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodyMedium),
            if (action case final action?) ...[
              const SizedBox(height: 20),
              FilledButton(onPressed: action.onPressed, child: Text(action.label)),
            ],
          ],
        ),
      ),
    );
  }
}
