import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/utils/localization_extension.dart';
import '../../../../../data/models/online_gallery/lfn_gallery.dart';
import '../../../../../data/services/lfn/lfn_client.dart';
import '../../../../../data/services/online_gallery/lfn_gallery_access.dart';
import '../../../../providers/online_gallery_dependencies.dart';
import '../../../../providers/online_gallery_provider.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/settings/lfn_account_entry.dart';
import 'online_gallery_toolbar.dart';

class LfnRatingControl extends ConsumerStatefulWidget {
  const LfnRatingControl({super.key, required this.compact});
  final bool compact;

  @override
  ConsumerState<LfnRatingControl> createState() => _LfnRatingControlState();
}

class _LfnRatingControlState extends ConsumerState<LfnRatingControl> {
  static const _enableR17 = 'enable-r17';
  static final _levels = LfnGalleryPolicy.levels.toSet();
  LfnGalleryAccess? _saving;

  static String _code(String level) =>
      level == 'general' ? 'G' : level.toUpperCase();

  @override
  Widget build(BuildContext context) {
    ref.watch(onlineGalleryNotifierProvider.select((s) => s.lfnScope));
    final access = ref.watch(lfnGalleryAccessProvider);
    final scope = access.scope;
    final policy = access.policy;
    final l = context.l10n;
    final enabled = _levels.where(policy.allows).toSet();
    final active = enabled.map(_code).join('/');
    final guest = access.session == null;
    final all = enabled.length == _levels.length;
    final condensed =
        widget.compact && MediaQuery.textScalerOf(context).scale(12) > 18;
    final label = switch (enabled.length) {
      0 => l.onlineGallery_ratingLabel,
      _ when all => l.onlineGallery_all,
      > 1 when condensed => '${_code(enabled.first)} +${enabled.length - 1}',
      _ => active,
    };
    return OnlineGalleryRatingDropdown(
      // PopupMenuButton invokes its *latest* callback when a route closes.
      // Detach the old button if a different account or policy takes over.
      key: ValueKey(scope),
      compact: widget.compact,
      busy: identical(_saving, access),
      availableRatings: _levels,
      selectedRatings: policy.ratings,
      effectiveRatings: enabled,
      buttonLabel: label,
      tooltip: [
        l.lfnGalleryRating,
        if (active.isNotEmpty) active,
        l.lfnGalleryPolicy,
      ].join(' · '),
      notice: !guest && (!policy.restricted || !policy.gore)
          ? l.lfnGalleryAdultConfirm
          : null,
      options: _options(policy, guest: guest, all: all),
      onToggle: (value) => _toggle(access, scope, value),
    );
  }

  List<GalleryRatingOption> _options(
    LfnGalleryPolicy policy, {
    required bool guest,
    required bool all,
  }) {
    final l = context.l10n;
    final groups = [
      if (!policy.restricted) 'R17/R18',
      if (!policy.gore) 'R18G',
    ];
    final pendingR17 = !policy.restricted && policy.ratings.contains('r17');
    final enable = guest ? l.auth_login : l.lfnGalleryEnable;
    String? openGroup(bool open, String warning) {
      if (open) return null;
      return guest ? l.auth_login : '$enable · $warning';
    }

    return [
      GalleryRatingOption(
        'all',
        l.onlineGallery_all,
        action: switch (groups.length) {
          0 =>
            all
                ? '${l.common_reset} · ${LfnGalleryPolicy.defaults.map(_code).join('/')}'
                : null,
          _ when guest => l.lfnGalleryGuest,
          _ => '$enable ${groups.join(' · ')}',
        },
      ),
      GalleryRatingOption(
        'general',
        'G ${l.onlineGallery_ratingGeneral}',
        color: Colors.green,
      ),
      const GalleryRatingOption('r13', 'R13', color: Colors.amber),
      GalleryRatingOption(
        'r17',
        'R17',
        color: Colors.orange,
        action: !policy.restricted && !pendingR17 ? enable : null,
      ),
      // Keep the checked local R17 filter removable even before site consent.
      if (pendingR17)
        GalleryRatingOption(
          _enableR17,
          l.lfnGalleryEnableR17,
          action: guest ? l.auth_login : null,
        ),
      GalleryRatingOption(
        'r18',
        'R18',
        color: Colors.red,
        action: openGroup(policy.restricted, l.lfnGalleryR18Warning),
      ),
      GalleryRatingOption(
        'r18g',
        'R18G',
        color: Colors.deepPurple,
        action: openGroup(policy.gore, l.lfnGalleryGoreWarning),
      ),
    ];
  }

  bool _current(LfnGalleryAccess access) =>
      identical(ref.read(lfnGalleryAccessProvider), access) && access.isCurrent;

  Future<void> _toggle(
    LfnGalleryAccess access,
    String scope,
    String value,
  ) async {
    if (!mounted ||
        !_current(access) ||
        scope != access.scope ||
        identical(_saving, access)) {
      return;
    }
    final policy = access.policy;
    final next = {...policy.ratings};
    final selectAll = value == 'all' && !_levels.every(policy.allows);
    if (value == 'all') {
      next
        ..clear()
        ..addAll(selectAll ? _levels : LfnGalleryPolicy.defaults);
    } else if (value == _enableR17) {
      next.add('r17');
    } else if (_levels.contains(value)) {
      if (!next.remove(value)) next.add(value);
    } else {
      return;
    }
    if (next.isEmpty || (policy.allows(value) && !next.any(policy.available))) {
      return;
    }

    final enableR17 =
        selectAll ||
        value == _enableR17 ||
        value == 'r17' && next.contains('r17');
    final confirm = policy.needsConfirmation(next, enableR17: enableR17);
    if (confirm) {
      if (access.session == null) {
        await showLfnAccountEntry(context);
        return;
      }
      // A stored selection can arrive before the latest server flags. Never
      // approve an unrelated group on behalf of this menu action.
      final restricted = policy.needsRestricted(next, enableR17: enableR17);
      final gore = !policy.gore && next.contains('r18g');
      if (!selectAll &&
          (restricted && !enableR17 && value != 'r18' ||
              gore && value != 'r18g')) {
        AppToast.error(context, context.l10n.lfnGallerySiteUnavailable);
        return;
      }
    }
    setState(() => _saving = access);
    try {
      await access.applyRatings(
        next,
        adultConfirmed: confirm,
        enableR17: enableR17,
      );
    } on LfnException catch (error) {
      if (!mounted || !_current(access)) return;
      final l = context.l10n;
      AppToast.error(context, switch (error.status) {
        401 => l.networkError_authFailed,
        403 => l.lfnGallerySiteUnavailable,
        _ => l.lfnGallerySaveFailed,
      });
    } catch (_) {
      if (!mounted || !_current(access)) return;
      AppToast.error(context, context.l10n.lfnGallerySaveFailed);
    } finally {
      if (mounted && identical(_saving, access)) setState(() => _saving = null);
    }
  }
}
