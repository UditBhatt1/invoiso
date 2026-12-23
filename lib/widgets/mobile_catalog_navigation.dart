import 'package:flutter/material.dart';
import 'package:invoiso/l10n/app_localizations.dart';

bool useMobileCatalog(BuildContext context, double width) =>
    width < 700 ||
    (Theme.of(context).platform == TargetPlatform.android &&
        MediaQuery.sizeOf(context).shortestSide < 600);

typedef CatalogCategory = ({
  String label,
  int count,
  IconData icon,
  Color accent
});

class CatalogOverviewHeader extends StatelessWidget {
  const CatalogOverviewHeader({
    super.key,
    required this.title,
    required this.menu,
    required this.primaryAction,
  });

  final Widget title;
  final Widget menu;
  final Widget primaryAction;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title,
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: primaryAction),
            const SizedBox(width: 8),
            SizedBox.square(dimension: 48, child: menu),
          ]),
        ],
      );
}

class CatalogSummaryGrid extends StatelessWidget {
  const CatalogSummaryGrid({
    super.key,
    required this.categories,
    required this.onSelected,
  });

  final List<CatalogCategory> categories;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelStyle = theme.textTheme.titleSmall!;
    final valueStyle = theme.textTheme.headlineSmall!;
    return LayoutBuilder(builder: (context, constraints) {
      const gap = 8.0;
      const padding = 12.0;
      final labelWidth = MediaQuery.textScalerOf(context).scale(110);
      final columns =
          constraints.maxWidth < 2 * (labelWidth + 2 * padding) + gap ? 1 : 2;
      final width = (constraints.maxWidth - (columns - 1) * gap) / columns;
      double maxTextHeight(TextStyle style, Iterable<String> values) {
        var height = 0.0;
        for (final value in values) {
          final painter = TextPainter(
            text: TextSpan(text: value, style: style),
            textScaler: MediaQuery.textScalerOf(context),
            textDirection: Directionality.of(context),
          )..layout(maxWidth: width - padding * 2);
          if (painter.height > height) height = painter.height;
          painter.dispose();
        }
        return height.ceilToDouble();
      }

      final labels = maxTextHeight(labelStyle, categories.map((c) => c.label));
      final values =
          maxTextHeight(valueStyle, categories.map((c) => '${c.count}'));
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: [
          for (final (index, category) in categories.indexed)
            SizedBox(
              width: width,
              child: Material(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(color: theme.colorScheme.outlineVariant),
                ),
                color: theme.colorScheme.surface,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => onSelected(index),
                  child: Padding(
                    padding: const EdgeInsets.all(padding),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Icon(category.icon,
                                size: 20, color: category.accent),
                            const Icon(Icons.chevron_right, size: 20),
                          ],
                        ),
                        const SizedBox(height: 6),
                        SizedBox(
                          height: values,
                          child: Text('${category.count}', style: valueStyle),
                        ),
                        SizedBox(
                          height: labels,
                          child: Text(category.label, style: labelStyle),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    });
  }
}

class CatalogCustomizationNotice extends StatelessWidget {
  const CatalogCustomizationNotice({
    super.key,
    required this.title,
    required this.onOpen,
    required this.onDismiss,
  });

  final String title;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    return Material(
      color: theme.colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: onOpen,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Row(
                    children: [
                      Icon(Icons.tune,
                          size: 18,
                          color: theme.colorScheme.onSecondaryContainer),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(title,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                  color:
                                      theme.colorScheme.onSecondaryContainer))),
                    ],
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: l10n.actionDismiss,
            onPressed: onDismiss,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }
}

class CatalogResultsPage extends StatelessWidget {
  const CatalogResultsPage({
    super.key,
    required this.title,
    required this.search,
    required this.scrollController,
    required this.rowCount,
    required this.rowBuilder,
    required this.pagination,
    required this.loading,
    required this.error,
    required this.emptyMessage,
    required this.onRetry,
  });

  final String title;
  final Widget search;
  final ScrollController scrollController;
  final int rowCount;
  final IndexedWidgetBuilder rowBuilder;
  final Widget pagination;
  final bool loading;
  final String? error;
  final String emptyMessage;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(builder: (context, constraints) {
          final short = constraints.maxHeight <
              MediaQuery.textScalerOf(context).scale(96);
          final toolbar = Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                child: search,
              ),
              SizedBox(
                  height: 3,
                  child: loading ? const LinearProgressIndicator() : null),
            ],
          );
          final results = CustomScrollView(
            controller: scrollController,
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              if (short) SliverToBoxAdapter(child: toolbar),
              if (error != null || (!loading && rowCount == 0))
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(error ?? emptyMessage,
                              textAlign: TextAlign.center),
                          if (error != null)
                            TextButton(
                              onPressed: onRetry,
                              child: Text(
                                  AppLocalizations.of(context)!.actionRetry),
                            ),
                        ],
                      ),
                    ),
                  ),
                )
              else ...[
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  sliver: SliverList.builder(
                      itemCount: rowCount, itemBuilder: rowBuilder),
                ),
                if (rowCount > 0) SliverToBoxAdapter(child: pagination),
              ],
            ],
          );
          return short
              ? results
              : Column(children: [toolbar, Expanded(child: results)]);
        }),
      ),
    );
  }
}

/// Keeps form actions reachable on short screens and above the keyboard.
class CatalogFormLayout extends StatelessWidget {
  const CatalogFormLayout({
    super.key,
    required this.header,
    required this.body,
    required this.footer,
    this.fill = true,
  });

  final Widget header;
  final Widget body;
  final Widget footer;
  final bool fill;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final short =
          constraints.maxHeight < MediaQuery.textScalerOf(context).scale(260);
      if (short) {
        return SingleChildScrollView(
            child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [header, body, footer],
        ));
      }
      final scroll = SingleChildScrollView(child: body);
      return Column(
        mainAxisSize: fill ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          if (fill) Expanded(child: scroll) else Flexible(child: scroll),
          footer,
        ],
      );
    });
  }
}
