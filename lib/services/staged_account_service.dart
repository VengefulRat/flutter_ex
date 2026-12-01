import 'package:firebase_auth/firebase_auth.dart';

import 'account_service.dart';

export 'account_service.dart';

typedef StagedAccount = Account;
typedef StagedAccountSetupRequired = AccountSetupRequired;
typedef StagedNameUnavailable = NameUnavailable;
typedef StagedAccountSetupFailure = AccountSetupFailure;

/// Restricts the local migration flow to a demo Firebase project.
class StagedAccountService extends AccountService {
  StagedAccountService({
    required FirebaseAuth auth,
    required super.firestore,
  }) : super(auth: auth) {
    if (!auth.app.options.projectId.startsWith('demo-')) {
      throw StateError('Staged accounts require one demo Firebase project.');
    }
  }
}
