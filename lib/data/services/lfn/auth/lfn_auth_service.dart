import '../lfn_session.dart';
import 'lfn_auth_policy.dart';

/// The server can create an account without establishing a session. Keep that
/// distinct from an unsuccessful registration so POST is never replayed.
final class LfnAuthResult {
  const LfnAuthResult.signedIn()
    : signedIn = true,
      created = false,
      referralApplied = null,
      referralReward = null;

  const LfnAuthResult.challenge()
    : signedIn = false,
      created = false,
      referralApplied = null,
      referralReward = null;

  const LfnAuthResult.registered({
    required this.signedIn,
    this.referralApplied,
    this.referralReward,
  }) : created = true;

  final bool signedIn;
  final bool created;
  final bool? referralApplied;
  final num? referralReward;

  bool get needsSecondFactor => !signedIn && !created;
}

/// All requests use one of the launcher's isolated LFN clients. A password
/// challenge and its answer share the same attempt; the client alone manages
/// server cookies. Only the account coordinator may commit a verified session.
final class LfnAuthService {
  const LfnAuthService(this.client);

  final LfnClient client;

  Future<LfnAuthPolicy> loadPolicy() async =>
      LfnAuthPolicy.fromJson(await client.get('/api/auth/policy'));

  Future<LfnAuthResult> signIn(
    LfnAuthPolicy policy, {
    required String username,
    required String password,
    required bool remember,
  }) async {
    policy.checkMethod(LfnAuthMethod.password);
    if (username.trim().isEmpty) throw LfnAuthIssue.username;
    if (password.isEmpty) throw LfnAuthIssue.password;
    final result = await client.post(
      '/api/auth/login',
      data: {
        'username': username.trim(),
        'password': password,
        'remember': remember,
      },
    );
    if (result['twoFactorRequired'] == true) {
      return const LfnAuthResult.challenge();
    }
    return _signedIn(result);
  }

  Future<LfnAuthResult> exchangeToken(
    LfnAuthPolicy policy, {
    required String token,
    required bool remember,
  }) async {
    policy.checkMethod(LfnAuthMethod.token);
    final value = token.trim().replaceFirst(
      RegExp(r'^Bearer\s+', caseSensitive: false),
      '',
    );
    // Draw keys, NovelAI credentials and browser cookies belong to other
    // transports. Do not exchange them even if a user pastes one by mistake.
    if (value.isEmpty ||
        value.length > 2048 ||
        RegExp(r'[;\s\x00-\x1f\x7f]').hasMatch(value) ||
        RegExp(r'^eyJ[\w-]+\.[\w-]+\.[\w-]+$').hasMatch(value) ||
        RegExp(
          r'^(cookie:|lfn_session=|lfn_2fa=|pst-|sk-)',
          caseSensitive: false,
        ).hasMatch(value)) {
      throw LfnAuthIssue.token;
    }
    return _signedIn(
      await client.post(
        '/api/auth/token',
        data: {'token': value, 'remember': remember},
      ),
    );
  }

  Future<LfnAuthResult> verify(String code) async {
    final value = code.replaceAll(RegExp(r'\s+'), '');
    if (!RegExp(r'^[A-Za-z0-9-]{6,32}$').hasMatch(value)) {
      throw LfnAuthIssue.secondFactor;
    }
    try {
      return _signedIn(
        await client.post('/api/auth/2fa', data: {'code': value}),
      );
    } on LfnException catch (error) {
      // Wrong answers also return 401. Only the explicit missing/expired
      // pending-session response invalidates the current challenge.
      if (error.status == 401) {
        if (error.body['message'] == '两步验证会话已过期，请重新登录') {
          throw LfnAuthIssue.expired;
        }
        throw LfnAuthIssue.secondFactor;
      }
      rethrow;
    }
  }

  LfnAuthResult _signedIn(Map<String, dynamic> result) {
    final user = result['user'];
    final id = user is Map ? user['id'] : null;
    if ((id is! int && id is! String) ||
        !RegExp(r'^[1-9]\d{0,19}$').hasMatch('$id')) {
      throw LfnAuthIssue.unavailable;
    }
    return const LfnAuthResult.signedIn();
  }

  Future<void> sendEmailCode(
    LfnAuthPolicy policy,
    LfnAuthMethod method, {
    required String email,
    required String inviteCode,
  }) async {
    if (!policy.verificationRequired) throw LfnAuthIssue.disabled;
    final fields = policy.registrationFields(
      method,
      email: email,
      inviteCode: inviteCode,
    );
    final result = await client.put('/api/auth/register', data: fields);
    if (result['success'] != true) throw LfnAuthIssue.unavailable;
  }

  Future<LfnAuthResult> register(
    LfnAuthPolicy policy,
    LfnAuthMethod method, {
    required String username,
    required String password,
    required String email,
    required String inviteCode,
    required String verificationCode,
    required bool remember,
  }) async {
    policy.validateRegistration(username.trim(), password);
    final fields = policy.registrationFields(
      method,
      email: email,
      inviteCode: inviteCode,
    );
    final code = verificationCode.trim();
    if (policy.verificationRequired && (code.isEmpty || code.length > 32)) {
      throw LfnAuthIssue.emailCode;
    }
    final result = await client.post(
      '/api/auth/register',
      data: {
        ...fields,
        'username': username.trim(),
        'password': password,
        if (policy.verificationRequired) 'verificationCode': code,
        'remember': remember,
      },
    );
    if (result['success'] != true) throw LfnAuthIssue.unconfirmed;
    final applied = result['referralApplied'];
    final reward = result['referralReward'];
    return LfnAuthResult.registered(
      signedIn: result['signedIn'] == true,
      referralApplied: applied is bool ? applied : null,
      referralReward: reward is num && reward.isFinite ? reward : null,
    );
  }
}
