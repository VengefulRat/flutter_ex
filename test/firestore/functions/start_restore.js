const { HttpsError } = require('firebase-functions/v2/https');

async function startRestore(db, request) {
  if (!request.auth || request.auth.token?.firebase?.sign_in_provider !== 'password') {
    throw new HttpsError('unauthenticated', 'Password authentication is required.');
  }
  const { sessionId, importerCode, reviewerCode, postCount, metadataCount } = request.data ?? {};
  if (typeof sessionId !== 'string' || !/^[a-zA-Z0-9_-]{1,128}$/.test(sessionId) ||
      typeof importerCode !== 'string' || typeof reviewerCode !== 'string' ||
      importerCode === reviewerCode ||
      !Number.isSafeInteger(postCount) || postCount < 0 ||
      !Number.isSafeInteger(metadataCount) || metadataCount < 1 || metadataCount > 1000000) {
    throw new HttpsError('invalid-argument', 'Invalid restore request.');
  }
  const accountRef = db.collection('accounts_v2').doc(request.auth.uid);
  const roomRef = db.collection('sessions_v2').doc(sessionId);
  const stateRef = roomRef.collection('restore').doc('state');
  const guardRef = roomRef.collection('write_guards').doc('posts');
  return db.runTransaction(async (tx) => {
    const [account, room, state, guard, posts] = await Promise.all([
      tx.get(accountRef), tx.get(roomRef), tx.get(stateRef), tx.get(guardRef),
      tx.get(roomRef.collection('posts').limit(1)),
    ]);
    const participants = room.data()?.participants;
    if (account.data()?.code !== importerCode ||
        !Array.isArray(participants) || participants.length !== 2 ||
        participants.some((value) =>
          typeof value !== 'string' || !/^[a-zA-Z0-9_-]{1,128}$/.test(value)) ||
        participants[0] === participants[1] ||
        !participants.includes(importerCode) || !participants.includes(reviewerCode)) {
      throw new HttpsError('permission-denied', 'The account is not a room participant.');
    }
    const keys = await Promise.all(participants.map(
      (code) => tx.get(roomRef.collection('keys').doc(code)),
    ));
    if (keys.some((key) => !key.exists)) {
      throw new HttpsError('failed-precondition', 'Room keys are missing.');
    }
    if (guard.exists &&
        (!Number.isSafeInteger(guard.data()?.revision) || guard.data().revision < 1)) {
      throw new HttpsError('failed-precondition', 'The room write guard is invalid.');
    }
    if (!posts.empty) {
      throw new HttpsError('failed-precondition', 'The room already has posts. Use an empty room.');
    }
    const current = state.data();
    let version = 0;
    if (state.exists) {
      if (current.importerCode !== importerCode || current.reviewerCode !== reviewerCode ||
          !['uploading', 'verifying', 'rejected', 'cancelled'].includes(current.status) ||
          !Number.isSafeInteger(current.reviewVersion) || current.reviewVersion < 0 ||
          current.reviewVersion >= Number.MAX_SAFE_INTEGER - 1 ||
          !Number.isSafeInteger(current.decisionVersion) || current.decisionVersion < 0 ||
          current.decisionVersion > current.reviewVersion) {
        throw new HttpsError('failed-precondition', 'The existing restore cannot be restarted.');
      }
      version = current.reviewVersion + 1;
    }
    tx.set(stateRef, {
      status: 'uploading',
      importerCode,
      reviewerCode,
      postCount,
      metadataCount,
      reviewVersion: version,
      decisionVersion: current?.decisionVersion ?? 0,
    });
    return { reviewVersion: version };
  });
}

module.exports = { startRestore };
