/**
 * service-worker.js 路由测试：在 globalThis 注入 mock chrome，动态导入 SW 模块，
 * 捕获注册的 onMessage 回调，模拟 locked / 合法 HTTPS 搜索 / 身份与 Origin 校验等路径。
 *
 * 注意：本文件在独立进程中运行（node --test 按文件隔离），globalThis.chrome 不影响其它用例。
 */
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';

// ---- 测试环境：先装 mock chrome，再动态导入 SW ----
const listeners = {
  onMessage: [],
  onInstalled: [],
  onStartup: [],
  contextClick: [],
};
const tabsSent = [];
const sentToNative = [];
const createdMenus = [];

/** 由用例注入：根据出站报文构造 Native 响应。 */
let responder = () => null;

const fakePort = {
  postMessage(msg) {
    sentToNative.push(msg);
    const resp = responder(msg);
    if (resp) portListeners.onMessage.forEach((cb) => cb(resp));
  },
  disconnect() {},
};
const portListeners = { onMessage: [], onDisconnect: [] };
fakePort.onMessage = { addListener(cb) { portListeners.onMessage.push(cb); } };
fakePort.onDisconnect = { addListener(cb) { portListeners.onDisconnect.push(cb); } };

const chromeMock = {
  runtime: {
    id: 'test-ext-id',
    lastError: null,
    connectNative: () => fakePort,
    sendMessage: async () => ({}),
    onMessage: { addListener(cb) { listeners.onMessage.push(cb); } },
    onInstalled: { addListener(cb) { listeners.onInstalled.push(cb); } },
    onStartup: { addListener(cb) { listeners.onStartup.push(cb); } },
  },
  contextMenus: {
    onClicked: { addListener(cb) { listeners.contextClick.push(cb); } },
    removeAll(cb) { if (typeof cb === 'function') cb(); },
    create(props) { createdMenus.push(props); },
  },
  tabs: {
    sendMessage: async (tabId, msg) => { tabsSent.push({ tabId, msg }); },
    query: async () => [{ id: 1, url: 'https://example.com/login' }],
  },
  storage: {
    local: {
      get: async () => ({ autoSubmit: false, inlineMenuEnabled: true }),
      set: async () => {},
    },
  },
  scripting: { executeScript: async () => [] },
};

let swModule;
let getNativeClient;

before(async () => {
  globalThis.chrome = chromeMock;
  swModule = await import('../src/background/service-worker.js');
  getNativeClient = (await import('../src/background/native-client.js')).getNativeClient;
  assert.ok(listeners.onMessage.length >= 1, 'SW 应注册 onMessage 监听');
});

after(() => {
  // 关闭单例 Native Client，清除可能挂起的重连定时器，避免测试进程挂起。
  try { getNativeClient && getNativeClient().close(); } catch { /* noop */ }
  delete globalThis.chrome;
});

/** 调用 SW 注册的 onMessage 回调，返回 sendResponse 收到的结构化结果。 */
function sendMessage(message, sender) {
  return new Promise((resolve) => {
    const cb = listeners.onMessage[0];
    cb(message, sender, (resp) => resolve(resp));
  });
}

const httpsSender = {
  origin: 'https://example.com',
  url: 'https://example.com/login',
  frameId: 0,
  tab: { id: 1 },
};

test('SW 模块加载并注册了消息 / 菜单 / 生命周期监听', () => {
  assert.ok(swModule);
  assert.ok(listeners.onMessage.length >= 1);
  assert.ok(listeners.contextClick.length >= 1);
  assert.ok(listeners.onInstalled.length >= 1);
  assert.ok(listeners.onStartup.length >= 1);
});

test('PV_SEARCH：未解锁时返回 LOCKED 结构化响应', async () => {
  responder = (msg) => ({ id: msg.id, status: 'locked' });

  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://example.com/login', query: 'github' } },
    httpsSender,
  );
  assert.equal(resp.ok, false);
  assert.equal(resp.code, 'LOCKED');
  assert.ok(resp.error && resp.error.length > 0);
});

test('PV_SEARCH：合法 HTTPS sender 走 mock native 响应返回条目', async () => {
  responder = (msg) => ({
    id: msg.id,
    entries: [{ id: 'e1', title: 'GitHub', username: 'alice' }],
  });

  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://example.com/login', query: 'github' } },
    httpsSender,
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.entries.length, 1);
  assert.equal(resp.entries[0].username, 'alice');

  // 出站报文携带 sender origin 与搜索参数
  const last = sentToNative[sentToNative.length - 1];
  assert.equal(last.origin, 'https://example.com');
  assert.deepEqual(last.params, { url: 'https://example.com/login', query: 'github' });
});

test('PV_SEARCH：sender.id 非本扩展 runtime id 时拒绝，不访问 Native Host', async () => {
  responder = () => ({ id: 'x', entries: [] });
  const before = sentToNative.length;

  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://example.com', query: 'q' } },
    { ...httpsSender, id: 'other-extension' },
  );
  assert.equal(resp.ok, false);
  assert.equal(resp.code, 'SENDER_ID_MISMATCH');
  assert.equal(sentToNative.length, before, '身份不匹配不应发起到 Native Host 的请求');
});

test('PV_SEARCH：origin 与 payloadUrl 不一致拒绝（ORIGIN_MISMATCH）', async () => {
  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://b.com/login', query: 'q' } },
    httpsSender,
  );
  assert.equal(resp.ok, false);
  assert.equal(resp.code, 'ORIGIN_MISMATCH');
});

test('PV_FILL_REQUEST：合法请求返回凭据并向标签页推送 FILL_CREDENTIAL', async () => {
  responder = (msg) => ({
    id: msg.id,
    credential: { username: 'alice', password: 's3cret', totp: '123456' },
  });

  const resp = await sendMessage(
    { type: 'PV_FILL_REQUEST', payload: { entryId: 'e1', url: 'https://example.com/login' } },
    httpsSender,
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.username, 'alice');
  assert.equal(resp.password, 's3cret');
  assert.equal(resp.totp, '123456');

  const pushed = tabsSent.find((t) => t.msg.type === 'PV_FILL_CREDENTIAL');
  assert.ok(pushed, '应向发起标签页推送填充消息');
  assert.equal(pushed.tabId, 1);
  assert.deepEqual(pushed.msg.payload, {
    username: 'alice',
    password: 's3cret',
    totp: '123456',
  });
});

test('PV_SEARCH：解包 Rust body.items 信封后返回 entries', async () => {
  responder = (msg) => ({
    id: msg.id,
    type: 'search',
    ok: true,
    body: {
      items: [
        { id: 'e1', title: 'GitHub', username: 'alice', urls: ['https://github.com'] },
      ],
    },
  });

  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://example.com/login', query: 'github' } },
    httpsSender,
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.entries.length, 1);
  assert.equal(resp.entries[0].username, 'alice');
});

test('PV_SEARCH：error 对象 locked 帧映射为 LOCKED 结构化响应', async () => {
  responder = (msg) => ({
    id: msg.id,
    ok: false,
    error: { code: 'locked', message: 'vault is locked' },
  });

  const resp = await sendMessage(
    { type: 'PV_SEARCH', payload: { url: 'https://example.com/login', query: 'q' } },
    httpsSender,
  );
  assert.equal(resp.ok, false);
  assert.equal(resp.code, 'LOCKED');
  assert.ok(resp.error && resp.error.length > 0);
});

test('PV_FILL_REQUEST：解包 body.item 信封，回填用户名 / 密码 / TOTP', async () => {
  responder = (msg) => ({
    id: msg.id,
    type: 'getCredential',
    ok: true,
    body: {
      item: { username: 'alice', password: 's3cret', totpSecret: '654321' },
    },
  });
  tabsSent.length = 0;

  const resp = await sendMessage(
    { type: 'PV_FILL_REQUEST', payload: { entryId: 'e1', url: 'https://example.com/login' } },
    httpsSender,
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.username, 'alice');
  assert.equal(resp.password, 's3cret');
  assert.equal(resp.totp, '654321');

  const pushed = tabsSent.find((t) => t.msg.type === 'PV_FILL_CREDENTIAL');
  assert.ok(pushed, '应向发起标签页推送填充消息');
  assert.deepEqual(pushed.msg.payload, {
    username: 'alice',
    password: 's3cret',
    totp: '654321',
  });
});

test('PV_SAVE_PROMPT：解包保存响应 body 信封并回写已保存反馈', async () => {
  responder = (msg) => ({ id: msg.id, ok: true, body: { saved: true, id: 'web-abc' } });
  tabsSent.length = 0;

  const resp = await sendMessage(
    {
      type: 'PV_SAVE_PROMPT',
      payload: { url: 'https://example.com/login', username: 'alice-save-unwrap', password: 's3cret' },
    },
    httpsSender,
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.data.accepted, true);

  const feedback = tabsSent.find((t) => t.msg.type === 'PV_SAVE_FEEDBACK');
  assert.ok(feedback, '应回写保存反馈');
  assert.equal(feedback.msg.payload.ok, true);
});

test('PV_GET_STATUS：未解锁返回 LOCKED，已解锁返回 unlocked=true', async () => {
  responder = (msg) => ({ id: msg.id, status: 'locked' });
  const locked = await sendMessage({ type: 'PV_GET_STATUS' }, httpsSender);
  assert.equal(locked.ok, false);
  assert.equal(locked.code, 'LOCKED');

  responder = (msg) => ({ id: msg.id, unlocked: true });
  const open = await sendMessage({ type: 'PV_GET_STATUS' }, httpsSender);
  assert.equal(open.ok, true);
  assert.equal(open.unlocked, true);
});

test('未知消息类型 / 非法消息分别返回 UNKNOWN_TYPE / BAD_MESSAGE', async () => {
  const unknown = await sendMessage({ type: 'PV_NOT_A_TYPE' }, httpsSender);
  assert.equal(unknown.ok, false);
  assert.equal(unknown.code, 'UNKNOWN_TYPE');

  const bad = await sendMessage(null, httpsSender);
  assert.equal(bad.ok, false);
  assert.equal(bad.code, 'BAD_MESSAGE');
});
