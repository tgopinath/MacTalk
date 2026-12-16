// Rules tests for MacTalk's channels, SOS and video paths against the local Realtime Database emulator.
// Start it:  java -jar ~/.cache/firebase/emulators/firebase-database-emulator-*.jar --port 9555
// Run:       node Tests/rules.test.mjs database.rules.json
import fs from 'node:fs'
const NS = 'mactalk-test', BASE = 'http://localhost:9555'
const rules = fs.readFileSync(process.argv[2], 'utf8')
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url')
const token = (uid) => `${b64({ alg: 'none', typ: 'JWT' })}.${b64({ sub: uid, user_id: uid, email: uid + '@x.com', email_verified: true, iat: 1, exp: 9999999999, aud: 'p', iss: 'https://securetoken.google.com/p', firebase: { sign_in_provider: 'google.com' } })}.`
const req = async (method, path, body, who) => {
  const auth = who === 'owner' ? '' : '&auth=' + token(who)
  const r = await fetch(`${BASE}/${path}.json?ns=${NS}${auth}`, { method, body: body === undefined ? undefined : JSON.stringify(body),
    headers: who === 'owner' ? { Authorization: 'Bearer owner' } : {} })
  return r.status
}
let fails = 0
const expect = async (label, want, p) => { const got = (await p) === 200; if (got !== want) { fails++; console.log('FAIL', label) } else console.log('ok  ', label) }
const TS = { '.sv': 'timestamp' }

await req('PUT', '.settings/rules', JSON.parse(rules), 'owner')
await req('PUT', 'mactalk', {
  u: { alice: { friends: { bob: { since: 1 } } }, bob: { friends: { alice: { since: 1 } } } },
  channels: { 'grp-priv': { name: 'Private', owner: 'alice', members: { alice: 'Alice', bob: 'Bob' } } },
}, 'owner')

await expect('owner creates a public channel with directory entry', true, req('PATCH', 'mactalk', {
  'channels/grp-pub': { name: 'Hikers', owner: 'alice', public: true, topic: 'Trails', createdAt: TS, members: { alice: 'Alice' } },
  'u/alice/channels/grp-pub': { name: 'Hikers' },
  'directory/grp-pub': { name: 'Hikers', owner: 'alice', ownerName: 'Alice', topic: 'Trails', count: 1, createdAt: TS },
}, 'alice'))
await expect('private channel with a friend still works', true, req('PATCH', 'mactalk', {
  'channels/grp-two': { name: 'Two', owner: 'alice', createdAt: TS, members: { alice: 'Alice', bob: 'Bob' } },
  'u/alice/channels/grp-two': { name: 'Two' }, 'u/bob/channels/grp-two': { name: 'Two' },
}, 'alice'))
await expect('private channel with a stranger is refused', false, req('PATCH', 'mactalk', {
  'channels/grp-three': { name: 'Three', owner: 'alice', createdAt: TS, members: { alice: 'Alice', carol: 'Carol' } },
}, 'alice'))
await expect('stranger can list the directory', true, req('GET', 'mactalk/directory', undefined, 'carol'))
await expect('stranger cannot read the channel before joining', false, req('GET', 'mactalk/channels/grp-pub', undefined, 'carol'))
await expect('stranger joins the public channel', true, req('PATCH', 'mactalk', {
  'channels/grp-pub/members/carol': 'Carol', 'u/carol/channels/grp-pub': { name: 'Hikers' }, 'directory/grp-pub/count': 2,
}, 'carol'))
await expect('member reads the channel', true, req('GET', 'mactalk/channels/grp-pub', undefined, 'carol'))
await expect('member posts to the public channel', true, req('PATCH', 'mactalk', {
  'msgs/grp-pub/m00000000aaaa': { from: 'carol', kind: 'text', text: 'hi', at: TS },
  'u/alice/unread/grp-pub': { from: 'carol', msg: 'm00000000aaaa', kind: 'text', at: TS },
}, 'carol'))
await expect('stranger cannot add someone else', false, req('PUT', 'mactalk/channels/grp-pub/members/dave', 'Dave', 'carol'))
await expect('stranger cannot join a private channel', false, req('PUT', 'mactalk/channels/grp-priv/members/carol', 'Carol', 'carol'))
await expect('non-owner cannot write the directory listing', false, req('PATCH', 'mactalk/directory/grp-pub', { name: 'Spam' }, 'carol'))
await expect('directory listing for a private channel is refused', false, req('PUT', 'mactalk/directory/grp-priv', { name: 'Private', owner: 'alice' }, 'alice'))
await expect('owner removes and bans carol', true, req('PATCH', 'mactalk', {
  'channels/grp-pub/members/carol': null, 'u/carol/channels/grp-pub': null, 'channels/grp-pub/banned/carol': true, 'directory/grp-pub/count': 1,
}, 'alice'))
await expect('banned user cannot rejoin', false, req('PUT', 'mactalk/channels/grp-pub/members/carol', 'Carol', 'carol'))
await expect('dave joins then leaves', true, req('PUT', 'mactalk/channels/grp-pub/members/dave', 'Dave', 'dave'))
await expect('dave leaves', true, req('PATCH', 'mactalk', { 'channels/grp-pub/members/dave': null, 'directory/grp-pub/count': 1 }, 'dave'))

await expect('SOS with location to a friend', true, req('PATCH', 'mactalk', {
  'msgs/alice_bob/m00000000sos1': { from: 'alice', kind: 'sos', text: 'Help', lat: 13.0, lon: 80.2, at: TS },
  'u/bob/unread/alice_bob': { from: 'alice', msg: 'm00000000sos1', kind: 'sos', preview: 'SOS: Help', at: TS },
}, 'alice'))
await expect('SOS without location is refused', false, req('PUT', 'mactalk/msgs/alice_bob/m00000000sos2', { from: 'alice', kind: 'sos', text: 'Help', at: TS }, 'alice'))
await expect('SOS in a channel is refused', false, req('PUT', 'mactalk/msgs/grp-priv/m00000000sos3', { from: 'alice', kind: 'sos', lat: 1, lon: 1, at: TS }, 'alice'))
await expect('video message with mp4 blob', true, req('PATCH', 'mactalk', {
  'msgs/alice_bob/m00000000vid1': { from: 'alice', kind: 'video', duration: 9.5, at: TS },
  'blobs/alice_bob/m00000000vid1': { mime: 'video/mp4', data: 'AAAA' },
}, 'alice'))
await expect('oversized video blob refused', false, req('PATCH', 'mactalk', {
  'msgs/alice_bob/m00000000vid2': { from: 'alice', kind: 'video', duration: 9.5, at: TS },
  'blobs/alice_bob/m00000000vid2': { mime: 'video/mp4', data: 'A'.repeat(700001) },
}, 'alice'))
await expect('stranger cannot message alice directly', false, req('PUT', 'mactalk/msgs/alice_carol/m00000000x', { from: 'carol', kind: 'text', text: 'x', at: TS }, 'carol'))
await expect('owner deletes the public channel and its listing', true, req('PATCH', 'mactalk', {
  'channels/grp-pub': null, 'msgs/grp-pub': null, 'blobs/grp-pub': null, 'directory/grp-pub': null, 'u/alice/channels/grp-pub': null,
}, 'alice'))
console.log(fails ? `${fails} FAILED` : 'all passed')
process.exit(fails ? 1 : 0)
