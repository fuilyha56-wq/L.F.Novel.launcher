import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../data/models/agent/agent_settings.dart';

/// Applies Agent-only reading preferences without changing the app-wide theme.
class AgentChatReadingPreferences extends StatelessWidget {
  const AgentChatReadingPreferences({
    super.key,
    required this.config,
    required this.desktop,
    required this.child,
  });

  static const desktopBaselineScale = 1.15;

  final AgentChatConfig config;
  final bool desktop;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final visualDensity = config.density == AgentChatDensity.compact
        ? const VisualDensity(horizontal: -1, vertical: -1)
        : VisualDensity.standard;

    // Only the media wrapper needs every IME inset. Keep the density theme and
    // its child stable while forwarding actual insets to the composer.
    final content = AgentChatExpansionPreferences(
      key: const ValueKey('agent-chat-reading-preferences'),
      showThinkingContent: config.showThinkingContent,
      collapseStatusBar: config.collapseStatusBar,
      child: child,
    );
    return Theme(
      data: theme.copyWith(visualDensity: visualDensity),
      child: Builder(
        builder: (context) {
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(
              textScaler: _AgentReadingTextScaler(
                media.textScaler,
                config.readingTextScale,
                minimumFactor: desktop ? desktopBaselineScale : 0.8,
              ),
            ),
            child: content,
          );
        },
      ),
    );
  }
}

/// Display defaults only. Even cached transcript widgets receive changes.
class AgentChatExpansionPreferences extends InheritedWidget {
  const AgentChatExpansionPreferences({
    super.key,
    required this.showThinkingContent,
    required this.collapseStatusBar,
    required super.child,
  });

  final bool showThinkingContent;
  final bool collapseStatusBar;

  static AgentChatExpansionPreferences? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<AgentChatExpansionPreferences>();

  @override
  bool updateShouldNotify(AgentChatExpansionPreferences oldWidget) =>
      showThinkingContent != oldWidget.showThinkingContent ||
      collapseStatusBar != oldWidget.collapseStatusBar;
}

final class _AgentReadingTextScaler extends TextScaler {
  const _AgentReadingTextScaler(
    this.delegate,
    this.factor, {
    required this.minimumFactor,
  });

  final TextScaler delegate;
  final double factor;
  final double minimumFactor;

  double _scaledValue(double fontSize) {
    final baselineSize = math.max(
      delegate.scale(fontSize),
      fontSize * minimumFactor,
    );
    return (baselineSize * factor)
        .clamp(fontSize * 0.8, fontSize * 3.0)
        .toDouble();
  }

  @override
  double scale(double fontSize) => _scaledValue(fontSize);

  @override
  double get textScaleFactor => _scaledValue(1);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _AgentReadingTextScaler &&
          other.delegate == delegate &&
          other.factor == factor &&
          other.minimumFactor == minimumFactor;

  @override
  int get hashCode => Object.hash(delegate, factor, minimumFactor);
}
