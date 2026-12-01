import 'package:firebase_auth/firebase_auth.dart';

import 'identity_service.dart';

export 'identity_service.dart';

/// Restricts local identity setup to a demo Firebase project.
class StagedIdentityService extends IdentityService {
  StagedIdentityService({
    required FirebaseAuth auth,
    required super.firestore,
  }) : super(auth: auth) {
    if (!auth.app.options.projectId.startsWith('demo-')) {
      throw StateError('Staged identity requires a demo Firebase project.');
    }
  }
}
