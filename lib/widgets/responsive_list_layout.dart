import 'package:flutter/material.dart';
import 'package:invoiso/l10n/app_localizations.dart';

/// Gives a title or search field the full width when the controls need room.
class ResponsiveListToolbar extends StatelessWidget {
  const ResponsiveListToolbar({
    super.key,
    required this.primary,
    required this.actions,
  });

  final Widget primary;
  final Wrap actions;

  @override
  Widget build(BuildContext context) {
    if (actions.children.isEmpty) return primary;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 640) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [primary, const SizedBox(height: 10), actions],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: primary),
            const SizedBox(width: 10),
            Flexible(child: actions),
          ],
        );
      },
    );
  }
}

/// A compact catalog entry with a dedicated edit target and details on tap.
class MobileCatalogRow extends StatelessWidget {
  const MobileCatalogRow({
    super.key,
    required this.title,
    required this.details,
    required this.onView,
    required this.onEdit,
    this.actions = const [],
    this.badges = const [],
    this.leading,
    this.moreActions,
    this.onLongPress,
    this.selected = false,
  });

  final String title;
  final List<String> details;
  final VoidCallback onView;
  final VoidCallback? onEdit;
  final List<PopupMenuEntry<VoidCallback>> actions;
  final List<Widget> badges;
  final Widget? leading;
  final Widget? moreActions;
  final VoidCallback? onLongPress;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      shape: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      leading: leading,
      selected: selected,
      selectedTileColor: scheme.primary.withValues(alpha: 0.08),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: details.isEmpty && badges.isEmpty
          ? null
          : Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [for (final detail in details) Text(detail), ...badges],
            ),
      onTap: onView,
      onLongPress: onLongPress,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (onEdit != null)
            IconButton(
              onPressed: onEdit,
              icon: Icon(Icons.edit_outlined, color: scheme.primary),
              tooltip: l10n.actionEdit,
            ),
          if (moreActions != null)
            moreActions!
          else if (actions.isNotEmpty)
            PopupMenuButton<VoidCallback>(
              tooltip: l10n.invoiceMgmtMoreActionsTooltip,
              onSelected: (action) => action(),
              itemBuilder: (_) => actions,
            ),
        ],
      ),
    );
  }
}

/// Keeps fields full width in narrow dialogs and aligned in wider forms.
class ResponsiveFormFields extends StatelessWidget {
  const ResponsiveFormFields(
      {super.key, required this.stack, required this.fields});

  final bool stack;
  final List<Widget> fields;

  @override
  Widget build(BuildContext context) {
    return Flex(
      direction: stack ? Axis.vertical : Axis.horizontal,
      mainAxisSize: stack ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment:
          stack ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
      spacing: 12,
      children: [
        for (final field in fields)
          if (stack) field else Expanded(child: field)
      ],
    );
  }
}
