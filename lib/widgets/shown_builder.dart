import 'package:flutter/widgets.dart';

/// As [ListenableBuilder], but while its page is under another (a picture
/// opened full screen over the grid), it isn't built again: what it built
/// last is kept, and it's built afresh once its page is on top again.
///
/// Only its own [listenable]'s changes are left. When what's above it builds
/// it again (the window's resized, or the location's listed again with a
/// dialog open over the grid), it's built then, so it never shows a layout
/// that no longer fits.
///
/// Swiping through pictures in the viewer selects each in turn, and the grid
/// under it, with thousands of headings in Memories, was built and laid out
/// again for every one: a stutter on each swipe, for a grid no one could see.
class ShownListenableBuilder extends StatefulWidget {
  const ShownListenableBuilder({super.key, required this.listenable, required this.builder, this.child});

  final Listenable listenable;
  final TransitionBuilder builder;
  final Widget? child;

  @override
  State<ShownListenableBuilder> createState() => _ShownListenableBuilderState();
}

class _ShownListenableBuilderState extends State<ShownListenableBuilder> {
  /// What was built last, given again while under another page, so nothing
  /// below it is built again.
  Widget? _built;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_changed);
  }

  @override
  void didUpdateWidget(ShownListenableBuilder old) {
    super.didUpdateWidget(old);
    if (old.listenable != widget.listenable) {
      old.listenable.removeListener(_changed);
      widget.listenable.addListener(_changed);
    }
    // Handed something new to build: what was built last is out of date.
    if (!identical(old.builder, widget.builder) || !identical(old.child, widget.child)) _built = null;
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_changed);
    super.dispose();
  }

  /// Whether its page was the one on top (or it's on no page, as in tests)
  /// when last built. Built again whenever that changes, as [build] depends
  /// on it, so it's never out of date for long.
  ///
  /// Kept rather than looked up when a change comes: a change can come as
  /// the widget's being taken away (a tile scrolled out of reach), when
  /// looking up its page is an error.
  var _onTop = true;

  // Under another page: left until it's on top again.
  void _changed() {
    if (_onTop) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _onTop = ModalRoute.isCurrentOf(context) ?? true;
    if (!_onTop && _built != null) return _built!;
    return _built = widget.builder(context, widget.child);
  }
}
