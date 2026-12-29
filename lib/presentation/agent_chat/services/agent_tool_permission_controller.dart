import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/agent/agent.dart';
import '../../../core/agent/audit/audit_event.dart';
import '../../../core/agent/audit/audit_sink.dart';
import '../../../core/agent/permissions/permissions.dart';
import '../../../core/utils/app_logger.dart';
import '../providers/agent_chat_state.dart';
import 'agent_tool_registry_builder.dart';
import 'tiled_upscale_toolbox.dart';

class AgentToolPermissionController {
  AgentToolPermissionController({
    required AgentAuditSink auditSink,
    this.tiledUpscaleToolbox,
    required Future<int?> Function(String toolName, Map<String, dynamic> args)
    estimateAnlas,
    required List<String> Function(String toolName, Map<String, dynamic> args)
    describeFileTargets,
    required int? Function() chargeConfirmThreshold,
    required void Function(AgentToolApprovalRequest? request) onApprovalChanged,
    required bool Function() isMounted,
  }) : _auditSink = auditSink,
       _estimateAnlas = estimateAnlas,
       _describeFileTargets = describeFileTargets,
       _chargeConfirmThreshold = chargeConfirmThreshold,
       _onApprovalChanged = onApprovalChanged,
       _isMounted = isMounted;

  final AgentAuditSink _auditSink;
  final TiledUpscaleToolbox? tiledUpscaleToolbox;
  final Future<int?> Function(String, Map<String, dynamic>) _estimateAnlas;
  final List<String> Function(String, Map<String, dynamic>)
  _describeFileTargets;
  // 调用时才读，保护模式阈值改动无需重建工具注册表。
  final int? Function() _chargeConfirmThreshold;
  final void Function(AgentToolApprovalRequest?) _onApprovalChanged;
  final bool Function() _isMounted;
  final Map<String, AgentPermissionDecision> _toolDecisions = {};

  AgentToolPermissionCatalog? _catalog;
  AgentPermissionPolicy? _policy;
  Completer<bool>? _approvalCompleter;

  void configure(AgentToolRegistry registry) {
    if (_policy != null &&
        (!identical(_policy, registry.policy) ||
            !identical(_catalog, registry.catalog))) {
      // Invalidate an unused grant without interrupting a running local save.
      if (tiledUpscaleToolbox?.revokePending() == true) {
        final id = _activeApprovalToolCallId;
        if (id != null) resolveApproval(id, false);
      }
    }
    _catalog = registry.catalog;
    _policy = registry.policy;
  }

  Future<BeforeToolCallResult?> beforeToolCall(
    BeforeToolCallContext context,
    AbortSignal? signal,
  ) async {
    final catalog = _catalog;
    final permissionPolicy = _policy;
    if (catalog == null || permissionPolicy == null) {
      await writeAudit(
        id: '${context.toolCall.id}.decision',
        summary: '${context.toolCall.name} permission catalog unavailable',
        result: AgentPermissionDecision.block,
      );
      return const BeforeToolCallResult(
        block: true,
        reason: 'Agent tool permission catalog is unavailable.',
      );
    }
    final descriptor = catalog.descriptorFor(context.toolCall.name);
    final accessMode = permissionPolicy.modeFor(descriptor.domain);
    if (accessMode == AgentAccessMode.blocked ||
        (accessMode == AgentAccessMode.readOnly &&
            descriptor.operation != AgentPermissionOperation.read)) {
      await writeAudit(
        id: '${context.toolCall.id}.decision',
        summary:
            '${context.toolCall.name} ${descriptor.domain.name}/'
            '${descriptor.operation.name}',
        result: AgentPermissionDecision.block,
      );
      return const BeforeToolCallResult(
        block: true,
        reason: 'This tool is blocked by its permission domain policy.',
      );
    }
    final args = context.args is Map<String, dynamic>
        ? Map<String, dynamic>.from(context.args as Map<String, dynamic>)
        : const <String, dynamic>{};
    if (!descriptor.allowsImageSource(permissionPolicy, args)) {
      await writeAudit(
        id: '${context.toolCall.id}.decision',
        summary: '${context.toolCall.name} image source permission',
        result: AgentPermissionDecision.block,
      );
      return const BeforeToolCallResult(
        block: true,
        reason:
            'The requested image source is blocked by its permission policy.',
      );
    }
    if (context.toolCall.name == TiledUpscaleToolbox.name) {
      return _beforeTiled(
        context.toolCall.id,
        args,
        catalog,
        permissionPolicy,
        signal,
        context.context.messages,
      );
    }
    final isNonBillingPreparation =
        (context.toolCall.name == 'generate_image' ||
            context.toolCall.name == 'queue_image_task') &&
        args['preparation_id'] is! String;
    int? estimatedAnlas;
    if (!isNonBillingPreparation && descriptor.mayConsumeAnlas) {
      estimatedAnlas = await _estimateAnlas(context.toolCall.name, args);
    }
    final fileTargets = _describeFileTargets(context.toolCall.name, args);
    final decision = _decideWithFileTargets(
      catalog: catalog,
      policy: permissionPolicy,
      toolName: context.toolCall.name,
      estimatedAnlas: estimatedAnlas,
      isNonBillingPreparation: isNonBillingPreparation,
      fileTargets: fileTargets,
    );
    _toolDecisions[context.toolCall.id] = decision;
    await writeAudit(
      id: '${context.toolCall.id}.decision',
      summary:
          '${context.toolCall.name} ${descriptor.domain.name}/'
          '${descriptor.operation.name}'
          '${fileTargets.isEmpty ? '' : ' file/create'}',
      result: decision,
    );
    if (decision == AgentPermissionDecision.allow) {
      return null;
    }
    if (decision == AgentPermissionDecision.block) {
      return BeforeToolCallResult(
        block: true,
        reason: estimatedAnlas != null && estimatedAnlas < 0
            ? 'The Anlas cost of this call cannot be calculated, so it was '
                  'not sent; check the tool limits (for example the source '
                  'image size) and adjust the arguments.'
            : 'This tool is blocked by its permission domain policy.',
      );
    }
    final previousApproval = _approvalCompleter;
    if (previousApproval != null && !previousApproval.isCompleted) {
      previousApproval.complete(false);
    }
    final completer = Completer<bool>();
    _approvalCompleter = completer;
    _activeApprovalToolCallId = context.toolCall.id;
    estimatedAnlas ??= await _estimateAnlas(context.toolCall.name, args);
    _onApprovalChanged(
      AgentToolApprovalRequest(
        toolCallId: context.toolCall.id,
        toolName: context.toolCall.name,
        args: args,
        estimatedAnlas: estimatedAnlas,
        fileTargets: fileTargets,
      ),
    );

    void onAbort(String? _) {
      if (!completer.isCompleted) {
        completer.complete(false);
      }
    }

    signal?.addListener(onAbort);
    final approved = await completer.future;
    signal?.removeListener(onAbort);
    if (identical(_approvalCompleter, completer)) {
      _approvalCompleter = null;
      _activeApprovalToolCallId = null;
      if (_isMounted()) {
        _onApprovalChanged(null);
      }
    }
    await writeAudit(
      id: '${context.toolCall.id}.approval',
      summary: '${context.toolCall.name} user approval',
      result: approved
          ? AgentPermissionDecision.allow
          : AgentPermissionDecision.block,
    );
    if (!approved) _toolDecisions.remove(context.toolCall.id);
    return approved
        ? null
        : const BeforeToolCallResult(
            block: true,
            reason: 'The user declined this tool call.',
          );
  }

  Future<BeforeToolCallResult?> _beforeTiled(
    String id,
    Map<String, dynamic> args,
    AgentToolPermissionCatalog catalog,
    AgentPermissionPolicy policy,
    AbortSignal? signal,
    List<Message> turnMessages,
  ) async {
    const blocked = BeforeToolCallResult(
      block: true,
      reason: 'Tiled upscale was blocked by permission policy or declined.',
    );
    final tiled = tiledUpscaleToolbox;
    if (tiled == null ||
        _approvalCompleter != null ||
        !_isMounted() ||
        signal?.aborted == true ||
        [AgentPermissionDomain.file, AgentPermissionDomain.localGallery].any(
          (domain) =>
              policy.decide(domain, AgentPermissionOperation.create) ==
              AgentPermissionDecision.block,
        )) {
      await writeAudit(
        id: '$id.decision',
        summary: 'tiled_upscale file/gallery create',
        result: AgentPermissionDecision.block,
      );
      return blocked;
    }
    final TiledApproval item;
    try {
      item = await tiled.prepare(
        id,
        args,
        signal,
        turnMessages: turnMessages.isEmpty ? null : turnMessages,
      );
    } on Object catch (error) {
      final code = tiledFailureCode(error);
      await writeAudit(
        id: '$id.decision',
        summary: 'tiled_upscale $code',
        result: AgentPermissionDecision.block,
      );
      final hint = switch (code) {
        'tiled_attachment_missing' =>
          'The attachment index is missing or ambiguous. Ask the user to '
              'attach the intended image again with the request, or supply its '
              'exact local gallery or generation history resource_ref.',
        'tiled_resource_unavailable' =>
          'Choose an available local gallery or generation history image, '
              'or ask the user to attach the original image directly.',
        'tiled_source' =>
          'The source could not be read or decoded. Check the selected file '
              'or attach a valid single-frame PNG, JPEG, or WebP.',
        'tiled_auth_required' =>
          'Sign in to an LFN or NovelAI account before running tiled upscale.',
        'tiled_model_unavailable' =>
          'Choose an available img2img model for the active account.',
        'tiled_protected_source' =>
          'LFN-signed originals cannot be processed via official NovelAI. '
              'Switch to an LFN account.',
        'tiled_insufficient_credits' =>
          'Account balance is insufficient for the quoted tiled upscale cost.',
        'tiled_pricing' =>
          'Live pricing is temporarily unavailable. Try again later.',
        'artifact_gallery_missing' =>
          'Configure the local gallery folder before saving a PNG.',
        'tiled_size' =>
          'Choose a smaller input image or a lower upscale factor.',
        _ => 'Check the image, model, parameters, and gallery folder.',
      };
      return BeforeToolCallResult(
        block: true,
        reason: '$code: No tiled upscale started. $hint',
      );
    }

    final chargeEstimate = item.chargeEstimate;
    final decision = mergeDecisions(
      mergeDecisions(
        catalog.decide(
          toolName: TiledUpscaleToolbox.name,
          policy: policy,
          estimatedAnlas: chargeEstimate,
          chargeConfirmThreshold: _chargeConfirmThreshold(),
        ),
        policy.decide(
          AgentPermissionDomain.file,
          AgentPermissionOperation.create,
        ),
      ),
      policy.decide(
        AgentPermissionDomain.localGallery,
        AgentPermissionOperation.create,
      ),
    );

    final completer = Completer<bool>();
    void abort(String? _) {
      if (!completer.isCompleted) completer.complete(false);
    }

    var accepted = false;
    try {
      await writeAudit(
        id: '$id.decision',
        summary: 'tiled_upscale quote evaluation and gallery create',
        result: decision,
      );
      if (!_isMounted() ||
          !identical(_policy, policy) ||
          _approvalCompleter != null ||
          signal?.aborted == true ||
          !tiled.isPending(item)) {
        return blocked;
      }
      if (decision == AgentPermissionDecision.block) {
        return BeforeToolCallResult(
          block: true,
          reason: chargeEstimate != null && chargeEstimate < 0
              ? 'The cost of this tiled upscale call cannot be calculated, '
                    'so it was not sent.'
              : blocked.reason,
        );
      }
      if (decision == AgentPermissionDecision.allow) {
        accepted =
            _isMounted() &&
            identical(_policy, policy) &&
            signal?.aborted != true &&
            tiled.resolve(item, true);
        if (!accepted ||
            !_isMounted() ||
            signal?.aborted == true ||
            !identical(_policy, policy) ||
            !tiled.isPending(item)) {
          accepted = false;
          return blocked;
        }
        _toolDecisions[id] = AgentPermissionDecision.allow;
        return null;
      }
      _approvalCompleter = completer;
      _activeApprovalToolCallId = id;
      signal?.addListener(abort);
      _onApprovalChanged(
        AgentToolApprovalRequest(
          toolCallId: id,
          toolName: TiledUpscaleToolbox.name,
          args: item.summary,
          estimatedAnlas: item.estimatedAnlas,
        ),
      );
      final approved = await completer.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => false,
      );
      accepted =
          approved &&
          _isMounted() &&
          identical(_policy, policy) &&
          signal?.aborted != true &&
          tiled.resolve(item, true);
      await writeAudit(
        id: '$id.approval',
        summary: 'tiled_upscale user confirmation',
        result: accepted
            ? AgentPermissionDecision.allow
            : AgentPermissionDecision.block,
      );
      if (!accepted ||
          !_isMounted() ||
          signal?.aborted == true ||
          !identical(_policy, policy) ||
          !tiled.isPending(item)) {
        accepted = false;
        return blocked;
      }
      _toolDecisions[id] = decision;
      return null;
    } finally {
      signal?.removeListener(abort);
      if (!accepted) tiled.resolve(item, false);
      if (identical(_approvalCompleter, completer)) {
        _approvalCompleter = null;
        _activeApprovalToolCallId = null;
        if (_isMounted()) _onApprovalChanged(null);
      }
    }
  }

  /// 写盘目标来自 preparation，工具自身的 descriptor 覆盖不到它，必须并上 file/create。
  AgentPermissionDecision _decideWithFileTargets({
    required AgentToolPermissionCatalog catalog,
    required AgentPermissionPolicy policy,
    required String toolName,
    required int? estimatedAnlas,
    required bool isNonBillingPreparation,
    required List<String> fileTargets,
  }) {
    final decision = isNonBillingPreparation
        ? AgentPermissionDecision.allow
        : catalog.decide(
            toolName: toolName,
            policy: policy,
            estimatedAnlas: estimatedAnlas,
            chargeConfirmThreshold: _chargeConfirmThreshold(),
          );
    if (fileTargets.isEmpty || toolName == 'save_generated_image') {
      return decision;
    }
    return mergeDecisions(
      decision,
      policy.decide(
        AgentPermissionDomain.file,
        AgentPermissionOperation.create,
      ),
    );
  }

  @visibleForTesting
  static AgentPermissionDecision mergeDecisions(
    AgentPermissionDecision a,
    AgentPermissionDecision b,
  ) {
    if (a == AgentPermissionDecision.block ||
        b == AgentPermissionDecision.block) {
      return AgentPermissionDecision.block;
    }
    if (a == AgentPermissionDecision.confirmCharge ||
        b == AgentPermissionDecision.confirmCharge) {
      return AgentPermissionDecision.confirmCharge;
    }
    if (a == AgentPermissionDecision.ask || b == AgentPermissionDecision.ask) {
      return AgentPermissionDecision.ask;
    }
    return AgentPermissionDecision.allow;
  }

  bool resolveApproval(String toolCallId, bool approved) {
    final completer = _approvalCompleter;
    if (completer == null ||
        completer.isCompleted ||
        _activeApprovalToolCallId != toolCallId) {
      return false;
    }
    completer.complete(approved);
    return true;
  }

  String? _activeApprovalToolCallId;

  void cancelApproval() {
    tiledUpscaleToolbox?.cancel();
    final toolCallId = _activeApprovalToolCallId;
    if (toolCallId != null) resolveApproval(toolCallId, false);
  }

  AgentPermissionDecision takeDecision(String toolCallId) =>
      _toolDecisions.remove(toolCallId) ?? AgentPermissionDecision.block;

  Future<void> writeAudit({
    required String id,
    required String summary,
    required AgentPermissionDecision result,
    String? error,
  }) async {
    try {
      await _auditSink.write(
        AgentAuditEvent(
          id: id.replaceAll(RegExp(r'[^A-Za-z0-9._:-]'), '_'),
          summary: summary,
          result: result,
          error: error,
          timestamp: DateTime.now(),
        ),
      );
    } catch (error, stackTrace) {
      AppLogger.e('agent audit write failed', error, stackTrace, 'AgentChat');
    }
  }

  void dispose() => cancelApproval();
}
