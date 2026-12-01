const assert = require('node:assert/strict');
const { test } = require('node:test');

const project = 'demo-lore-migration';
const host = process.env.FIRESTORE_EMULATOR_HOST || '127.0.0.1:28764';
const base = `http://${host}/v1/projects/${project}/databases/(default)/documents`;
const prefix = `projects/${project}/databases/(default)/documents/`;

function token(uid, verified = true) {
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
  const now = Math.floor(Date.now() / 1000);
  return `${encode({ alg: 'none', typ: 'JWT' })}.${encode({
    iss: `https://securetoken.google.com/${project}`,
    aud: project, sub: uid, user_id: uid, iat: now, exp: now + 3600,
    auth_time: now, email_verified: verified,
    firebase: { sign_in_provider: 'password', identities: {} },
  })}.`;
}

function field(value) {
  if (value instanceof Date) return { timestampValue: value.toISOString() };
  if (typeof value === 'boolean') return { booleanValue: value };
  if (typeof value === 'number') return { integerValue: String(value) };
  return { stringValue: value };
}

function write(path, data) {
  return {
    update: {
      name: prefix + path,
      fields: Object.fromEntries(Object.entries(data).map(([key, value]) => [key, field(value)])),
    },
  };
}

async function commit(uid, writes, verified = true) {
  const response = await fetch(`${base}:commit`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token(uid, verified)}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ writes }),
  });
  return { status: response.status, text: await response.text() };
}

test('public profile details can be edited only by their owner', async () => {
  const uid = 'writer';
  const code = 'LR-3456-789A';
  const original = {
    uid, code, displayName: uid, displayNameOriginal: uid, isDiscoverable: false,
  };
  const created = await commit(uid, [
    write(`accounts_v2/${uid}`, { code, verifiedEmailAtCreation: true }),
    write(`profiles_v2/${code}`, original),
    write(`names_v2/${uid}`, { code }),
  ]);
  assert.equal(created.status, 200, created.text);
  const profile = {
    ...original, bio: 'A story idea', avatarUrl: 'https://example.invalid/avatar',
    writingStyle: 'Collaborative', postFrequency: 'Weekly', lastSeen: new Date(),
  };
  for (const [actor, data, status] of [
    [uid, profile, 200],
    ['other', profile, 403],
    [uid, { ...profile, bio: 10 }, 403],
    [uid, { ...profile, pinHash: 'secret' }, 403],
  ]) {
    const result = await commit(actor, [write(`profiles_v2/${code}`, data)]);
    assert.equal(result.status, status, result.text);
  }
});

test('new accounts require verified email while existing accounts keep access', async () => {
  const uid = 'newuser';
  const code = 'LR-9999-9999';
  const profile = {
    uid, code, displayName: uid, displayNameOriginal: uid, isDiscoverable: false,
  };
  const registration = (account) => [
    write(`accounts_v2/${uid}`, account),
    write(`profiles_v2/${code}`, profile),
    write(`names_v2/${uid}`, { code }),
  ];
  let result = await commit(uid, registration({ code, verifiedEmailAtCreation: true }), false);
  assert.equal(result.status, 403, result.text);
  result = await commit(uid, registration({ code }), true);
  assert.equal(result.status, 403, result.text);
  result = await commit(uid, [
    write(`private_v2/${uid}/data/settings`, { value: 'blocked' }),
  ], false);
  assert.equal(result.status, 403, result.text);
  result = await commit(uid, registration({ code, verifiedEmailAtCreation: true }), true);
  assert.equal(result.status, 200, result.text);
  result = await commit(uid, [
    write(`private_v2/${uid}/data/settings`, { value: 'blocked after email change' }),
  ], false);
  assert.equal(result.status, 403, result.text);
  result = await commit(uid, [write(`accounts_v2/${uid}`, { code })], false);
  assert.equal(result.status, 403, result.text);
  result = await commit(uid, [
    write(`private_v2/${uid}/data/settings`, { value: 'allowed' }),
  ], true);
  assert.equal(result.status, 200, result.text);

  const seeded = await fetch(`${base}:commit`, {
    method: 'POST',
    headers: { Authorization: 'Bearer owner', 'Content-Type': 'application/json' },
    body: JSON.stringify({ writes: [
      write('accounts_v2/legacy-user', { code: 'LR-2345-678A' }),
    ] }),
  });
  assert.equal(seeded.status, 200, await seeded.text());
  result = await commit('legacy-user', [
    write('private_v2/legacy-user/data/settings', { value: 'legacy access' }),
  ], false);
  assert.equal(result.status, 200, result.text);

  for (const [actor, verified, status] of [
    [uid, false, 200],
    ['new-unverified', false, 404],
    ['other', true, 403],
  ]) {
    const path = actor === 'new-unverified' ? actor : uid;
    const response = await fetch(`${base}/accounts_v2/${path}`, {
      headers: { Authorization: `Bearer ${token(actor, verified)}` },
    });
    assert.equal(response.status, status, await response.text());
  }
});

test('concurrent registrations cannot claim the same name', async () => {
  const name = 'sharedname';
  const registration = (uid, code) => [
    write(`accounts_v2/${uid}`, { code, verifiedEmailAtCreation: true }),
    write(`profiles_v2/${code}`, {
      uid, code, displayName: name, displayNameOriginal: name, isDiscoverable: false,
    }),
    write(`names_v2/${name}`, { code }),
  ];
  const users = [
    ['name-race-one', 'LR-2222-2222'],
    ['name-race-two', 'LR-3333-3333'],
  ];
  const results = await Promise.all(users.map(([uid, code]) => commit(uid, registration(uid, code))));
  assert.deepEqual(results.map(result => result.status).sort(), [200, 403]);
  for (let i = 0; i < users.length; i++) {
    const response = await fetch(`${base}/accounts_v2/${users[i][0]}`, {
      headers: { Authorization: `Bearer ${token(users[i][0])}` },
    });
    assert.equal(response.status, results[i].status === 200 ? 200 : 404, await response.text());
  }
});

test('encrypted story cards are participant-only and revision guarded', async () => {
  const alice = 'LR-3456-789A';
  const bob = 'LR-BCDE-FGHJ';
  const eve = 'LR-KMNP-QRST';
  const roomPath = 'sessions_v2/card-room';
  const room = { requestId: 'request', participants: [alice, bob] };
  const admin = await fetch(`${base}:commit`, {
    method: 'POST',
    headers: { Authorization: 'Bearer owner', 'Content-Type': 'application/json' },
    body: JSON.stringify({ writes: [
      write('accounts_v2/card-alice', { code: alice }),
      write('accounts_v2/card-bob', { code: bob }),
      write('accounts_v2/card-eve', { code: eve }),
      {
        update: {
          name: prefix + roomPath,
          fields: {
            requestId: field(room.requestId),
            participants: { arrayValue: { values: room.participants.map(field) } },
          },
        },
      },
    ] }),
  });
  assert.equal(admin.status, 200, await admin.text());
  const roomWrite = (card, participants = room.participants) => ({
    update: {
      name: prefix + roomPath,
      fields: {
        requestId: field(room.requestId),
        participants: { arrayValue: { values: participants.map(field) } },
        ...Object.fromEntries(Object.entries(card).map(([key, value]) => [key, field(value)])),
      },
    },
  });
  const cipher = Buffer.alloc(20, 1).toString('base64');
  const iv = Buffer.alloc(12, 2).toString('base64');
  const first = { cardCipher: cipher, cardIv: iv, cardRevision: 1 };
  let result = await commit('card-alice', [roomWrite(first)]);
  assert.equal(result.status, 403, result.text);

  const seedKeys = await fetch(`${base}:commit`, {
    method: 'POST',
    headers: { Authorization: 'Bearer owner', 'Content-Type': 'application/json' },
    body: JSON.stringify({ writes: [
      write(`${roomPath}/keys/${alice}`, { fixture: 'key' }),
      write(`${roomPath}/keys/${bob}`, { fixture: 'key' }),
    ] }),
  });
  assert.equal(seedKeys.status, 200, await seedKeys.text());
  for (const [actor, data, participants, status] of [
    ['card-eve', first, room.participants, 403],
    ['card-alice', { ...first, cardIv: 'bad' }, room.participants, 403],
    ['card-alice', { ...first, title: 'plaintext' }, room.participants, 403],
    ['card-alice', first, [alice, eve], 403],
    ['card-alice', first, room.participants, 200],
    ['card-bob', first, room.participants, 403],
    ['card-bob', { ...first, cardRevision: 2 }, room.participants, 200],
    ['card-eve', { ...first, cardRevision: 3 }, room.participants, 403],
  ]) {
    result = await commit(actor, [roomWrite(data, participants)]);
    assert.equal(result.status, status, result.text);
  }
});
