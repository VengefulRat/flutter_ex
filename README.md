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

The normal app signs in with an email and password. Save the recovery key displayed during setup: it is needed to
recover encrypted data after a password reset if the old credentials are lost.
New accounts must verify their email using the link Firebase sends, then return
to the app and select "I've verified" before completing account and PIN-based
encryption setup. The chosen name is saved to the Firebase Auth account so
setup can resume after restarting or signing in on another device. Names are
reserved when setup completes; if the name is taken, choose another. The email
can be resent from the verification screen. If setup is interrupted, sign in
again to continue.
Existing accounts whose `accounts_v2` document has no
`verifiedEmailAtCreation` field are exempt, including any accounts created
before the new rules are published. Publish both root Firestore and Storage
rules when rolling out this change: older app versions cannot register new
accounts under the new rules, while the old rules do not enforce verification
against modified clients. Review existing accounts and avoid new registrations
during rollout if only known accounts should be exempt.
The existing home screen uses v2 profiles, discovery, invitations, room posts,
chapters, OOC chat, private diary and sandbox. Diary and sandbox records and
new images are encrypted with an account-specific key derived from the unlocked
identity. New images use the account-only Storage path in `storage.rules`;
publish those rules before uploading images. Publish `firestore.rules` before
using diary and sandbox: it enforces revision checks for their encrypted
records. Old unscoped local diary and
sandbox data is left untouched and is not imported automatically. Pending
changes are encrypted locally and retried when the feature is reopened.
Conflicting edits can be kept as a separate copy; conflicting deletions are
cancelled. Loading and synchronizing require a connection.
Room drafts are private and sync across devices; room notes, log entries,
stats and imported character and world snapshots are shared with the room
partner. Story-card titles, summaries, and new backgrounds are encrypted with
the room key and shared with both participants. If a card changes while you
edit it, copy your edits and reopen the roleplays list before retrying.
Loading customized cards and images requires additional room-key reads.
Refresh the tools or log to see changes. Private and room images are
cached locally as encrypted data, with a 200 MB least-recently-used limit.
Room history is also cached encrypted on this device. Opening or refreshing a
room fetches the latest 10 RP posts; OOC chat listens to the latest 20
messages. Older cached entries may be stale, and gaps can occur if more than
the recent window arrives while away. Use the reload-history button in the
room or OOC chat to download and refresh the full corresponding history;
this incurs reads for that history. Other record collections still reload from
Firestore when opened. Room images are encrypted
before upload. Publish the current Firestore and Storage rules before using
these features. Push notifications and story restoration are not yet
connected to v2.
Diary reminders are currently available on Android, not Windows.

Release tags matching the version in `pubspec.yaml` build Android and Windows
installers in GitHub Actions. A draft release is published only after both
builds succeed, with the asset names expected by the in-app updater.

The Storage rules restrict avatar changes to the owning account and legacy
story-card background access to room participants. Avatars remain public.
Other legacy Storage paths are denied by the rules; their files are not deleted
or migrated. Existing Firebase download URLs contain access tokens and can
still be used by anyone holding them even after rules are tightened. This
includes legacy images and old story-card backgrounds, which are not encrypted;
revoking their download tokens separately invalidates those links. Storage rule
checks for avatar writes and room media access also incur Firestore reads.

## Backend migration

The v2 Firestore rules and candidate indexes are in the repository root.
`firebase.backend.json` selects them separately from the existing Firebase
configuration to avoid changing the live app's rules accidentally. These rules
deny legacy collections and do not yet cover all app features.
The existing emulator configuration still uses the original copies under
`test/firestore`; use `firebase.backend.json` to check the root rules.
From the repository root, the focused rules check is:

```powershell
$env:LORE_BACKEND_RULES='1'
firebase emulators:exec --project demo-lore-migration --only firestore --config firebase.backend.json "node --test --test-concurrency=1 test\firestore\account_rules_test.js test\firestore\backend_profile_rules_test.js"
Remove-Item Env:\LORE_BACKEND_RULES
```

## Migration emulator tests

The local migration demo is separate from the normal app. Do not deploy the
rules, indexes or function under `test/firestore`.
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
the normal app uses the v2 account flow instead.
The debug entry uses the app's sign-in route with the isolated account flow;
normal sign-in uses the v2 account backend.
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
After unlocking a demo room, **Open real room (local test)** opens the existing
mobile or desktop room layout against the isolated encrypted backend.
It supports selecting chapters, posting, quoting, editing and deleting your
own posts through the original post-action menu, manual refresh and encrypted
OOC chat. Edits and deletions detect
changes made since the post was read; refresh after a conflict and copy an
unsaved edit before cancelling it. A draft stays in memory while editing but
is not saved after leaving. Chapter creation remains available in the demo room
but is disabled in this view, along with saved drafts, characters, log, tools
and media. Refresh and check the story before retrying an unconfirmed action.
The Android integration test currently fails when reopening the post-action
menu after an edit; the room integration is not yet verified end to end.
The normal room screen uses the v2 post adapter for v2 accounts. Room features
still need end-to-end testing on the target devices.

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
