import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:native_imaging/native_imaging.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../services/browser.dart';
import '../services/places.dart';
import '../services/update_check.dart';
import '../theme.dart';
import '../widgets/picture_actions.dart';
import '../widgets/picture_grid.dart';
import '../widgets/preview_pane.dart';
import '../widgets/shown_builder.dart';
import 'settings_screen.dart';

/// From this window width up, the tabs run down the side and the preview
/// pane sits beside the grid. Narrower (a phone), the tabs are in a drawer
/// and a picture opens on its own page.
const wideLayoutWidth = 840.0;

enum _Tab {
  pictures('Pictures', Icons.photo_library_outlined, Icons.photo_library_rounded),
  favourites('Favourites', Icons.favorite_border_rounded, Icons.favorite_rounded),
  albums('Albums', Icons.photo_album_outlined, Icons.photo_album_rounded),
  drives('Drives', Icons.storage_outlined, Icons.storage_rounded),
  memories('Memories', Icons.auto_awesome_outlined, Icons.auto_awesome_rounded),
  external('External', Icons.usb_outlined, Icons.usb_rounded),
  phone('Phone', Icons.smartphone_outlined, Icons.smartphone_rounded),
  settings('Settings', Icons.settings_outlined, Icons.settings_rounded);

  const _Tab(this.label, this.icon, this.selectedIcon);

  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, this.open});

  /// A folder or picture to start with, rather than Pictures.
  final String? open;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final _browser = Browser(_home);
  var _tab = _Tab.pictures;

  /// What the Pictures tab shows: on a PC, the Pictures folder; on a phone,
  /// every picture in its gallery.
  static Location get _home => Platform.isAndroid ? const AndroidGallery() : PhotoLibrary(picturesFolder);

  /// What the Favourites tab shows: on a phone, its gallery's; on a PC,
  /// wherever they are.
  static Location get _favourites =>
      Platform.isAndroid ? const FavouritePictures(within: AndroidGallery()) : const FavouritePictures();

  /// On a phone, back in the app: the gallery's looked at again, for access
  /// given in Settings meanwhile, or pictures taken.
  AppLifecycleListener? _lifecycle;

  /// Drives and phones are Windows' (Android's are on the way). Favourites,
  /// Albums and Memories are on both: on a phone, of the gallery's pictures;
  /// on a PC, of those in Pictures and on the drives inside it.
  static final _tabs = [
    for (final tab in _Tab.values)
      if (Platform.isWindows ||
          const {_Tab.pictures, _Tab.favourites, _Tab.albums, _Tab.memories, _Tab.settings}.contains(tab))
        tab,
  ];

  /// The tabs down the side, with Settings kept apart at the bottom.
  static final _railTabs = _tabs.where((t) => t != _Tab.settings).toList();

  /// The drive the Drives tab, and the External tab, showed last; and the
  /// album the Albums tab did.
  PhotoLibrary? _lastInternal;
  PhotoLibrary? _lastExternal;
  AlbumKind? _lastAlbum;

  /// What's plugged in, by what tells each apart (a drive's root and label,
  /// a phone's serial): counted on the External and Phone tabs, and said
  /// when something new is.
  var _externals = <String, PhotoLibrary>{};
  var _phones = <String, Phone>{};

  /// The drives inside the PC, as last looked.
  var _internals = <PhotoLibrary>[];

  /// Whether the drives and phones have been looked for yet: until then, a
  /// tab asks for them itself.
  var _devicesKnown = false;
  Timer? _watcher;

  /// What a second copy of Glide was started with, from Windows.
  static const _openChannel = MethodChannel('glide/open');

  /// What's typed in the search box, searched for as it's typed: over the
  /// grid on a PC, in the bar on a phone (one box at a time, so they share
  /// this and [_searchFocus], and what's typed stays when the window's made
  /// narrower or wider).
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'Search');

  /// On a phone, whether the bar's the search box: opened with its button,
  /// closed with Back. Shown while there's a search, too.
  var _searching = false;

  bool get _searchShown => _searching || _search.text.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => _browser.search(_search.text));
    _browser.addListener(_noteLast);
    // Finding and sorting a drive's or phone's pictures can take a while:
    // said when it's done.
    _browser.onFinished = (message) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    };
    _openFirst();
    if (Platform.isAndroid) {
      _lifecycle = AppLifecycleListener(
        onResume: () {
          if (_browser.location case AndroidGallery() || Memories() || FavouritePictures() || Album()) {
            // Pictures may have been taken or deleted meanwhile.
            _browser.location.forget();
            _browser.refresh();
          }
        },
      );
    }
    if (Platform.isWindows) {
      _openChannel.setMethodCallHandler(_openFromOutside);
      // Windows holds on to what a second copy hands over until now: sent
      // before this handler was set, it would have been lost.
      _openChannel.invokeMethod<void>('ready').catchError((Object _) {});
      _watch(quietly: true);
      _watcher = Timer.periodic(const Duration(seconds: 3), (_) => _watch());
    }
    _checkForUpdate();
  }

  /// Says so when a newer Glide is out, with a link to download it.
  Future<void> _checkForUpdate() async {
    final version = await UpdateCheck.newerVersion();
    if (version == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Glide $version is out'),
        action: SnackBarAction(
          label: 'Download',
          onPressed: () => launchUrl(releasesPage, mode: LaunchMode.externalApplication),
        ),
        // Gone after a while even so (with an action, it'd stay till clicked).
        persist: false,
        duration: const Duration(seconds: 10),
      ),
    );
  }

  void _noteLast() {
    switch (_browser.location) {
      case PhotoLibrary(:final drive?) && final library:
        if (drive.external) {
          _lastExternal = library;
        } else {
          _lastInternal = library;
        }
      case Album(:final kind):
        _lastAlbum = kind;
      default:
    }
  }

  /// Looks for USB drives, memory cards and phones being plugged in or taken
  /// out, offering to open what's new.
  Future<void> _watch({bool quietly = false}) async {
    // A drive spinning up, or a phone that's busy, can keep the last look
    // waiting: no more piled up behind it meanwhile.
    if (_watching) return;
    _watching = true;
    try {
      await _lookForDevices(quietly: quietly);
    } finally {
      _watching = false;
    }
  }

  var _watching = false;

  Future<void> _lookForDevices({required bool quietly}) async {
    Map<String, PhotoLibrary> externals;
    Map<String, Phone> phones;
    try {
      final drives = await PhotoLibrary.allDrives();
      externals = {
        for (final library in drives)
          if (library.drive!.external) '${library.path}|${library.drive!.label}': library,
      };
      _internals = [
        for (final library in drives)
          if (!library.drive!.external) library,
      ];
      phones = {for (final phone in await Phones.list()) phone.serial: phone};
    } on Object {
      return; // asked again shortly
    }
    if (!mounted) return;
    _devicesKnown = true;
    final newDrives = [
      for (final MapEntry(:key, :value) in externals.entries)
        if (!_externals.containsKey(key)) value,
    ];
    final newPhones = [
      for (final MapEntry(:key, :value) in phones.entries)
        if (!_phones.containsKey(key)) value,
    ];
    if (externals.length != _externals.length ||
        phones.length != _phones.length ||
        newDrives.isNotEmpty ||
        newPhones.isNotEmpty) {
      setState(() {
        _externals = externals;
        _phones = phones;
      });
    } else {
      _externals = externals;
      _phones = phones;
    }
    if (quietly) return;
    for (final library in newDrives) {
      _connected('${library.title} connected', Icons.usb_rounded, () => _selectTab(_Tab.external, library));
    }
    for (final phone in newPhones) {
      _connected('${phone.name} connected', Icons.smartphone_rounded, () => _selectTab(_Tab.phone));
    }
  }

  void _connected(String message, IconData icon, VoidCallback open) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Icon(icon, size: 20, color: AppColors.accent),
            const SizedBox(width: 12),
            Expanded(child: Text(message)),
          ],
        ),
        action: SnackBarAction(label: 'Open', onPressed: open),
        // Gone after a while even so (with an action, it'd stay till
        // clicked): the tab's badge still says it's there.
        persist: false,
        duration: const Duration(seconds: 6),
      ),
    );
  }

  /// How many of what's on a tab are plugged in: drives, or phones.
  int _count(_Tab tab) => switch (tab) {
    _Tab.external => _externals.length,
    _Tab.phone => _phones.length,
    _ => 0,
  };

  /// The tab's icon, with a badge counting what's plugged in.
  Widget _icon(_Tab tab, {required bool selected}) {
    final count = _count(tab);
    return Badge(
      isLabelVisible: count > 0,
      label: Text('$count'),
      backgroundColor: AppColors.accent,
      textColor: AppColors.onAccent,
      child: Icon(selected ? tab.selectedIcon : tab.icon),
    );
  }

  Future<void> _openFirst() async {
    if (!await _openPath(widget.open)) await _browser.open(_browser.location);
  }

  /// Opens the folder at [path], or the folder of the picture there with
  /// that picture chosen. False if there's nothing there to open.
  Future<bool> _openPath(String? path) async {
    if (path != null && await FileSystemEntity.isDirectory(path)) {
      await _browser.open(PhotoLibrary(p.absolute(path)));
      return true;
    }
    if (path != null && await File(path).exists()) {
      final file = p.absolute(path);
      await _browser.open(PhotoLibrary(p.dirname(file)));
      if (_browser.pictures.where((picture) => picture.id == file).firstOrNull case final picture?) {
        _browser.click(picture);
      }
      return true;
    }
    return false;
  }

  /// Glide opened again while it's running (Open with, in File Explorer):
  /// Windows hands this window the folder or picture instead of starting a
  /// second one (windows/runner/main.cpp). It's shown on the Pictures tab,
  /// under whatever page is open over it (the editor, say).
  Future<void> _openFromOutside(MethodCall call) async {
    if (call.method != 'open' || !mounted) return;
    setState(() => _tab = _Tab.pictures);
    // The picture asked for is shown, whatever was searched for.
    _endSearch();
    await _openPath(call.arguments as String?);
  }

  /// Ctrl+F, or on a phone the search button: to the search box, with what's
  /// in it selected, to type over.
  void _startSearch() {
    if (!_browsing) return;
    // Only the phone's bar is opened as a search box. On a PC the box is
    // over the grid all along, and nothing there would close the bar's
    // again: made narrower later, the window would show an empty search.
    if (MediaQuery.sizeOf(context).width < wideLayoutWidth) setState(() => _searching = true);
    // On a phone, the box is only in the bar from the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchFocus.requestFocus();
      _search.selection = TextSelection(baseOffset: 0, extentOffset: _search.text.length);
    });
  }

  /// Lets go of the search: every picture's shown again.
  void _endSearch() {
    if (_searching) setState(() => _searching = false);
    _search.clear();
  }

  @override
  void dispose() {
    if (Platform.isWindows) _openChannel.setMethodCallHandler(null);
    _watcher?.cancel();
    _lifecycle?.dispose();
    _browser.removeListener(_noteLast);
    _browser.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// Shows [tab]: with [drive], that drive.
  Future<void> _selectTab(_Tab tab, [PhotoLibrary? drive]) async {
    final another = tab != _tab;
    setState(() => _tab = tab);
    // Another tab starts with all its pictures (another drive or phone, on
    // the same tab, keeps the search: see [Browser.query]).
    if (another) _endSearch();
    // Drives and phones are asked for, so what's opened waits on that; it's
    // only opened if the tab's still showing by then.
    Future<void> openOnTab(Location location, {bool lookAgain = true}) async {
      if (mounted && _tab == tab) await _browser.open(location, lookAgain: lookAgain);
    }

    switch (tab) {
      case _Tab.pictures:
        await _browser.open(_home);
      case _Tab.favourites:
        await _browser.open(_favourites);
      case _Tab.albums:
        // On a phone, its gallery's. On a PC, Downloads is looked through
        // on its own as well as with its drive, as it's quick: what's in it
        // shows before the drive's been.
        final from = [
          _home,
          if (Platform.isWindows) ...[PhotoLibrary(downloadsFolder), ...await _internalDrives()],
        ];
        // Opened at once on the one looked at last (or the camera's), so the
        // tab shows it's looking; if that has none once they've been looked
        // through, the first that has, without looking through them again.
        final album = Album(_lastAlbum ?? AlbumKind.camera, from);
        await openOnTab(album);
        if (album.instead case final instead? when _browser.location == album && _browser.pictures.isEmpty) {
          await openOnTab(instead, lookAgain: false);
        }
      case _Tab.memories:
        await openOnTab(Memories([_home, ...await _internalDrives()]));
      case _Tab.drives || _Tab.external:
        final external = tab == _Tab.external;
        // Known from the last look (a few seconds ago), so the tab's shown
        // at once: asking again can wait on a drive spinning up.
        final drives = _devicesKnown
            ? (external ? _externals.values.toList() : _internals)
            : await PhotoLibrary.drives(external: external);
        // The one asked for, else the one looked at last while it's still
        // there, else the first.
        final last = external ? _lastExternal : _lastInternal;
        final Location? open = drive != null && drives.contains(drive)
            ? drive
            : drives.contains(last)
            ? last
            : drives.firstOrNull;
        await openOnTab(open ?? const NoExternalDrive());
      case _Tab.phone:
        // A phone that's ready, if there is one: known from the last look,
        // as asking again waits its turn behind what the phone's reading.
        await openOnTab(_devicesKnown ? PhonePhotos.firstOf(_phones.values) : await PhonePhotos.first());
      case _Tab.settings:
        _browser.clearSelection();
    }
  }

  /// The drives inside this PC: known from the last look, as on the Drives
  /// tab.
  Future<List<PhotoLibrary>> _internalDrives() async =>
      _devicesKnown ? _internals : await PhotoLibrary.drives(external: false);

  bool get _browsing => _tab != _Tab.settings;

  /// The grid, with the search box over it on a PC; on a phone
  /// ([searchInBar]), it's in the bar instead.
  Widget _page({ValueChanged<Picture>? onOpen, bool searchInBar = false}) => _browsing
      ? PictureGrid(
          browser: _browser,
          onOpen: onOpen,
          search: searchInBar ? null : _search,
          searchFocus: searchInBar ? null : _searchFocus,
        )
      : const SettingsScreen();

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.keyF, control: true): _startSearch},
      child: LayoutBuilder(
        builder: (context, constraints) =>
            constraints.maxWidth >= wideLayoutWidth ? _wideLayout() : _narrowLayout(context),
      ),
    );
  }

  /// Sidebar, grid, preview.
  Widget _wideLayout() {
    return Scaffold(
      body: Row(
        children: [
          NavigationRail(
            selectedIndex: _railTabs.contains(_tab) ? _railTabs.indexOf(_tab) : null,
            onDestinationSelected: (i) => _selectTab(_railTabs[i]),
            groupAlignment: -0.9,
            trailing: Expanded(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: IconButton(
                    tooltip: 'Settings',
                    isSelected: _tab == _Tab.settings,
                    icon: const Icon(Icons.settings_outlined),
                    selectedIcon: const Icon(Icons.settings_rounded, color: AppColors.accent),
                    color: AppColors.textSecondary,
                    onPressed: () => _selectTab(_Tab.settings),
                  ),
                ),
              ),
            ),
            destinations: [
              for (final tab in _railTabs)
                NavigationRailDestination(
                  icon: _icon(tab, selected: false),
                  selectedIcon: _icon(tab, selected: true),
                  label: Text(tab.label),
                ),
            ],
          ),
          Expanded(child: _page()),
          // As much room for the picture as for the grid.
          if (_browsing)
            Expanded(
              child: Container(
                decoration: const BoxDecoration(
                  color: AppColors.surface,
                  border: Border(left: BorderSide(color: AppColors.divider)),
                ),
                child: PreviewPane(browser: _browser),
              ),
            ),
        ],
      ),
    );
  }

  /// A phone: tabs in a drawer; a picture opens full screen. While picking
  /// pictures (after a long press), the bar says how many, and shares or
  /// deletes them; Back stops picking. While searching, the bar's the search
  /// box; Back closes it.
  Widget _narrowLayout(BuildContext context) => ShownListenableBuilder(
    listenable: _browser,
    builder: (context, _) => PopScope(
      canPop: !_browser.picking && !_searchShown,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_browser.picking) {
          _browser.stopPicking();
        } else {
          _endSearch();
        }
      },
      child: _narrowScaffold(context),
    ),
  );

  /// The bar as a search box: Back (its arrow) closes it, and lets go of
  /// the search.
  AppBar _searchBar() => AppBar(
    leading: IconButton(tooltip: 'Close search', icon: const Icon(Icons.arrow_back_rounded), onPressed: _endSearch),
    titleSpacing: 0,
    title: TextField(
      controller: _search,
      focusNode: _searchFocus,
      textInputAction: TextInputAction.search,
      style: const TextStyle(fontSize: 17),
      decoration: InputDecoration(
        hintText: 'Search ${_tab.label.toLowerCase()}',
        hintStyle: const TextStyle(color: AppColors.textTertiary),
        border: InputBorder.none,
      ),
    ),
    actions: [
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: _search,
        builder: (context, value, _) => value.text.isEmpty
            ? const SizedBox.shrink()
            : IconButton(tooltip: 'Clear', icon: const Icon(Icons.close_rounded), onPressed: _search.clear),
      ),
      const SizedBox(width: 4),
    ],
  );

  Widget _narrowScaffold(BuildContext context) {
    final picking = _browser.picking;
    final favourite = picking && _browser.selectionIsFavourite;
    final searching = !picking && _browsing && _searchShown;
    return Scaffold(
      appBar: picking
          ? AppBar(
              leading: IconButton(
                tooltip: 'Stop selecting',
                icon: const Icon(Icons.close_rounded),
                onPressed: _browser.stopPicking,
              ),
              // Beside up to five buttons on a phone's width: made smaller to
              // fit, rather than cut short ("2 selec…").
              titleSpacing: 0,
              title: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text('${_browser.selectedCount} selected'),
              ),
              actions: [
                if (_browser.canFavourite)
                  IconButton(
                    tooltip: favourite ? 'Remove from favourites' : 'Add to favourites',
                    icon: favourite
                        ? const Icon(Icons.favorite_rounded, color: AppColors.accent)
                        : const Icon(Icons.favorite_border_rounded),
                    onPressed: _browser.toggleFavourite,
                  ),
                if (canCompare(_browser))
                  IconButton(
                    tooltip: 'Compare',
                    icon: const Icon(Icons.compare_rounded),
                    onPressed: () => compareSelection(context, _browser),
                  ),
                if (canCollage(_browser))
                  IconButton(
                    tooltip: 'Collage',
                    icon: const Icon(Icons.dashboard_outlined),
                    onPressed: () => collageSelection(context, _browser),
                  ),
                if (_browser.canShare)
                  IconButton(tooltip: 'Share', icon: const Icon(Icons.share_outlined), onPressed: _browser.shareSelection),
                if (_browser.canDelete)
                  IconButton(
                    tooltip: 'Delete',
                    icon: const Icon(Icons.delete_outline_rounded),
                    onPressed: () => deleteSelection(context, _browser),
                  ),
                const SizedBox(width: 4),
              ],
            )
          : searching
          ? _searchBar()
          : AppBar(
              title: Text(_tab.label),
              actions: [
                if (_browsing)
                  IconButton(tooltip: 'Search', icon: const Icon(Icons.search_rounded), onPressed: _startSearch),
                const SizedBox(width: 4),
              ],
            ),
      drawer: picking || searching ? null : NavigationDrawer(
        selectedIndex: _tabs.indexOf(_tab),
        onDestinationSelected: (i) {
          Navigator.pop(context);
          _selectTab(_tabs[i]);
        },
        children: [
          const SizedBox(height: 16),
          for (final tab in _tabs)
            NavigationDrawerDestination(
              icon: _icon(tab, selected: false),
              selectedIcon: _icon(tab, selected: true),
              label: Text(tab.label),
            ),
        ],
      ),
      body: _page(
        searchInBar: true,
        onOpen: (picture) {
          Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => PictureViewer(browser: _browser),
            ),
          );
        },
      ),
    );
  }
}
