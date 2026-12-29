/**
 * origin-policy.js Origin 安全策略与限流器单测（纯函数，时钟可注入）。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  LOCAL_HOSTS,
  POLICY_DEFAULTS,
  getSenderOrigin,
  urlOrigin,
  validateExtensionSender,
  originsMatch,
  isSecureOrigin,
  iframeAllowed,
  checkCredentialRequest,
  createRateLimiter,
} from '../src/background/origin-policy.js';

test('getSenderOrigin 优先 origin 字段，其次从 url 解析', () => {
  assert.equal(getSenderOrigin({ origin: 'https://a.com' }), 'https://a.com');
  assert.equal(
    getSenderOrigin({ url: 'https://b.com/path?x=1' }),
    'https://b.com',
  );
  assert.equal(getSenderOrigin(null), null);
  assert.equal(getSenderOrigin({}), null);
  assert.equal(getSenderOrigin({ url: 'not-a-url' }), null);
});

test('urlOrigin 解析失败返回 null', () => {
  assert.equal(urlOrigin('https://example.com/foo'), 'https://example.com');
  assert.equal(urlOrigin(''), null);
  assert.equal(urlOrigin(null), null);
  assert.equal(urlOrigin('ftp://example.com'), 'ftp://example.com');
});

test('validateExtensionSender：sender.id 缺失放行，存在且不一致拒绝', () => {
  assert.deepEqual(validateExtensionSender({ origin: 'https://a.com' }, 'self-id'), { ok: true });
  assert.deepEqual(validateExtensionSender({ id: 'self-id' }, 'self-id'), { ok: true });
  assert.deepEqual(validateExtensionSender({ id: 'other' }, 'self-id'), {
    ok: false,
    code: 'SENDER_ID_MISMATCH',
  });
  assert.deepEqual(validateExtensionSender(null, 'self-id'), { ok: false, code: 'BAD_SENDER' });
});

test('originsMatch：senderOrigin 与 payloadUrl 同源一致，否则 ORIGIN_MISMATCH / ORIGIN_UNPARSEABLE', () => {
  assert.deepEqual(originsMatch('https://a.com', 'https://a.com/login'), { ok: true });
  assert.deepEqual(originsMatch('https://a.com', 'https://b.com/login'), {
    ok: false,
    code: 'ORIGIN_MISMATCH',
  });
  assert.deepEqual(originsMatch(null, 'https://a.com'), {
    ok: false,
    code: 'ORIGIN_UNPARSEABLE',
  });
  assert.deepEqual(originsMatch('https://a.com', 'not-a-url'), {
    ok: false,
    code: 'ORIGIN_UNPARSEABLE',
  });
});

test('isSecureOrigin：https 放行；公网 http 拒绝；localhost 例外受策略开关控制', () => {
  assert.deepEqual(isSecureOrigin('https://example.com'), { ok: true });
  assert.deepEqual(isSecureOrigin('http://example.com'), {
    ok: false,
    code: 'INSECURE_HTTP',
  });
  for (const host of ['localhost', '127.0.0.1', '[::1]']) {
    assert.deepEqual(isSecureOrigin(`http://${host}:8080`), { ok: true }, host);
  }
  assert.deepEqual(
    isSecureOrigin('http://localhost:8080', { allowLocalHttp: false }),
    { ok: false, code: 'INSECURE_HTTP' },
  );
  assert.deepEqual(isSecureOrigin('file:///etc/passwd'), {
    ok: false,
    code: 'UNSUPPORTED_PROTOCOL',
  });
  assert.deepEqual(isSecureOrigin('nonsense'), {
    ok: false,
    code: 'ORIGIN_UNPARSEABLE',
  });
});

test('iframeAllowed：主框架 / 无 frameId 放行；iframe 默认拒绝，白名单放行', () => {
  const policy = { ...POLICY_DEFAULTS };
  assert.deepEqual(iframeAllowed({ frameId: 0 }, policy), { ok: true });
  assert.deepEqual(iframeAllowed({}, policy), { ok: true });
  assert.deepEqual(iframeAllowed({ frameId: 2, origin: 'https://a.com' }, policy), {
    ok: false,
    code: 'IFRAME_BLOCKED',
  });
  const whitelist = { ...policy, allowedIframeOrigins: ['https://a.com'] };
  assert.deepEqual(iframeAllowed({ frameId: 2, origin: 'https://a.com' }, whitelist), {
    ok: true,
  });
  const allowAll = { ...policy, allowIframes: true };
  assert.deepEqual(iframeAllowed({ frameId: 2, origin: 'https://b.com' }, allowAll), {
    ok: true,
  });
});

test('checkCredentialRequest：合法 HTTPS 主框架请求放行并返回 origin', () => {
  const sender = {
    origin: 'https://example.com',
    url: 'https://example.com/login',
    frameId: 0,
  };
  const r = checkCredentialRequest({ sender, payloadUrl: 'https://example.com/login', runtimeId: null });
  assert.deepEqual(r, { ok: true, origin: 'https://example.com' });
});

test('checkCredentialRequest：公网 HTTP 拒绝（INSECURE_HTTP）', () => {
  const sender = { origin: 'http://example.com', url: 'http://example.com/login', frameId: 0 };
  const r = checkCredentialRequest({ sender, payloadUrl: 'http://example.com/login' });
  assert.equal(r.ok, false);
  assert.equal(r.code, 'INSECURE_HTTP');
});

test('checkCredentialRequest：localhost HTTP 默认放行，关闭本地例外后拒绝', () => {
  const sender = { origin: 'http://localhost:3000', url: 'http://localhost:3000/login', frameId: 0 };
  const ok = checkCredentialRequest({ sender, payloadUrl: 'http://localhost:3000/login' });
  assert.equal(ok.ok, true);
  const denied = checkCredentialRequest({
    sender,
    payloadUrl: 'http://localhost:3000/login',
    policy: { allowLocalHttp: false },
  });
  assert.equal(denied.ok, false);
  assert.equal(denied.code, 'INSECURE_HTTP');
});

test('checkCredentialRequest：sender 非本扩展 runtime id 拒绝（SENDER_ID_MISMATCH）', () => {
  const sender = { id: 'other-extension', origin: 'https://example.com', frameId: 0 };
  const r = checkCredentialRequest({
    sender,
    payloadUrl: 'https://example.com/login',
    runtimeId: 'self-id',
  });
  assert.deepEqual(r, { ok: false, code: 'SENDER_ID_MISMATCH' });
});

test('checkCredentialRequest：origin 与 payloadUrl 不一致拒绝（ORIGIN_MISMATCH）', () => {
  const sender = { origin: 'https://a.com', url: 'https://a.com', frameId: 0 };
  const r = checkCredentialRequest({ sender, payloadUrl: 'https://b.com/login' });
  assert.equal(r.ok, false);
  assert.equal(r.code, 'ORIGIN_MISMATCH');
});

test('checkCredentialRequest：iframe 默认拒绝（IFRAME_BLOCKED）', () => {
  const sender = { origin: 'https://example.com', url: 'https://example.com', frameId: 3 };
  const r = checkCredentialRequest({ sender, payloadUrl: 'https://example.com' });
  assert.deepEqual(r, { ok: false, code: 'IFRAME_BLOCKED' });
});

test('限流器：达到上限返回 RATE_LIMITED，窗口滑动恢复后放行', () => {
  let t = 100_000;
  const limiter = createRateLimiter({ limit: 3, windowMs: 1_000, clock: () => t });

  assert.equal(limiter.check('https://a.com', t).allowed, true);
  assert.equal(limiter.check('https://a.com', t).allowed, true);
  assert.equal(limiter.check('https://a.com', t).allowed, true);
  const fourth = limiter.check('https://a.com', t);
  assert.equal(fourth.allowed, false);
  assert.equal(fourth.code, 'RATE_LIMITED');

  // 另一 origin 不受影响
  assert.equal(limiter.check('https://b.com', t).allowed, true);

  // 窗口外旧记录被剪枝，恢复放行
  t += 1_001;
  const after = limiter.check('https://a.com', t);
  assert.equal(after.allowed, true);

  limiter.reset();
  assert.equal(limiter.check('https://a.com', t).allowed, true);
});

test('限流器：空 origin 拒绝（ORIGIN_MISSING）', () => {
  const limiter = createRateLimiter({ limit: 2 });
  assert.deepEqual(limiter.check(''), { allowed: false, code: 'ORIGIN_MISSING', remaining: 0 });
});

test('LOCAL_HOSTS 与策略默认值符合预期', () => {
  assert.ok(LOCAL_HOSTS.has('localhost'));
  assert.ok(LOCAL_HOSTS.has('127.0.0.1'));
  assert.equal(POLICY_DEFAULTS.limitPerMinute, 30);
  assert.equal(POLICY_DEFAULTS.allowLocalHttp, true);
  assert.equal(POLICY_DEFAULTS.allowIframes, false);
});
