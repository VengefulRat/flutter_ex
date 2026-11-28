const assert = require('node:assert/strict');
const { test } = require('node:test');
const { finalizeRestore } = require('./finalize_restore');

const request = {
  auth: { uid: 'user', token: { firebase: { sign_in_provider: 'password' } } },
  data: { sessionId: 'room', reviewVersion: 1 },
};

function fixture(onLiveRead, onMetadataRead = () => {}) {
  const approved = {
    status: 'approved', importerCode: 'importer', reviewerCode: 'reviewer',
    postCount: 1, metadataCount: 1, reviewVersion: 1, decisionVersion: 1,
  };
  const documents = {
    'accounts_v2/user': { code: 'importer' },
    'sessions_v2/room': { participants: ['importer', 'reviewer'] },
    'sessions_v2/room/restore/state': approved,
  };
  const stagedPosts = 'sessions_v2/room/restore/state/posts';
  const livePosts = 'sessions_v2/room/posts';
  const stagedMetadata = 'sessions_v2/room/restore/state/metadata';
  const liveMetadata = 'sessions_v2/room/story_metadata';
  const collections = {
    [stagedPosts]: [{ id: 'post', value: { content: 'original' } }],
    [livePosts]: [{ id: 'post', value: { content: 'original' } }],
    [stagedMetadata]: [{ id: '000000', value: { cipher: 'original' } }],
    [liveMetadata]: [{ id: '000000', value: { cipher: 'original' } }],
  };
  let transactions = 0;
  const snapshot = (value) => ({ data: () => structuredClone(value) });
  function document(path) {
    return {
      get: async () => snapshot(documents[path]),
      collection: (name) => collection(`${path}/${name}`),
    };
  }
  function collection(path) {
    const query = {
      limit: () => query,
      startAfter: () => query,
      get: async () => {
        if (path === livePosts) await onLiveRead({ documents, collections, approved, livePosts });
        if (path === liveMetadata) await onMetadataRead({ documents, collections, approved, liveMetadata });
        const docs = (collections[path] || []).map(({ id, value }) => ({
          id, data: () => structuredClone(value),
        }));
        return { docs, size: docs.length };
      },
    };
    return {
      doc: (id) => document(`${path}/${id}`),
      orderBy: () => query,
    };
  }
  return {
    db: {
      collection,
      runTransaction: async () => { transactions++; },
    },
    transactions: () => transactions,
  };
}

test('a concurrent completion remains successful if room posts then change', async () => {
  const { db, transactions } = fixture(({ documents, collections, approved, livePosts }) => {
    documents['sessions_v2/room/restore/state'] = { ...approved, status: 'completed' };
    collections[livePosts] = [{ id: 'post', value: { content: 'edited after completion' } }];
  });
  assert.deepEqual(await finalizeRestore(db, request), { status: 'completed' });
  assert.equal(transactions(), 0);
});

test('a metadata mismatch checks whether the same restore completed', async () => {
  const { db, transactions } = fixture(
    () => {},
    ({ documents, collections, approved, liveMetadata }) => {
      documents['sessions_v2/room/restore/state'] = { ...approved, status: 'completed' };
      collections[liveMetadata] = [{ id: '000000', value: { cipher: 'changed' } }];
    },
  );
  assert.deepEqual(await finalizeRestore(db, request), { status: 'completed' });
  assert.equal(transactions(), 0);
});

test('a mismatch is rejected unless the same approved restore completed', async () => {
  for (const changedState of [
    null,
    { status: 'completed', reviewVersion: 2, decisionVersion: 2 },
  ]) {
    const { db, transactions } = fixture(({ documents, collections, approved, livePosts }) => {
      if (changedState) {
        documents['sessions_v2/room/restore/state'] = { ...approved, ...changedState };
      }
      collections[livePosts] = [{ id: 'post', value: { content: 'different' } }];
    });
    await assert.rejects(finalizeRestore(db, request), {
      code: 'failed-precondition',
      message: 'Published documents do not match the approved restore.',
    });
    assert.equal(transactions(), 0);
  }
});

test('concurrent completion still requires the importer to be a room participant', async () => {
  const { db } = fixture(({ documents, collections, approved, livePosts }) => {
    documents['sessions_v2/room/restore/state'] = { ...approved, status: 'completed' };
    documents['sessions_v2/room'] = { participants: ['other', 'reviewer'] };
    collections[livePosts] = [];
  });
  await assert.rejects(finalizeRestore(db, request), { code: 'failed-precondition' });
});

test('database read errors are not treated as concurrent completion', async () => {
  const failure = new Error('Firestore unavailable');
  const { db } = fixture(() => { throw failure; });
  await assert.rejects(finalizeRestore(db, request), (error) => error === failure);
});
