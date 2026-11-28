# lore2

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## Migration emulator tests

The migration services and rules are incomplete and are not connected to the
production app. Do not deploy the rules, indexes or function under `test/firestore`.
The function is intentionally restricted to the local demo emulators.
The test rules bind identity creation to its public profile and prevent
client-side deletion or public-key replacement. They validate envelope
structure, not whether an envelope decrypts to the correct key. Account
deletion still needs a separately designed trusted flow.
Identity setup and envelope updates require password authentication within
the previous five minutes; normal identity reads do not.

Install the emulator function dependencies with `npm ci` in
`test/firestore/functions`. From `test/firestore`, run:

```
firebase emulators:exec --project demo-lore-migration --only auth,firestore,functions --config firebase.json "node --test restore_finalizer_test.js auth_rules_integration_test.js"
firebase emulators:exec --project demo-lore-migration --only firestore --config firebase.json "node --test account_rules_test.js"
node --test functions/finalize_restore_test.js functions/start_restore_test.js
```

For the Android integration test, start the Auth, Firestore and Functions
emulators with the same project and config, then run
`flutter drive --driver=test_driver/integration_test.dart --target=integration_test/staged_restore_test.dart -d <android-emulator>`
from the repository root. Use an Android emulator: the test connects to the
host's local Firebase emulators at `10.0.2.2`.

The standalone account demo can be launched with
`flutter run -t lib/migration_demo.dart -d <android-emulator>`, while the local
Auth, Firestore and Functions emulators are running. It uses only the demo
project and local emulators; it does not connect to live accounts. After
unlocking, the demo home loads the account's demo invitations and rooms.
Users can send, accept or decline invitations using account codes and access
the demo story tools. Verify your partner's code before inviting them.
Refresh after an interrupted request before retrying, because it may already
have succeeded.
For a demo room, a test backup can be selected, its authors mapped to the two
participants, and its encrypted contents staged for review. The partner can
load all staged posts and room metadata, then approve or reject the reviewed
version. Formatting is displayed as raw data, not a visual preview. Use test
data, not the real story: this is not a production environment. After approval,
the importer selects the same backup and mapping on the import screen to verify
and publish. If publishing is interrupted, refresh the status and retry with
the same backup and mapping. Keep the original backup safe; the production app
remains separate.

The normal app entry point can also open this same demo in the real app shell:
`flutter run -t lib/main.dart --dart-define=LORE_MIGRATION_DEMO=true -d <android-emulator>`.
This switch only works in debug builds and initializes the named demo project
and local emulators instead of production Firebase. Without it, startup and
existing accounts remain unchanged. This is not yet production integration:
the existing home and room screens still use the legacy schema.
The debug entry uses the app's sign-in route with the isolated account flow;
normal sign-in continues to use the legacy backend until rollout is ready.
The demo home is not the production home screen.
The demo room view can open a new room or a completed restored story and send
encrypted posts using the existing rich-text editor. Both participants need
identity keys before the room can be opened. An active restore must finish or
be rejected before normal room use resumes. Participants can edit or delete
their own posts and quote either participant's posts; quoted text is encrypted
with the reply. An unsent new-post draft is preserved while editing. Demo
edits use a transaction to detect changes or deletion since the post was read.
On a conflict, refresh and copy the unsaved edit before cancelling it and
starting again. Restored title, summary and genre are displayed, imported
chapters filter the posts, and new posts are assigned to the selected chapter.
New chapters are stored as append-only, participant-only room records, separate
from the immutable imported metadata. Drafts and unsaved edits are not saved
after leaving the view. Import a backup only into an empty room: the
emulator-only backend refuses to start an upload if the room contains posts. If
an upload is interrupted, its importer can refresh its status and cancel it to
reopen the room.
The demo home also shows invitation, acceptance and new-post notifications;
only the recipient can read, mark them as read, or delete them. New-post alerts
contain no story text; tapping an acceptance or new-post alert marks it read and
opens its linked room. Repeated device-PIN failures create a self-only security
warning at 3, 5 and 10 attempts within an hour. Other notification types and
push routing are still unmigrated.
The isolated room demo also supports encrypted OOC messages and recipient-only
OOC notifications; opening an OOC alert opens the room and chat after unlock.
OOC history currently uses a full live query. Pagination and local delivery
optimization are deferred until feature work is complete.
The full room screen is not yet connected to the new service; it still uses the
legacy schema.
The existing room editor now uses a post-writer interface. An encrypted writer
for the demo schema exists, but is not yet selected by the full room screen.
The remaining room metadata and features still need to be migrated before that
switch is safe.

Finalization compares the approved encrypted staged and published documents;
it cannot establish that the importer included everything in the original
backup. The importer must verify that separately, and the other participant
must review the staged content. A concurrent finalization can still report
completion if a participant edits a post after another finalizer completed.
The emulator-only start function checks the room for existing posts in a
transaction. The test rules require each normal post creation to atomically
advance a room write guard, so a concurrent write conflicts with that check.
Production rollout requires production backend and rules, additional security
review, app integration and real-device validation.
