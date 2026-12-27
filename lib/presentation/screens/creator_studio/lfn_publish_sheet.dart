import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/floating_label_input.dart';
import '../../widgets/settings/lfn_account_entry.dart';
import '../../widgets/tag_chip.dart';
import '../settings/widgets/settings_card.dart';
import 'creator_campaign_rules.dart';
import 'creator_controls.dart';
import 'creator_disclosure.dart';
import 'creator_picker.dart';
import 'creator_state.dart';

/// The viewer supplies the original bytes, never a cleaned copy or thumbnail.
Future<void> showLfnPublishSheet(
  BuildContext context, {
  required Uint8List bytes,
}) async {
  final service = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(creatorServiceProvider);
  if (service == null || !service.session.isCurrent) {
    await showLfnAccountEntry(context);
    return; // Do not resume a submission after an identity change.
  }
  try {
    final media = await service.capture(bytes);
    if (!context.mounted || !service.session.isCurrent) return;
    await openCreatorSubmission(context, service, image: media);
  } catch (error) {
    if (context.mounted && service.session.isCurrent) {
      AppToast.error(context, creatorError(context.l10n, error));
    }
  }
}

Future<void> openCreatorSubmission(
  BuildContext context,
  LfnCreatorService service, {
  CreatorImage? image,
  CreatorHistory? history,
}) async {
  if (!service.session.isCurrent) return;
  final result = await AdaptivePresenter.showForm<bool>(
    context: context,
    title: context.l10n.detail_publishLfn,
    headerScrollsWithContent: true,
    barrierDismissible: false,
    builder: (context, controller) => CreatorScopeGuard(
      service,
      controller,
      _PublishForm(
        service: service,
        image: image,
        history: history,
        controller: controller,
      ),
    ),
  );
  if (result == true && context.mounted && service.session.isCurrent) {
    AppToast.success(context, context.l10n.lfnCreatorSubmitted);
  }
}

class _PublishForm extends ConsumerStatefulWidget {
  const _PublishForm({
    required this.service,
    required this.image,
    required this.history,
    required this.controller,
  });
  final LfnCreatorService service;
  final CreatorImage? image;
  final CreatorHistory? history;
  final ScrollController controller;
  @override
  ConsumerState<_PublishForm> createState() => _PublishFormState();
}

class _PublishFormState extends ConsumerState<_PublishForm> {
  final _title = TextEditingController();
  final _tags = TextEditingController();
  late final _author = TextEditingController(
    text: widget.service.session.displayName,
  );
  late CreatorSource _source = widget.history == null
      ? CreatorSource.local
      : CreatorSource.lfn;
  final _titleFocus = FocusNode();
  final _authorFocus = FocusNode();
  final _tagsFocus = FocusNode();
  final _ratingKey = GlobalKey();
  CreatorRating? _rating;
  CreatorImage? _proof;
  late CreatorDisclosure _disclosure = CreatorDisclosure(
    mode: (widget.image?.prompts ?? widget.history?.prompts) != null
        ? CreatorMode.full
        : CreatorMode.none,
    upscaled: widget.history?.upscaled == true,
  );
  bool _busy = false;
  Object? _error;
  CreatorSubmission? _review;
  List<CreatorWork>? _rechecked;
  bool get _current => mounted && widget.service.session.isCurrent;

  @override
  void dispose() {
    for (final c in [_title, _author, _tags]) {
      c.dispose();
    }
    for (final node in [_titleFocus, _authorFocus, _tagsFocus]) {
      node.dispose();
    }
    super.dispose();
  }

  CreatorSubmission _draft() => CreatorSubmission(
    image: widget.image,
    history: widget.history,
    title: _title.text,
    author: _author.text,
    source: _source,
    rating: _rating,
    tagText: _tags.text,
    disclosure: _disclosure,
    proof: _proof,
  );

  void _scroll({bool top = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current || !widget.controller.hasClients) return;
      if (_error == CreatorIssue.rating && _ratingKey.currentContext != null) {
        Scrollable.ensureVisible(_ratingKey.currentContext!);
        return;
      }
      widget.controller.jumpTo(
        top ? 0 : widget.controller.position.maxScrollExtent,
      );
    });
  }

  void _preview(Iterable<CreatorCampaign> events) {
    final draft = _draft();
    try {
      draft.validate(events);
      FocusScope.of(context).unfocus();
      setState(() {
        _review = draft;
        _error = null;
      });
      _scroll(top: true);
    } catch (error) {
      setState(() => _error = error);
      final focus = {
        CreatorIssue.title: _titleFocus,
        CreatorIssue.author: _authorFocus,
        CreatorIssue.tags: _tagsFocus,
      }[error];
      if (focus != null) {
        focus.requestFocus();
      } else {
        _scroll();
      }
    }
  }

  void _setProof(CreatorImage? proof) {
    final fallbackMode =
        (widget.image?.prompts ?? widget.history?.prompts) != null
            ? CreatorMode.full
            : CreatorMode.none;
    setState(() {
      _proof = proof;
      _error = null;
      _disclosure = CreatorDisclosure(
        mode: proof != null ? CreatorMode.none : fallbackMode,
        upscaled: _disclosure.upscaled,
      );
    });
  }

  static String _canonicalTag(String raw) {
    final tag = raw.trim().toLowerCase();
    return tag == '万圣节' ? 'halloween' : tag;
  }

  void _addCampaignTags(CreatorCampaign event) {
    final current = CreatorSubmission.splitTags(_tags.text);
    final existing = current.map(_canonicalTag).toSet();
    final additions = <String>[
      for (final tag in event.requiredTags)
        if (existing.add(_canonicalTag(tag))) tag,
    ];
    if (event.anyTags.isNotEmpty &&
        !event.anyTags.any((tag) => existing.contains(_canonicalTag(tag)))) {
      additions.add(event.anyTags.first);
    }
    if (additions.isEmpty) return;
    setState(() {
      _tags.text = [...current, ...additions].join(', ');
    });
  }

  Future<void> _addProof() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final media = await pickCreatorImage(widget.service);
      if (!_current || media == null) return;
      if (media.prompts == null) throw CreatorIssue.proof;
      _setProof(media);
    } catch (error) {
      if (_current) setState(() => _error = error);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final draft = _review;
    if (_busy || draft == null || !_current) return;
    setState(() {
      _busy = true;
      _error = null;
      _rechecked = null;
    });
    try {
      await widget.service.publish(draft);
      if (!mounted || !widget.service.session.isCurrent) return;
      refreshStudio(ref, widget.service);
      Navigator.pop(context, true);
    } catch (error) {
      if (!_current) return;
      if (error is LfnException && error.status == 403) {
        try {
          await widget.service.refreshVisibility();
        } catch (_) {
          // The refresh must not suppress the original submission error.
        }
        if (!_current) return;
        ref.invalidate(creatorMineProvider(widget.service));
        ref.invalidate(creatorOptionsProvider(widget.service));
      } else if (error == CreatorIssue.proof) {
        ref.invalidate(creatorOptionsProvider(widget.service));
      }
      setState(() => _error = error);
      _scroll();
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _checkMine() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final service = widget.service;
      final portfolio = await service.mine();
      if (!_current) return;
      ref.invalidate(creatorMineProvider(service));
      final recent = portfolio.byId.values.toList()
        ..sort((a, b) => b.submittedAt.compareTo(a.submittedAt));
      setState(() => _rechecked = recent.take(5).toList());
    } catch (error) {
      if (mounted && widget.service.session.isCurrent) {
        AppToast.error(context, creatorError(context.l10n, error));
      }
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  void _back() {
    if (_review == null) {
      Navigator.pop(context);
      return;
    }
    setState(() {
      _review = null;
      _error = null;
      _rechecked = null;
    });
    _scroll(top: true);
  }

  @override
  Widget build(BuildContext context) {
    final options = ref.watch(creatorOptionsProvider(widget.service));
    final draft = _draft();
    final events =
        options.asData?.value.activities ?? const <CreatorCampaign>[];
    final matched = events.where(
      (e) => e.matches(_source.name, _rating?.name ?? '', draft.tags),
    );
    final review = _review;
    return PopScope<bool>(
      canPop: !_busy && review == null,
      onPopInvokedWithResult: (popped, result) {
        if (!popped && !_busy && _review != null) _back();
      },
      child: ContentSizedAdaptiveForm(
        scrollController: widget.controller,
        content: [
          CreatorPreview(
            widget.service,
            bytes: widget.image?.bytes,
            path: widget.history?.thumbnail,
            height: 192,
          ),
          const SizedBox(height: 16),
          if (review == null) ...[
            _workFields(draft.tags),
            const SizedBox(height: 16),
            if (options.isLoading) const CreatorSpinner(),
            if (options.hasError)
              CreatorErrorView(
                options.error,
                retry: () =>
                    ref.invalidate(creatorOptionsProvider(widget.service)),
              ),
            if (events.isNotEmpty) _events(events),
            if (_proof != null || matched.any((e) => e.proof))
              _proofSection(),
            CreatorDisclosureEditor(
              value: _disclosure,
              prompts: draft.prompts,
              stickyUpscale: widget.history?.upscaled == true,
              changed: (next) => setState(() => _disclosure = next),
            ),
          ] else
            _summary(review),
          if (_error != null) CreatorErrorView(_error),
          if (_rechecked != null) ...[
            Text(context.l10n.lfnCreatorMine),
            if (_rechecked!.isEmpty) Text(context.l10n.lfnCreatorEmpty),
            for (final item in _rechecked!)
              Text(
                '${item.title} · ${statusText(context.l10n, item.status)} · ${creatorDate(item.submittedAt)}',
              ),
          ],
          const SizedBox(height: 16),
          _buttons(events),
        ],
      ),
    );
  }

  Widget _workFields(List<String> tags) {
    final l = context.l10n;
    return SettingsCard(
      title: l.lfnCreatorWork,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FloatingLabelInput(
            label: l.lfnCreatorName,
            controller: _title,
            focusNode: _titleFocus,
          ),
          if (_error == CreatorIssue.title) CreatorErrorView(_error),
          const SizedBox(height: 12),
          FloatingLabelInput(
            label: l.lfnCreatorAuthor,
            controller: _author,
            focusNode: _authorFocus,
          ),
          if (_error == CreatorIssue.author) CreatorErrorView(_error),
          const SizedBox(height: 12),
          Text(l.editor_source),
          if (widget.history == null)
            CreatorTabs<CreatorSource>(
              labels: {
                CreatorSource.local: l.lfnCreatorLocal,
                CreatorSource.other: l.lfnCreatorOther,
              },
              value: _source,
              onChanged: (v) => setState(() => _source = v),
            )
          else
            Text('${l.lfnCreatorHistory} · ${widget.history!.id}'),
          Text(l.lfnCreatorRating, key: _ratingKey),
          CreatorTabs<CreatorRating>(
            labels: {
              for (final rating in CreatorRating.values)
                rating: ratingText(l, rating.name),
            },
            value: _rating,
            onChanged: (v) => setState(() => _rating = v),
          ),
          if (_error == CreatorIssue.rating) CreatorErrorView(_error),
          if (_rating != null)
            Text('${l.lfnCreatorRating}: ${ratingText(l, _rating!.name)}'),
          const SizedBox(height: 12),
          FloatingLabelInput(
            label: l.onlineGallery_tags,
            controller: _tags,
            focusNode: _tagsFocus,
            onChanged: (_) => setState(() {}),
          ),
          Text(l.lfnCreatorTags, style: Theme.of(context).textTheme.bodySmall),
          if (_error == CreatorIssue.tags) CreatorErrorView(_error),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final (i, tag) in tags.take(40).indexed)
                SimpleTagChip(
                  tag: tag,
                  autoTranslate: false,
                  onDeleted: () {
                    final next = tags.toList()..removeAt(i);
                    setState(() => _tags.text = next.join(', '));
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _events(List<CreatorCampaign> events) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: SettingsCard(
      title: context.l10n.lfnCreatorRequirements,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final event in events)
            CreatorCampaignRules(
              event,
              showName: true,
              matched:
                  _rating != null &&
                  event.matches(
                    _source.name,
                    _rating!.name,
                    CreatorSubmission.splitTags(_tags.text),
                  ),
              onAddTags: () => _addCampaignTags(event),
            ),
        ],
      ),
    ),
  );

  Widget _proofSection() {
    final l = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: SettingsCard(
        title: l.lfnCreatorProof,
        description: l.lfnCreatorProofInfo,
        child: _proof == null
            ? TextButton(
                onPressed: _busy ? null : _addProof,
                child: Text(l.tagLibrary_selectImage),
              )
            : Column(
                children: [
                  CreatorPreview(widget.service, bytes: _proof!.bytes),
                  TextButton(
                    onPressed: () => _setProof(null),
                    child: Text(l.common_delete),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _summary(CreatorSubmission draft) {
    final l = context.l10n;
    final session = widget.service.session;
    final mode = draft.disclosure.mode;
    return SettingsCard(
      title: l.lfnCreatorConfirm,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${draft.title} · ${draft.author}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            '${sourceText(l, draft.source.name)} · ${ratingText(l, draft.rating!.name)}',
          ),
          if (draft.tags.isNotEmpty) Text(draft.tags.join(', ')),
          Text('${l.lfnCreatorMode}: ${modeText(l, mode)}'),
          if (mode == CreatorMode.partial)
            for (final (label, text) in partialDisclosureEntries(
              l,
              draft.disclosure,
              draft.prompts,
            ))
              Text('$label: $text'),
          if (draft.disclosure.upscaled) Text(l.lfnCreatorUpscaled),
          if (draft.disclosure.lock) Text(l.lfnCreatorLock),
          if (mode == CreatorMode.full) Text(l.lfnCreatorFullWarn),
          if (mode != CreatorMode.full ||
              draft.disclosure.lock ||
              draft.proof != null)
            Text(l.lfnCreatorClean),
          if (draft.proof != null) ...[
            Text(l.lfnCreatorProofInfo),
            CreatorPreview(widget.service, bytes: draft.proof!.bytes),
          ],
          const SizedBox(height: 12),
          Text(
            draft.history != null
                ? l.lfnCreatorHistoryConsent
                : l.lfnCreatorConsent,
          ),
          if (draft.image?.protected == true || draft.proof?.protected == true)
            Text(l.lfnCreatorVerify),
          Text('${session.displayName} · ${session.origin}'),
        ],
      ),
    );
  }

  Widget _buttons(List<CreatorCampaign> events) {
    final l = context.l10n;
    final needsCheck =
        _error == CreatorIssue.unknownResult && _rechecked == null;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      children: [
        TextButton(
          onPressed: _busy ? null : _back,
          child: Text(l.common_cancel),
        ),
        if (_busy)
          const CreatorSpinner()
        else if (needsCheck)
          FilledButton(onPressed: _checkMine, child: Text(l.lfnCreatorMine))
        else if (_review == null)
          FilledButton(
            onPressed: () => _preview(events),
            child: Text(l.lfnCreatorConfirm),
          )
        else
          FilledButton(onPressed: _send, child: Text(l.lfnCreatorSubmit)),
      ],
    );
  }
}
