// Emulator-only prototype. This is not a deployable production function.
const { initializeApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');
const { onCall, HttpsError } = require('firebase-functions/v2/https');
const { finalizeRestore } = require('./finalize_restore');
const { startRestore } = require('./start_restore');

initializeApp();
const db = getFirestore();

function assertEmulator() {
  if (process.env.FUNCTIONS_EMULATOR !== 'true' ||
      process.env.FIRESTORE_EMULATOR_HOST !== '127.0.0.1:18764' ||
      process.env.GCLOUD_PROJECT !== 'demo-lore-migration') {
    throw new HttpsError('failed-precondition', 'This function is emulator-only.');
  }
}

exports.finalizeStagedRestore = onCall({ timeoutSeconds: 540 }, async (request) => {
  assertEmulator();
  return finalizeRestore(db, request);
});

exports.startStagedRestore = onCall(async (request) => {
  assertEmulator();
  return startRestore(db, request);
});
