/**
 * save-prompt.js 导出契约、纯函数 shouldPromptSave 与消息处理流程测试。
 * 防抖 Map 为模块级状态，用例间使用不同用户名避免相互影响。
 */
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';

const notifyCalls = [];
const requesterCalls = [];
let requesterResp = { ok: true };
let savePromptEnabled = true;

const chromeMock = {
  storage: {
    local: {
      get: async () => ({ savePromptEnabled }),
    },
  },
};

let savePrompt;

before(async () => {
  globalThis.chrome = chromeMock;
  savePrompt = await import('../src/background/save-prompt.js');
});

after(() => {
  delete globalThis.chrome;
});

const deps = {
  requestNative: async (payload, origin) => {
    requesterCalls.push({ payload, origin });
    return requesterResp;
  },
  notifyTab: async (tabId, msg) => notifyCalls.push({ tabId, msg }),
};

const sender = {
  origin: 'https://example.com',
  url: 'https://example.com/login',
  tab: { id: 1 },
};

test('导出契约：常量与纯函数 / 处理函数存在', () => {
  assert.equal(savePrompt.PASSWORD_MAX_LEN, 1024);
  assert.equal(savePrompt.USERNAME_MAX_LEN, 256);
  assert.equal(savePrompt.DEBOUNCE_WINDOW_MS, 60_000);
  assert.equal(typeof savePrompt.shouldPromptSave, 'function');
  assert.equal(typeof savePrompt.handleSavePromptMessage, 'function');
});

test('shouldPromptSave：空候选 / 非法 URL 返回 false', () => {
  assert.equal(savePrompt.shouldPromptSave(null, { url: 'https://a.com', username: 'u' }), true);
  assert.equal(savePrompt.shouldPromptSave({}, null), false);
  assert.equal(savePrompt.shouldPromptSave({}, { url: 'not-a-url', username: 'u' }), false);
  assert.equal(savePrompt.shouldPromptSave({}, { url: 'https://a.com' }), false);
});

test('shouldPromptSave：同 origin+用户名+密码不提示；用户名或密码变化提示', () => {
  const existing = { urls: ['https://example.com/'], username: 'alice', password: 'p1' };
  const same = { url: 'https://example.com/login', username: 'alice', password: 'p1' };
  assert.equal(savePrompt.shouldPromptSave(existing, same), false);

  const diffUser = { ...same, username: 'bob' };
  assert.equal(savePrompt.shouldPromptSave(existing, diffUser), true);

  const diffPass = { ...same, password: 'p2' };
  assert.equal(savePrompt.shouldPromptSave(existing, diffPass), true);

  const otherOrigin = { url: 'https://other.com/login', username: 'alice', password: 'p1' };
  assert.equal(savePrompt.shouldPromptSave(existing, otherOrigin), true);
});

test('非保存消息返回 null', async () => {
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SEARCH', payload: {} },
    sender,
    deps,
  );
  assert.equal(r, null);
});

test('origin 与 payloadUrl 不一致：返回 ORIGIN_MISMATCH', async () => {
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://b.com/login', username: 'u', password: 'p' } },
    sender,
    deps,
  );
  assert.equal(r.ok, false);
  assert.equal(r.code, 'ORIGIN_MISMATCH');
});

test('用户名无效：BAD_REQUEST 并通知页面', async () => {
  notifyCalls.length = 0;
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://example.com/login', username: '   ', password: 'p' } },
    sender,
    deps,
  );
  assert.equal(r.ok, false);
  assert.equal(r.code, 'BAD_REQUEST');
  assert.equal(notifyCalls.length, 1);
});

test('密码无效：BAD_REQUEST', async () => {
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://example.com/login', username: 'user-x', password: '' } },
    sender,
    deps,
  );
  assert.equal(r.ok, false);
  assert.equal(r.code, 'BAD_REQUEST');
});

test('有效凭据：转发 saveCredential 成功并回写反馈', async () => {
  requesterResp = { ok: true };
  notifyCalls.length = 0;
  requesterCalls.length = 0;

  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://example.com/login', username: 'alice-save', password: 's3cret' } },
    sender,
    deps,
  );
  assert.equal(r.ok, true);
  assert.deepEqual(r.data, { accepted: true });
  assert.equal(requesterCalls.length, 1);
  assert.equal(requesterCalls[0].origin, 'https://example.com');
  const params = requesterCalls[0].payload.params;
  assert.equal(requesterCalls[0].payload.type, 'saveCredential');
  // 契约对齐：`urls` 数组为主，`url` 单值作为兼容字段同时保留；`id` 为稳定本地归档 id。
  assert.deepEqual(params.urls, ['https://example.com/login']);
  assert.equal(params.url, 'https://example.com/login');
  assert.equal(typeof params.id, 'string');
  assert.ok(params.id.startsWith('web-'));
  assert.equal(params.title, 'https://example.com');
  assert.equal(params.username, 'alice-save');
  assert.equal(params.password, 's3cret');
  assert.equal(notifyCalls.length, 1);
  assert.equal(notifyCalls[0].msg.payload.ok, true);
});

test('Native 返回锁定：返回 LOCKED 并通知页面', async () => {
  requesterResp = { status: 'locked' };
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://example.com/login', username: 'alice-locked', password: 's3cret' } },
    sender,
    deps,
  );
  assert.equal(r.ok, false);
  assert.equal(r.code, 'LOCKED');
});

test('60 秒防抖：同 origin+用户名第二次请求不再调用 Native Host', async () => {
  requesterResp = { ok: true };
  requesterCalls.length = 0;
  const payload = { url: 'https://example.com/login', username: 'bob-debounce', password: 'p1' };

  const first = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload },
    sender,
    deps,
  );
  assert.equal(first.ok, true);
  const second = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload },
    sender,
    deps,
  );
  assert.equal(second.ok, true);
  assert.equal(second.data.debounced, true);
  assert.equal(requesterCalls.length, 1, '防抖窗口内只应请求一次 Native Host');
});

test('保存提示开关关闭：不请求 Native，返回 accepted=false', async () => {
  savePromptEnabled = false;
  const r = await savePrompt.handleSavePromptMessage(
    { type: 'PV_SAVE_PROMPT', payload: { url: 'https://example.com/login', username: 'carol-off', password: 'p' } },
    sender,
    deps,
  );
  assert.equal(r.ok, true);
  assert.deepEqual(r.data, { accepted: false, reason: 'disabled' });
  savePromptEnabled = true;
});
