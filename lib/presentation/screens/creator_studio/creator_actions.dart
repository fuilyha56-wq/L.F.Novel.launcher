import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lfn_launcher/core/utils/localization_extension.dart';
import 'package:lfn_launcher/data/services/lfn/creator/lfn_creator_service.dart';

import '../../adaptive/adaptive_presenter.dart';
import '../../adaptive/content_sized_adaptive_form.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/floating_label_input.dart';
import 'creator_controls.dart';
import 'creator_disclosure.dart';
import 'creator_state.dart';

Future<void> showCreatorAction(
  BuildContext context,
  LfnCreatorService service,
  CreatorWork work, {
  bool edit = false,
}) async {
  final l = context.l10n;
  final withdraw = work.action == CreatorAction.withdraw;
  final result = await AdaptivePresenter.showForm<bool>(
    context: context,
    title: edit
        ? l.lfnCreatorEdit
        : withdraw
        ? l.lfnCreatorWithdraw
        : l.lfnCreatorResubmit,
    headerScrollsWithContent: true,
    barrierDismissible: false,
    builder: (context, controller) => CreatorScopeGuard(
      service,
      controller,
      _ActionForm(service, work, edit, controller),
    ),
  );
  if (result == true && context.mounted && service.session.isCurrent) {
    AppToast.success(
      context,
      withdraw && !edit ? l.lfnCreatorWithdrawn : l.lfnCreatorSubmitted,
    );
  }
}

class _ActionForm extends ConsumerStatefulWidget {
  const _ActionForm(this.service, this.work, this.edit, this.controller);
  final LfnCreatorService service;
  final CreatorWork work;
  final bool edit;
  final ScrollController controller;
  @override
  ConsumerState<_ActionForm> createState() => _ActionFormState();
}

class _ActionFormState extends ConsumerState<_ActionForm> {
  final _note = TextEditingController();
  CreatorPrompts? _prompts;
  Object? _error;
  bool _busy = false, _ready = false;
  bool get _current => mounted && widget.service.session.isCurrent;
  late CreatorDisclosure _disclosure = CreatorDisclosure(
    mode: widget.work.mode,
    lock: widget.work.mode.exposes && widget.work.lock,
    upscaled: widget.work.upscaled,
    partialPrompt: widget.work.mode == CreatorMode.partial ? '' : null,
    partialNegativePrompt: widget.work.mode == CreatorMode.partial ? '' : null,
    partialCharacters: widget.work.mode == CreatorMode.partial
        ? const []
        : null,
  );
  @override
  void initState() {
    super.initState();
    if (widget.edit) {
      _load();
    } else {
      _ready = true;
    }
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final prompts = await widget.service.publication(widget.work);
      if (!_current) return;
      setState(() {
        _prompts = prompts;
        _ready = true;
      });
    } catch (error) {
      if (_current) setState(() => _error = error);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || !_current || !_ready) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.edit) {
        await widget.service.edit(widget.work, _disclosure);
      } else {
        await widget.service.changeStatus(
          widget.work,
          widget.work.action!,
          note: _note.text,
        );
      }
      if (!mounted || !widget.service.session.isCurrent) return;
      refreshStudio(ref, widget.service);
      Navigator.pop(context, true);
    } catch (error) {
      if (!_current) return;
      if (error == CreatorIssue.unknownResult || error == CreatorIssue.stale) {
        ref.invalidate(creatorMineProvider(widget.service));
      }
      setState(() => _error = error);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final work = widget.work;
    final withdraw = work.action == CreatorAction.withdraw;
    final session = widget.service.session;
    return PopScope<bool>(
      canPop: !_busy,
      child: ContentSizedAdaptiveForm(
        scrollController: widget.controller,
        content: [
          Text('${session.displayName} · ${session.origin}'),
          Text(
            '${work.title} · ${statusText(l, work.status)}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (widget.edit) ...[
            Text(l.lfnCreatorEditInfo),
            if (_ready)
              AbsorbPointer(
                absorbing: _busy,
                child: CreatorDisclosureEditor(
                  value: _disclosure,
                  prompts: _prompts,
                  readable: work.readable || work.mode.exposes,
                  stickyUpscale: work.upscaled,
                  changed: (next) => setState(() => _disclosure = next),
                ),
              ),
          ] else if (withdraw)
            Text(l.lfnCreatorWithdrawInfo)
          else
            FloatingLabelInput(
              label: l.lfnCreatorNote,
              controller: _note,
              enabled: !_busy,
            ),
          if (_error != null)
            CreatorErrorView(_error, retry: _ready ? null : _load),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: Text(l.common_cancel),
              ),
              if (_busy)
                const CreatorSpinner()
              else if (_ready &&
                  _error != CreatorIssue.unknownResult &&
                  _error != CreatorIssue.stale)
                FilledButton(
                  onPressed: _submit,
                  child: Text(
                    widget.edit
                        ? l.lfnCreatorSubmit
                        : withdraw
                        ? l.lfnCreatorWithdraw
                        : l.lfnCreatorResubmit,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
