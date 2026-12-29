/**
 * protocol.js 纯协议函数单测（node:test + node:assert/strict）。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  NATIVE_HOST_NAME,
  NATIVE_MESSAGE_TYPE,
  MSG_IN,
  MSG_OUT,
  LOCKED_CODE,
  LOCKED_MESSAGE,
  newRequestId,
  buildNativeMessage,
  matchNativeResponse,
  isLockedNativeResponse,
  buildLockedResponse,
  buildErrorResponse,
  buildOkResponse,
  unwrapNativeResponse,
  webEntryId,
} from '../src/background/protocol.js';

test('常量与协议约定固定', () => {
  assert.equal(NATIVE_HOST_NAME, 'app.pinevault.bridge');
  assert.equal(NATIVE_MESSAGE_TYPE.SEARCH, 'search');
  assert.equal(NATIVE_MESSAGE_TYPE.GET_CREDENTIAL, 'getCredential');
  assert.equal(NATIVE_MESSAGE_TYPE.UNLOCK_STATUS, 'unlockStatus');
  assert.equal(NATIVE_MESSAGE_TYPE.SAVE_CREDENTIAL, 'saveCredential');
  assert.equal(MSG_IN.SEARCH, 'PV_SEARCH');
  assert.equal(MSG_IN.FILL_REQUEST, 'PV_FILL_REQUEST');
  assert.equal(MSG_IN.SAVE_PROMPT, 'PV_SAVE_PROMPT');
  assert.equal(MSG_IN.GET_STATUS, 'PV_GET_STATUS');
  assert.equal(MSG_OUT.FILL_CREDENTIAL, 'PV_FILL_CREDENTIAL');
  assert.equal(MSG_OUT.SAVE_FEEDBACK, 'PV_SAVE_FEEDBACK');
  assert.equal(LOCKED_CODE, 'LOCKED');
  assert.ok(LOCKED_MESSAGE.length > 0);
});

test('newRequestId 生成唯一字符串', () => {
  const a = newRequestId();
  const b = newRequestId();
  assert.equal(typeof a, 'string');
  assert.ok(a.length > 0);
  assert.notEqual(a, b);
});

test('buildNativeMessage 填充默认值与显式字段', () => {
  const msg = buildNativeMessage({ type: 'search', origin: 'https://example.com' });
  assert.equal(msg.type, 'search');
  assert.equal(msg.origin, 'https://example.com');
  assert.deepEqual(msg.params, {});
  assert.equal(msg.auth, null);
  assert.ok(typeof msg.id === 'string' && msg.id.length > 0);

  const full = buildNativeMessage({
    id: 'fixed-id',
    type: 'getCredential',
    origin: 'https://a.com',
    params: { entryId: 'e1' },
    auth: { token: 't' },
  });
  assert.deepEqual(full, {
    id: 'fixed-id',
    type: 'getCredential',
    origin: 'https://a.com',
    params: { entryId: 'e1' },
    auth: { token: 't' },
  });
});

test('matchNativeResponse 按 id 配对，空值 / 错 id 拒绝', () => {
  assert.equal(matchNativeResponse({ id: 'x' }, 'x'), true);
  assert.equal(matchNativeResponse({ id: 'y' }, 'x'), false);
  assert.equal(matchNativeResponse(null, 'x'), false);
  assert.equal(matchNativeResponse(undefined, 'x'), false);
  assert.equal(matchNativeResponse('not-object', 'x'), false);
});

test('isLockedNativeResponse 识别 locked / unauthenticated / locked_out（status 与 code 两种写法）', () => {
  for (const status of ['locked', 'unauthenticated', 'locked_out']) {
    assert.equal(isLockedNativeResponse({ status }), true, `status=${status}`);
    assert.equal(isLockedNativeResponse({ code: status }), true, `code=${status}`);
  }
  assert.equal(isLockedNativeResponse({ status: 'unlocked' }), false);
  assert.equal(isLockedNativeResponse({ ok: true, entries: [] }), false);
  assert.equal(isLockedNativeResponse(null), false);
  assert.equal(isLockedNativeResponse(undefined), false);
});

test('isLockedNativeResponse 兼容 error 对象、大写 LOCKED；unauthorized / challengeInvalid 不算未解锁', () => {
  // Rust/Dart 错误帧：error: { code, message } 对象，code 小写 'locked'。
  assert.equal(isLockedNativeResponse({ ok: false, error: { code: 'locked', message: 'vault is locked' } }), true);
  // 历史大写写法同样识别。
  assert.equal(isLockedNativeResponse({ code: 'LOCKED' }), true);
  assert.equal(isLockedNativeResponse({ error: { code: 'locked' } }), true);
  // 会话 / HMAC 失败不应误判为未解锁，避免未认证死循环提示。
  assert.equal(isLockedNativeResponse({ ok: false, error: { code: 'unauthorized' } }), false);
  assert.equal(isLockedNativeResponse({ ok: false, error: { code: 'challengeInvalid' } }), false);
  assert.equal(isLockedNativeResponse({ ok: false, code: 'notFound' }), false);
});

test('unwrapNativeResponse：解包 Rust/Dart 信封 body，items -> entries、item -> credential', () => {
  // search 真实形态：body.items
  const searchResp = {
    id: 'r1',
    type: 'search',
    ok: true,
    body: {
      items: [
        { id: 'e1', title: 'GitHub', username: 'alice', urls: ['https://github.com'] },
      ],
    },
  };
  const searchOut = unwrapNativeResponse(searchResp);
  assert.equal(searchOut.ok, true);
  assert.deepEqual(searchOut.entries, searchResp.body.items);
  assert.deepEqual(searchOut.items, searchResp.body.items);
  assert.equal(searchOut.body, undefined);

  // getCredential 真实形态：body.item，totpSecret 同步暴露为 totp。
  const fillResp = {
    id: 'r2',
    type: 'getCredential',
    ok: true,
    body: {
      item: {
        id: 'e1',
        title: 'GitHub',
        username: 'alice',
        password: 's3cret',
        totpSecret: '123456',
      },
    },
  };
  const fillOut = unwrapNativeResponse(fillResp);
  assert.equal(fillOut.ok, true);
  assert.deepEqual(fillOut.credential, {
    id: 'e1',
    title: 'GitHub',
    username: 'alice',
    password: 's3cret',
    totpSecret: '123456',
    totp: '123456',
  });
  assert.deepEqual(fillOut.item, fillResp.body.item);

  // unlockStatus 真实形态：body.unlocked 平铺到顶层。
  const statusResp = { id: 'r3', type: 'unlockStatus', ok: true, body: { unlocked: true } };
  const statusOut = unwrapNativeResponse(statusResp);
  assert.equal(statusOut.unlocked, true);
});

test('unwrapNativeResponse：错误帧摊平 error 对象，保留 ok=false 与错误码文案', () => {
  const errResp = {
    id: 'r4',
    type: 'search',
    ok: false,
    error: { code: 'locked', message: 'vault is locked' },
  };
  const out = unwrapNativeResponse(errResp);
  assert.equal(out.ok, false);
  assert.equal(out.code, 'locked');
  assert.equal(out.error, 'vault is locked');
  assert.deepEqual(out.error, 'vault is locked');
});

test('unwrapNativeResponse：扁平形态与空值原样返回，不破坏现有调用', () => {
  const flat = { ok: true, entries: [{ id: 'e1' }] };
  assert.deepEqual(unwrapNativeResponse(flat), flat);
  assert.equal(unwrapNativeResponse(null), null);
  assert.equal(unwrapNativeResponse(undefined), undefined);
  assert.equal(unwrapNativeResponse('not-object'), 'not-object');
  // body 为数组 / 非对象时不展开。
  assert.deepEqual(unwrapNativeResponse({ ok: true, body: [1, 2] }), { ok: true, body: [1, 2] });
});

test('webEntryId：同一 url + 用户名生成稳定 id，不同输入不同', () => {
  const a = webEntryId({ url: 'https://example.com/login', username: 'alice' });
  const b = webEntryId({ url: 'https://example.com/login', username: 'alice' });
  const c = webEntryId({ url: 'https://other.com/login', username: 'alice' });
  assert.equal(a, b);
  assert.notEqual(a, c);
  assert.match(a, /^web-[0-9a-f]+$/);
});

test('buildLockedResponse 输出结构化未解锁响应', () => {
  const r = buildLockedResponse();
  assert.deepEqual(r, { ok: false, code: LOCKED_CODE, error: LOCKED_MESSAGE });
});

test('buildErrorResponse 合并附加字段', () => {
  const r = buildErrorResponse('ORIGIN_MISMATCH', 'Origin 不一致', { field: 'url' });
  assert.deepEqual(r, {
    ok: false,
    code: 'ORIGIN_MISMATCH',
    error: 'Origin 不一致',
    field: 'url',
  });
});

test('buildOkResponse 展开对象数据，非对象包成 data 字段', () => {
  const r = buildOkResponse({ entries: [1, 2] });
  assert.deepEqual(r, { ok: true, entries: [1, 2] });
  const scalar = buildOkResponse('hello');
  assert.deepEqual(scalar, { ok: true, data: 'hello' });
});
