import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'theme.dart';

/// A bordered surface. Hover lifts its border; [selected] outlines it in the accent.
class AppCard extends StatefulWidget {
  const AppCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(Space.lg),
    this.onTap,
    this.onLongPress,
    this.selected = false,
    this.highlight = false,
    this.color,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool selected;

  /// Something is being dragged over it, say.
  final bool highlight;
  final Color? color;

  @override
  State<AppCard> createState() => _AppCardState();
}

class _AppCardState extends State<AppCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final interactive = widget.onTap != null || widget.onLongPress != null;
    final border = widget.selected || widget.highlight
        ? AppColors.accent
        : (_hover && interactive ? AppColors.borderStrong : AppColors.border);
    final radius = BorderRadius.circular(Radii.lg);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 140),
      decoration: BoxDecoration(
        color: widget.highlight
            ? AppColors.accentSoft
            : widget.color ?? (widget.selected ? const Color(0xFF151933) : AppColors.surface),
        borderRadius: radius,
        border: Border.all(color: border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: radius,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          onHover: interactive ? (h) => setState(() => _hover = h) : null,
          child: Padding(padding: widget.padding, child: widget.child),
        ),
      ),
    );
  }
}

/// Small caps label above a group of things.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.trailing, this.padding = const EdgeInsets.only(bottom: Space.sm)});
  final String text;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.textFaint);
    return Padding(
      padding: padding,
      child: Row(children: [
        Expanded(child: Text(text.toUpperCase(), style: style)),
        ?trailing,
      ]),
    );
  }
}

class StatusDot extends StatelessWidget {
  const StatusDot(this.tone, {super.key, this.size = 8, this.ring});
  final Tone tone;
  final double size;

  /// Drawn around the dot, to set it off from what it sits on (an avatar, say).
  final Color? ring;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: tone.dot,
          shape: BoxShape.circle,
          border: ring == null ? null : Border.all(color: ring!, width: 2),
        ),
      );
}

/// A dot and a word or two: "Online", "USB", "Offline".
class StatusPill extends StatelessWidget {
  const StatusPill(this.label, {super.key, this.tone = Tone.neutral, this.icon});
  final String label;
  final Tone tone;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: tone.soft, borderRadius: BorderRadius.circular(999)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null)
            Icon(icon, size: 13, color: tone.color)
          else
            StatusDot(tone, size: 6),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(color: tone.color, fontWeight: FontWeight.w600),
            ),
          ),
        ]),
      );
}

/// An icon on a soft tinted square: leading art for rows and cards.
class IconTile extends StatelessWidget {
  const IconTile(this.icon, {super.key, this.tone = Tone.accent, this.size = 40, this.iconSize});
  final IconData icon;
  final Tone tone;
  final double size;
  final double? iconSize;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: tone.soft, borderRadius: BorderRadius.circular(size * 0.28)),
        child: Icon(icon, size: iconSize ?? size * 0.5, color: tone.color),
      );
}

/// A page's list, as wide as the page so the mouse wheel scrolls it from anywhere (its side
/// margins too), with its content centred and at most [maxWidth] wide, [padding] included.
class CenteredListView extends StatelessWidget {
  const CenteredListView({super.key, required this.maxWidth, required this.padding, required this.children});
  final double maxWidth;
  final EdgeInsets padding;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final side = c.maxWidth.isFinite ? math.max(0.0, (c.maxWidth - maxWidth) / 2) : 0.0;
        return ListView(
          padding: padding.copyWith(left: padding.left + side, right: padding.right + side),
          children: children,
        );
      });
}

/// Page title (and what it's about) with the page's actions on the right.
class PageHeader extends StatelessWidget {
  const PageHeader({super.key, required this.title, this.subtitle, this.actions = const [], this.bottom});
  final String title;
  final Widget? subtitle;
  final List<Widget> actions;
  final Widget? bottom;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final wide = MediaQuery.sizeOf(context).width >= 600;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: wide ? t.headlineMedium : t.headlineSmall),
            if (subtitle != null) ...[
              const SizedBox(height: 4),
              DefaultTextStyle.merge(style: t.bodyMedium?.copyWith(color: AppColors.textMuted), child: subtitle!),
            ],
          ]),
        ),
        if (actions.isNotEmpty) ...[
          const SizedBox(width: Space.md),
          Wrap(spacing: Space.sm, crossAxisAlignment: WrapCrossAlignment.center, children: actions),
        ],
      ]),
      if (bottom != null) ...[const SizedBox(height: Space.lg), bottom!],
    ]);
  }
}

/// A notice inside a page: "finish setting up this phone", "someone is controlling this PC".
class Callout extends StatelessWidget {
  const Callout({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.tone = Tone.accent,
    this.action,
    this.onTap,
  });
  final IconData icon;
  final String title;
  final String? message;
  final Tone tone;
  final Widget? action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final radius = BorderRadius.circular(Radii.lg);
    return Material(
      color: tone.soft,
      shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: tone.dot.withValues(alpha: 0.35))),
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.md, Space.md),
          child: Row(children: [
            Icon(icon, color: tone.color, size: 22),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(title, style: t.titleSmall),
                if (message != null) ...[
                  const SizedBox(height: 2),
                  Text(message!, style: t.bodySmall),
                ],
              ]),
            ),
            if (action != null) ...[const SizedBox(width: Space.sm), action!],
            if (action == null && onTap != null) const Icon(Icons.chevron_right, color: AppColors.textFaint),
          ]),
        ),
      ),
    );
  }
}

/// Nothing here yet: what this place is for and how to fill it.
class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, this.message, this.action, this.tone = Tone.neutral});
  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;
  final Tone tone;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.xl, vertical: Space.xxl),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            IconTile(icon, tone: tone, size: 56),
            const SizedBox(height: Space.lg),
            Text(title, style: t.titleMedium, textAlign: TextAlign.center),
            if (message != null) ...[
              const SizedBox(height: Space.sm),
              Text(message!, style: t.bodyMedium?.copyWith(color: AppColors.textMuted), textAlign: TextAlign.center),
            ],
            if (action != null) ...[const SizedBox(height: Space.xl), action!],
          ]),
        ),
      ),
    );
  }
}

/// Settings rows that belong together, on one card.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, this.title, required this.children});
  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) rows.add(const Divider(indent: Space.lg, endIndent: Space.lg));
      rows.add(children[i]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (title != null) SectionLabel(title!, padding: const EdgeInsets.fromLTRB(Space.xs, 0, Space.xs, Space.sm)),
      Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(Radii.lg),
          border: Border.all(color: AppColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(type: MaterialType.transparency, child: Column(children: rows)),
      ),
    ]);
  }
}

/// One setting: what it is, what it means, and its control on the right.
class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.iconTone,
    this.trailing,
    this.onTap,
    this.below,
  });
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Tone? iconTone;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// A control that needs the full width (a slider, a segmented button).
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: 13),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            if (icon != null) ...[
              iconTone == null
                  ? SizedBox(width: 24, child: Icon(icon, size: 21, color: AppColors.textMuted))
                  : IconTile(icon!, tone: iconTone!, size: 32),
              const SizedBox(width: Space.lg),
            ],
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w500)),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(subtitle!, style: t.bodySmall),
                ],
              ]),
            ),
            if (trailing != null) ...[const SizedBox(width: Space.md), trailing!],
          ]),
          if (below != null) ...[const SizedBox(height: Space.sm), below!],
        ]),
      ),
    );
  }
}

class SettingsSwitch extends StatelessWidget {
  const SettingsSwitch({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    required this.value,
    required this.onChanged,
    this.below,
  });
  final String title;
  final String? subtitle;
  final IconData? icon;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// Under the text: e.g. the one step still missing for the setting to work.
  final Widget? below;

  @override
  Widget build(BuildContext context) => SettingsTile(
        title: title,
        subtitle: subtitle,
        icon: icon,
        onTap: onChanged == null ? null : () => onChanged!(!value),
        trailing: Switch(value: value, onChanged: onChanged),
        below: below,
      );
}

/// A labelled slider with its value shown on the right.
class SettingsSlider extends StatelessWidget {
  const SettingsSlider({
    super.key,
    required this.title,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    this.divisions,
    required this.onChanged,
    this.subtitle,
    this.icon,
  });
  final String title;
  final String valueLabel;
  final double value, min, max;
  final int? divisions;
  final ValueChanged<double> onChanged;
  final String? subtitle;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => SettingsTile(
        title: title,
        subtitle: subtitle,
        icon: icon,
        trailing: ValueBadge(valueLabel),
        below: SliderTheme(
          data: SliderTheme.of(context).copyWith(padding: const EdgeInsets.symmetric(horizontal: 8)),
          child: Slider(value: value.clamp(min, max), min: min, max: max, divisions: divisions, onChanged: onChanged),
        ),
      );
}

/// A value in a quiet box: "60 fps", "1.5×".
class ValueBadge extends StatelessWidget {
  const ValueBadge(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: AppColors.field, borderRadius: BorderRadius.circular(6)),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: AppColors.text,
                fontWeight: FontWeight.w600,
                fontFeatures: tabular,
              ),
        ),
      );
}

/// A rounded rectangle drawn with dashes: the outline of a drop zone.
class DashedBorder extends StatelessWidget {
  const DashedBorder({super.key, required this.child, this.color = AppColors.borderStrong, this.radius = Radii.lg});
  final Widget child;
  final Color color;
  final double radius;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(painter: _DashPainter(color, radius), child: child);
}

class _DashPainter extends CustomPainter {
  _DashPainter(this.color, this.radius);
  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    final rrect = RRect.fromRectAndRadius((Offset.zero & size).deflate(0.7), Radius.circular(radius));
    final path = Path()..addRRect(rrect);
    final dashed = Path();
    for (final ui.PathMetric m in path.computeMetrics()) {
      var d = 0.0;
      while (d < m.length) {
        dashed.addPath(m.extractPath(d, d + 6), Offset.zero);
        d += 11;
      }
    }
    canvas.drawPath(dashed, paint);
  }

  @override
  bool shouldRepaint(_DashPainter old) => old.color != color || old.radius != radius;
}

/// A compact icon button for toolbars over video: always legible, clearly on or off.
class ToolbarButton extends StatelessWidget {
  const ToolbarButton({super.key, required this.icon, required this.tooltip, required this.onPressed, this.active = false});
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: Material(
          color: active ? AppColors.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.sm),
          child: InkWell(
            borderRadius: BorderRadius.circular(Radii.sm),
            onTap: onPressed,
            child: SizedBox(
              width: 38,
              height: 38,
              child: Icon(icon, size: 20, color: active ? AppColors.accentBright : AppColors.text),
            ),
          ),
        ),
      );
}

/// A floating bar of [ToolbarButton]s over video.
class FloatingToolbar extends StatelessWidget {
  const FloatingToolbar({super.key, required this.children, this.axis = Axis.horizontal});
  final List<Widget> children;
  final Axis axis;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: AppColors.overlay,
          borderRadius: BorderRadius.circular(Radii.md + 2),
          border: Border.all(color: AppColors.borderStrong),
          boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 16, offset: Offset(0, 4))],
        ),
        child: Flex(direction: axis, mainAxisSize: MainAxisSize.min, children: children),
      );
}

/// A thin separator between groups of toolbar buttons.
class ToolbarDivider extends StatelessWidget {
  const ToolbarDivider({super.key, this.axis = Axis.horizontal});
  final Axis axis;

  @override
  Widget build(BuildContext context) => axis == Axis.horizontal
      ? Container(width: 1, height: 22, margin: const EdgeInsets.symmetric(horizontal: 3), color: AppColors.borderStrong)
      : Container(height: 1, width: 22, margin: const EdgeInsets.symmetric(vertical: 3), color: AppColors.borderStrong);
}

/// One choice of a [SlidingSwitch].
class SlideItem<T> {
  const SlideItem(this.value, {required this.label, required this.icon, this.caption, this.badge});
  final T value;
  final String label;
  final IconData icon;
  final String? caption;
  final String? badge; // e.g. how many devices answer that way
}

/// A segmented switch whose highlight slides over to the chosen item.
class SlidingSwitch<T> extends StatelessWidget {
  const SlidingSwitch({super.key, required this.items, required this.value, required this.onChanged, this.itemWidth});
  final List<SlideItem<T>> items;
  final T value;
  final ValueChanged<T> onChanged;

  /// Width of each item at most; null shares out the available width.
  final double? itemWidth;

  @override
  Widget build(BuildContext context) {
    final index = math.max(0, items.indexWhere((e) => e.value == value));
    final h = items.any((e) => e.caption != null) ? 50.0 : 38.0;
    return LayoutBuilder(builder: (context, c) {
      final share = (c.maxWidth - 10) / items.length;
      final w = itemWidth == null ? share : math.min(itemWidth!, share);
      return Container(
        width: w * items.length + 10,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(Radii.lg),
          border: Border.all(color: AppColors.border),
        ),
        child: SizedBox(
          height: h,
          child: Stack(children: [
            AnimatedPositioned(
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              left: w * index,
              top: 0,
              bottom: 0,
              width: w,
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(colors: [Color(0xFF6366F1), Color(0xFF7C5CF6)]),
                  borderRadius: BorderRadius.all(Radius.circular(Radii.md)),
                  boxShadow: [BoxShadow(color: Color(0x596366F1), blurRadius: 14, offset: Offset(0, 4))],
                ),
              ),
            ),
            Row(children: [
              for (final (i, e) in items.indexed)
                SizedBox(
                  width: w,
                  child: _SlideItemView(item: e, selected: i == index, onTap: () => onChanged(e.value)),
                ),
            ]),
          ]),
        ),
      );
    });
  }
}

class _SlideItemView<T> extends StatefulWidget {
  const _SlideItemView({required this.item, required this.selected, required this.onTap});
  final SlideItem<T> item;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SlideItemView<T>> createState() => _SlideItemViewState<T>();
}

class _SlideItemViewState<T> extends State<_SlideItemView<T>> {
  bool _hover = false;
  bool _focus = false;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final e = widget.item;
    final sel = widget.selected;
    final fg = sel ? Colors.white : (_hover ? AppColors.text : AppColors.textMuted);
    return Semantics(
      button: true,
      selected: sel,
      label: e.caption == null ? e.label : '${e.label}, ${e.caption}',
      excludeSemantics: true,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) => setState(() => _hover = v),
        onShowFocusHighlight: (v) => setState(() => _focus = v),
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap())},
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(Radii.md),
              border: Border.all(color: _focus ? AppColors.accentBright : Colors.transparent),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(e.icon, size: 18, color: fg),
              const SizedBox(width: 8),
              Flexible(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(e.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.labelLarge?.copyWith(color: fg, fontWeight: FontWeight.w600)),
                  if (e.caption != null)
                    Text(e.caption!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: t.labelSmall?.copyWith(
                          color: sel ? Colors.white.withValues(alpha: 0.75) : AppColors.textFaint,
                          letterSpacing: 0,
                          fontWeight: FontWeight.w500,
                        )),
                ]),
              ),
              if (e.badge != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: sel ? Colors.white.withValues(alpha: 0.22) : AppColors.field,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(e.badge!, style: t.labelSmall?.copyWith(color: fg, letterSpacing: 0)),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// A little picture of a device - a phone or a monitor - whose screen lights up when
/// it can be reached.
class DeviceGlyph extends StatelessWidget {
  const DeviceGlyph({super.key, required this.phone, required this.lit, this.size = 52});
  final bool phone;
  final bool lit;
  final double size;

  static const _litScreen = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF6366F1), Color(0xFF8B5CF6), Color(0xFF38BDF8)],
  );
  static const _darkScreen = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF232836), Color(0xFF161A24)],
  );

  @override
  Widget build(BuildContext context) {
    final s = size;
    final body = BoxDecoration(
      color: const Color(0xFF0E1118),
      border: Border.all(color: lit ? const Color(0xFF4C4F9E) : AppColors.borderStrong, width: 1.2),
      borderRadius: BorderRadius.circular(phone ? s * 0.15 : s * 0.08),
      boxShadow: lit ? const [BoxShadow(color: Color(0x406366F1), blurRadius: 14, offset: Offset(0, 3))] : null,
    );
    final screen = DecoratedBox(
      decoration: BoxDecoration(
        gradient: lit ? _litScreen : _darkScreen,
        borderRadius: BorderRadius.circular(phone ? s * 0.1 : s * 0.04),
      ),
      child: Center(
        child: Icon(lit ? Icons.hub_rounded : Icons.power_settings_new_rounded,
            size: s * (phone ? 0.26 : 0.24), color: Colors.white.withValues(alpha: lit ? 0.85 : 0.25)),
      ),
    );
    return SizedBox(
      width: s,
      height: s,
      child: phone
          ? Center(
              child: Container(
                width: s * 0.6,
                height: s,
                padding: EdgeInsets.all(s * 0.045),
                decoration: body,
                child: screen,
              ),
            )
          : Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Container(width: s, height: s * 0.64, padding: EdgeInsets.all(s * 0.045), decoration: body, child: screen),
              Container(width: s * 0.09, height: s * 0.09, color: AppColors.borderStrong),
              Container(
                width: s * 0.42,
                height: s * 0.05,
                decoration: BoxDecoration(color: AppColors.borderStrong, borderRadius: BorderRadius.circular(2)),
              ),
            ]),
    );
  }
}
