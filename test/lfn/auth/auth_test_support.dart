import 'package:mocktail/mocktail.dart';
import 'package:lfn_launcher/data/services/lfn/lfn_session.dart';

const testSite = 'https://auth.example.invalid';
const signedIn = <String, dynamic>{
  'user': {'id': 42, 'name': 'Example'},
};

Map<String, dynamic> options({
  String provider = 'newapi',
  Map<String, dynamic> changes = const {},
}) => {
  'provider': provider,
  'policy': <String, dynamic>{
    'passwordLoginEnabled': true,
    'tokenLoginEnabled': true,
    'registrationEnabled': true,
    'passwordRegistrationEnabled': true,
    'emailRegistrationEnabled': true,
    'inviteRegistrationEnabled': true,
    'requireInviteCode': false,
    'requireEmailVerification': true,
    'emailDomainRestrictionEnabled': false,
    'blockEmailAliases': false,
    'allowedEmailDomains': 'Example.org\r\ngmail.com\n',
    ...changes,
  },
};

class MockAuthClient extends Mock implements LfnClient {}

MockAuthClient policyClient([Map<String, dynamic>? data]) {
  final client = MockAuthClient();
  when(
    () => client.get('/api/auth/policy'),
  ).thenAnswer((_) async => data ?? options());
  return client;
}
