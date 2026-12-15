import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../data/services/lfn/auth/lfn_auth_policy.dart';
import '../../../data/services/lfn/auth/lfn_auth_service.dart';
import '../../../data/services/lfn/lfn_session.dart';

enum LfnAuthAction { policy, sendCode, submit, verify, accept }

/// One transient editor per form, never shared between sign-in and add-account
/// panels. A request owns its candidate until the coordinator takes it over.
class LfnAuthController extends ChangeNotifier {
  LfnAuthController({
    required this.newClient,
    required this.accept,
    required this.onReferral,
  });

  final LfnClient Function(String origin) newClient;
  final Future<void> Function(LfnClient client, bool remember) accept;
  final void Function(LfnAuthResult registration) onReferral;

  final origin = TextEditingController(text: LfnClient.defaultOrigin);
  final username = TextEditingController();
  final password = TextEditingController();
  final token = TextEditingController();
  final email = TextEditingController();
  final invite = TextEditingController();
  final emailCode = TextEditingController();
  final secondFactor = TextEditingController();

  LfnAuthPolicy? policy;
  LfnAuthMethod? method;
  LfnAuthIssue? issue;
  LfnAuthAction? action;
  bool remember = false;
  bool registered = false;
  bool accepted = false;
  int retrySeconds = 0;
  int resendSeconds = 0;

  String _site = '';
  int _generation = 0;
  bool _abandoned = false;
  String? _sentTo;
  bool get codeSent => _sentTo == email.text.trim().toLowerCase();
  LfnClient? _candidate;
  Timer? _challengeTimer;
  Timer? _countdown;

  bool get inChallenge => _challengeTimer != null;
  bool get busy => action != null || _abandoned || accepted;
  bool get canSubmit => !busy && retrySeconds == 0;
  bool get canSend => canSubmit && resendSeconds == 0;

  void _closeCandidate() {
    _candidate?.close();
    _candidate = null;
  }

  void _clearSecrets() {
    password.clear();
    token.clear();
    invite.clear();
    emailCode.clear();
    secondFactor.clear();
  }

  void _stopChallenge() {
    _challengeTimer?.cancel();
    _challengeTimer = null;
    secondFactor.clear();
  }

  void _resetAttempt() {
    _generation++;
    _closeCandidate();
    _stopChallenge();
    _clearSecrets();
    action = null;
    issue = null;
  }

  /// Editing the address while GET is pending invalidates the response even
  /// if cancellation races the completion of the old request.
  void changeOrigin(String _) {
    if (busy && action != LfnAuthAction.policy) return;
    _resetAttempt();
    policy = null;
    method = null;
    username.clear();
    email.clear();
    _sentTo = null;
    registered = false;
    notifyListeners();
  }

  void changeEmail(String _) {
    emailCode.clear();
    if (_sentTo != null) notifyListeners();
  }

  Future<void> loadPolicy() async {
    if (!canSubmit) return;
    _resetAttempt();
    policy = null;
    method = null;
    registered = false;
    try {
      _site = LfnClient.normalizeOrigin(origin.text.trim());
      if (_site.isEmpty) throw LfnAuthIssue.origin;
      if (origin.text != _site) origin.text = _site;
    } catch (_) {
      issue = LfnAuthIssue.origin;
      notifyListeners();
      return;
    }
    await _run(LfnAuthAction.policy, (service, generation) async {
      final options = await service.loadPolicy();
      if (_generation != generation) return;
      policy = options;
      method = options.methods.firstOrNull;
      if (method == null) issue = LfnAuthIssue.disabled;
    });
  }

  void select(LfnAuthMethod next) {
    if (busy ||
        inChallenge ||
        method == next ||
        policy?.methods.contains(next) != true) {
      return;
    }
    if (method?.isRegistration != true || !next.isRegistration) {
      _clearSecrets();
    } else {
      emailCode.clear();
      if (!policy!.needsInvite(next)) invite.clear();
    }
    method = next;
    registered = false;
    issue = null;
    notifyListeners();
  }

  void setRemember(bool value) {
    if (busy || inChallenge) return;
    remember = value;
    notifyListeners();
  }

  Future<void> sendEmailCode() async {
    final options = policy;
    final selected = method;
    if (!canSend || inChallenge || options == null || selected == null) return;
    await _run(LfnAuthAction.sendCode, (service, generation) async {
      await service.sendEmailCode(
        options,
        selected,
        email: email.text,
        inviteCode: invite.text,
      );
      if (_generation != generation) return;
      emailCode.clear();
      _sentTo = email.text.trim().toLowerCase();
      resendSeconds = 60;
      _startCountdown();
    });
  }

  Future<LfnAuthResult> _exchange(
    LfnAuthService service,
    LfnAuthPolicy options,
    LfnAuthMethod selected,
  ) {
    if (inChallenge) return service.verify(secondFactor.text);
    return switch (selected) {
      LfnAuthMethod.password => service.signIn(
        options,
        username: username.text,
        password: password.text,
        remember: remember,
      ),
      LfnAuthMethod.token => service.exchangeToken(
        options,
        token: token.text,
        remember: remember,
      ),
      LfnAuthMethod.email || LfnAuthMethod.invite => service.register(
        options,
        selected,
        username: username.text,
        password: password.text,
        email: email.text,
        inviteCode: invite.text,
        verificationCode: emailCode.text,
        remember: remember,
      ),
    };
  }

  Future<bool> submit() async {
    final options = policy;
    final selected = method;
    if (!canSubmit || options == null || selected == null) return false;
    final step = inChallenge ? LfnAuthAction.verify : LfnAuthAction.submit;
    await _run(step, (service, generation) async {
      final result = await _exchange(service, options, selected);
      if (_generation != generation) return;
      _clearSecrets();
      if (result.needsSecondFactor) {
        _challengeTimer = Timer(const Duration(minutes: 5), _expireChallenge);
        return;
      }
      _stopChallenge();
      if (result.created) {
        registered = true;
        method = options.methods.where((m) => !m.isRegistration).firstOrNull;
        onReferral(result);
      }
      if (!result.signedIn) return;

      // Once acceptance starts, disposal must not close a just-committed
      // session. The coordinator verifies /api/me and owns it on success.
      action = LfnAuthAction.accept;
      _candidate = null;
      try {
        await accept(service.client, remember);
      } catch (_) {
        service.client.close();
        rethrow;
      }
      if (_generation == generation) accepted = true;
    });
    return accepted && !_abandoned;
  }

  void cancelChallenge() {
    if (busy || !inChallenge) return;
    _resetAttempt();
    notifyListeners();
  }

  void _expireChallenge() {
    // A request already being verified is decided by the server. Its finally
    // block checks the timer again if the challenge still exists.
    if (busy) return;
    _resetAttempt();
    issue = LfnAuthIssue.expired;
    notifyListeners();
  }

  Future<void> _run(
    LfnAuthAction step,
    Future<void> Function(LfnAuthService, int) execute,
  ) async {
    final generation = ++_generation;
    action = step;
    issue = null;
    notifyListeners();
    try {
      final client = _candidate ??= newClient(_site);
      await execute(LfnAuthService(client), generation);
    } catch (error) {
      if (_generation == generation) _recordFailure(error);
    } finally {
      if (_generation == generation) {
        action = null;
        if (!inChallenge) _closeCandidate();
        if (_challengeTimer?.isActive == false) {
          _expireChallenge();
        } else {
          notifyListeners();
        }
      }
    }
  }

  void _recordFailure(Object error) {
    if (method == LfnAuthMethod.token) token.clear();
    if (inChallenge) secondFactor.clear();
    if (error is LfnAuthIssue) {
      if (error == LfnAuthIssue.expired) _stopChallenge();
      issue = error;
      return;
    }
    final failure = error is LfnException ? error : null;
    final status = failure?.status;
    if (status == 429) {
      retrySeconds = math.max(1, failure?.retryAfter ?? 60);
      issue = LfnAuthIssue.retry;
      _startCountdown();
    } else if (action == LfnAuthAction.policy) {
      issue = LfnAuthIssue.policy;
    } else if (action == LfnAuthAction.accept) {
      issue = LfnAuthIssue.unavailable;
    } else if (status == 403) {
      _stopChallenge();
      issue = LfnAuthIssue.disabled;
    } else if (method?.isRegistration == true) {
      issue = switch (failure?.body['message']) {
        '邀请码无效，请检查后重试' => LfnAuthIssue.invite,
        '邮箱验证码错误或已过期' => LfnAuthIssue.emailCode,
        _ when status == 400 || status == 409 => LfnAuthIssue.registration,
        _ when action == LfnAuthAction.submit => LfnAuthIssue.unconfirmed,
        _ => LfnAuthIssue.unavailable,
      };
    } else {
      issue = switch (status) {
        409 => LfnAuthIssue.limit,
        400 || 401 => LfnAuthIssue.rejected,
        _ => LfnAuthIssue.unavailable,
      };
    }
  }

  void _startCountdown() {
    _countdown?.cancel();
    var lastTick = 0;
    _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
      final delta = timer.tick - lastTick;
      lastTick = timer.tick;
      retrySeconds = math.max(0, retrySeconds - delta);
      resendSeconds = math.max(0, resendSeconds - delta);
      if (retrySeconds == 0 && issue == LfnAuthIssue.retry) issue = null;
      if (resendSeconds == 0 && retrySeconds == 0) timer.cancel();
      notifyListeners();
    });
  }

  /// AnimatedSwitcher retains its outgoing form until fade-out ends. Stop
  /// accepting responses at the mode change, not at the end of the animation.
  void abandon() {
    if (_abandoned) return;
    _abandoned = true;
    _resetAttempt();
    _countdown?.cancel();
  }

  @override
  void dispose() {
    abandon();
    for (final field in [
      origin,
      username,
      password,
      token,
      email,
      invite,
      emailCode,
      secondFactor,
    ]) {
      field.dispose();
    }
    super.dispose();
  }
}
