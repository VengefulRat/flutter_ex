const assert = require('node:assert/strict');
const { test } = require('node:test');
const { startRestore } = require('./start_restore');

const request = {
  auth: { uid: 'user', token: { firebase: { sign_in_provider: 'password' } } },
  data: {
    sessionId: 'room', importerCode: 'alice', reviewerCode: 'bob',
    postCount: 2, metadataCount: 1,
  },
};

function fixture() {
  const documents = {
    'accounts_v2/user': { code: 'alice' },
    'sessions_v2/room': { participants: ['alice', 'bob'] },
    'sessions_v2/room/keys/alice': { key: true },
    'sessions_v2/room/keys/bob': { key: true },
  };
  function collection(path) {
    return {
      doc: (id) => document(`${path}/${id}`),
      limit: () => ({ path, query: true }),
    };
  }
  function document(path) {
    return { path, collection: (name) => collection(`${path}/${name}`) };
  }
  return {
    documents,
    db: {
      collection,
      runTransaction: async (callback) => {
        const writes = [];
        const result = await callback({
          get: async (ref) => {
            if (ref.query) {
              return { empty: !Object.keys(documents).some((path) => path.startsWith(`${ref.path}/`)) };
            }
            const value = documents[ref.path];
            return { exists: value !== undefined, data: () => value && structuredClone(value) };
          },
          set: (ref, value) => writes.push([ref.path, value]),
        });
        for (const [path, value] of writes) documents[path] = value;
        return result;
      },
    },
  };
}

test('requires a password account and a valid room participant', async () => {
  const { db } = fixture();
  await assert.rejects(startRestore(db, { ...request, auth: null }), { code: 'unauthenticated' });
  await assert.rejects(startRestore(db, {
    ...request, auth: { ...request.auth, token: { firebase: { sign_in_provider: 'anonymous' } } },
  }), { code: 'unauthenticated' });
  await assert.rejects(startRestore(db, {
    ...request, data: { ...request.data, importerCode: 'bob', reviewerCode: 'alice' },
  }), { code: 'permission-denied' });
  await assert.rejects(startRestore(db, {
    ...request, data: { ...request.data, sessionId: '../other' },
  }), { code: 'invalid-argument' });
});

test('refuses missing keys and existing posts without freezing the room', async () => {
  const { db, documents } = fixture();
  delete documents['sessions_v2/room/keys/bob'];
  await assert.rejects(startRestore(db, request), { code: 'failed-precondition' });
  documents['sessions_v2/room/keys/bob'] = { key: true };
  documents['sessions_v2/room/posts/existing'] = { text: 'preserved' };
  await assert.rejects(startRestore(db, request), {
    code: 'failed-precondition',
    message: 'The room already has posts. Use an empty room.',
  });
  assert.equal(documents['sessions_v2/room/restore/state'], undefined);
  assert.deepEqual(documents['sessions_v2/room/posts/existing'], { text: 'preserved' });
});

test('starts and safely versions retries without changing approved restores', async () => {
  const { db, documents } = fixture();
  const statePath = 'sessions_v2/room/restore/state';
  assert.deepEqual(await startRestore(db, request), { reviewVersion: 0 });
  assert.deepEqual(await startRestore(db, request), { reviewVersion: 1 });
  documents[statePath].status = 'approved';
  await assert.rejects(startRestore(db, request), { code: 'failed-precondition' });
  assert.equal(documents[statePath].status, 'approved');
});
