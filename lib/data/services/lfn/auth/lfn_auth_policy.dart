/// Only expose methods advertised by this site. NovelAI's feature flags and
/// token formats do not apply to these exchanges.
enum LfnAuthMethod {
  password,
  token,
  email,
  invite;

  bool get isRegistration => this == email || this == invite;
}

/// Safe, localizable failures. Server messages and submitted values never
/// become UI strings, log messages, or persistent state.
enum LfnAuthIssue implements Exception {
  origin,
  policy,
  disabled,
  username,
  localUsername,
  newApiUsername,
  password,
  newPassword,
  token,
  email,
  alias,
  domain,
  invite,
  emailCode,
  secondFactor,
  expired,
  rejected,
  registration,
  limit,
  retry,
  unavailable,
  unconfirmed,
}

final class LfnAuthPolicy {
  LfnAuthPolicy._({
    required this.methods,
    required this.usernameMaxLength,
    required this.inviteRequired,
    required this.verificationRequired,
    required this.blockAliases,
    required this.allowedDomains,
  });

  factory LfnAuthPolicy.fromJson(Map<String, dynamic> response) {
    final provider = response['provider'];
    final policy = response['policy'];
    if ((provider != 'local' && provider != 'newapi') ||
        policy is! Map<String, dynamic>) {
      throw LfnAuthIssue.policy;
    }
    final register =
        policy['registrationEnabled'] == true &&
        policy['passwordRegistrationEnabled'] == true;
    final restricted = policy['emailDomainRestrictionEnabled'] == true;
    final domains = policy['allowedEmailDomains'];
    final methods = <LfnAuthMethod>[
      if (policy['passwordLoginEnabled'] == true) LfnAuthMethod.password,
      if (provider == 'newapi' && policy['tokenLoginEnabled'] == true)
        LfnAuthMethod.token,
      if (register && policy['emailRegistrationEnabled'] == true)
        LfnAuthMethod.email,
      if (register && policy['inviteRegistrationEnabled'] == true)
        LfnAuthMethod.invite,
    ];
    return LfnAuthPolicy._(
      methods: List.unmodifiable(methods),
      usernameMaxLength: provider == 'local' ? 32 : 20,
      inviteRequired: policy['requireInviteCode'] == true,
      verificationRequired: policy['requireEmailVerification'] == true,
      blockAliases: policy['blockEmailAliases'] == true,
      allowedDomains: restricted
          ? Set.unmodifiable(
              (domains is String ? domains : '')
                  .split('\n')
                  .map((domain) => domain.trim().toLowerCase())
                  .where((domain) => domain.isNotEmpty),
            )
          : null,
    );
  }

  final List<LfnAuthMethod> methods;
  final int usernameMaxLength;
  final bool inviteRequired;
  final bool verificationRequired;
  final bool blockAliases;
  final Set<String>? allowedDomains;

  bool needsEmail(LfnAuthMethod method) =>
      method == LfnAuthMethod.email ||
      verificationRequired ||
      allowedDomains != null;

  bool needsInvite(LfnAuthMethod method) =>
      method == LfnAuthMethod.invite || inviteRequired;

  void checkMethod(LfnAuthMethod method) {
    if (!methods.contains(method)) throw LfnAuthIssue.disabled;
  }

  void validateRegistration(String username, String password) {
    if (username.length > usernameMaxLength ||
        !RegExp(r'^[a-zA-Z0-9_.-]{3,32}$').hasMatch(username)) {
      throw usernameMaxLength == 32
          ? LfnAuthIssue.localUsername
          : LfnAuthIssue.newApiUsername;
    }
    if (password.length < 8 || password.length > 64) {
      throw LfnAuthIssue.newPassword;
    }
  }

  String _validatedEmail(String value) {
    final email = value.trim().toLowerCase();
    if (email.length > 120 ||
        !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]{2,}$').hasMatch(email)) {
      throw LfnAuthIssue.email;
    }
    final parts = email.split('@');
    final local = parts.first;
    final domain = parts.last;
    if (blockAliases &&
        (local.contains('+') ||
            (domain == 'gmail.com' && local.contains('.')) ||
            domain == 'googlemail.com')) {
      throw LfnAuthIssue.alias;
    }
    if (allowedDomains?.contains(domain) == false) throw LfnAuthIssue.domain;
    return email;
  }

  /// Build the common part of PUT and POST. A value left over in a hidden
  /// field must never be attached to a different registration method.
  Map<String, String> registrationFields(
    LfnAuthMethod method, {
    required String email,
    required String inviteCode,
  }) {
    checkMethod(method);
    if (!method.isRegistration) throw LfnAuthIssue.disabled;
    final invite = inviteCode.trim();
    if (needsInvite(method) && (invite.isEmpty || invite.length > 32)) {
      throw LfnAuthIssue.invite;
    }
    return {
      'method': method.name,
      if (needsEmail(method)) 'email': _validatedEmail(email),
      if (needsInvite(method)) 'inviteCode': invite,
    };
  }
}
