/**
 * native-client.js 单测：注入 fake connectNative 返回 mock port，
 * 覆盖 id 配对、超时、断线批量 reject、close 清理与无悬挂定时器。
 */
import { test, afterEach } from 'node:test';
import assert from 'node:assert/strict';

import {
  RECONNECT_BACKOFF_MS,
  DEFAULT_TIMEOUT_MS,
  reconnectDelay,
  NativeClientError,
  createNativeClient,
} from '../src/background/native-client.js';

/** 记录已创建的客户端，便于测试结束后统一 close，避免悬挂重连定时器。 */
const clients = [];

function track(client) {
  clients.push(client);
  return client;
}

afterEach(() => {
  // 每个用例结束后清理，确保不残留 setTimeout / open handle。
  while (clients.length > 0) clients.pop().close();
});

/**
 * 构造 mock port：postMessage 记录报文，onMessage / onDisconnect 支持多监听。
 */
function createFakePort() {
  const listeners = { onMessage: [], onDisconnect: [] };
  const calls = [];
  const port = {
    postMessage(msg) {
      calls.push(msg);
    },
    onMessage: {
      addListener(cb) { listeners.onMessage.push(cb); },
    },
    onDisconnect: {
      addListener(cb) { listeners.onDisconnect.push(cb); },
    },
    disconnect() {
      listeners.onDisconnect.forEach((cb) => cb());
    },
  };
  return {
    port,
    calls,
    reply(response) { listeners.onMessage.forEach((cb) => cb(response)); },
    disconnect() { port.disconnect(); },
  };
}

test('reconnectDelay 退避序列与边界钳制', () => {
  assert.deepEqual(RECONNECT_BACKOFF_MS, [1000, 2000, 5000, 10000]);
  assert.equal(reconnectDelay(0), 1000);
  assert.equal(reconnectDelay(1), 2000);
  assert.equal(reconnectDelay(2), 5000);
  assert.equal(reconnectDelay(3), 10000);
  // 超过末位保持末位；负数回到首项
  assert.equal(reconnectDelay(99), 10000);
  assert.equal(reconnectDelay(-3), 1000);
  assert.equal(DEFAULT_TIMEOUT_MS, 8000);
});

test('成功响应按 id 配对并 resolve 对应报文', async () => {
  const fake = createFakePort();
  const client = track(createNativeClient({ connectNative: () => fake.port, timeoutMs: 1_000 }));

  const pending = client.request({ type: 'search', params: { q: 'github' } });
  assert.equal(fake.calls.length, 1);
  const sent = fake.calls[0];
  assert.equal(sent.type, 'search');
  assert.deepEqual(sent.params, { q: 'github' });

  const expected = { id: sent.id, ok: true, entries: [{ id: 'e1', title: 'GitHub' }] };
  fake.reply(expected);

  const resp = await pending;
  assert.deepEqual(resp, expected);
  assert.equal(client.pendingCount, 0);
});

test('响应 id 不匹配时不触碰 pending（错 id 报文被忽略）', async () => {
  const fake = createFakePort();
  const client = track(createNativeClient({ connectNative: () => fake.port, timeoutMs: 1_000 }));

  const pending = client.request({ type: 'unlockStatus' });
  fake.reply({ id: 'other-id', status: 'unlocked' });
  // 用第二次正确响应完成，证明第一条 pending 未被错 id 报文误 resolve
  fake.reply({ id: fake.calls[0].id, unlocked: true });
  const resp = await pending;
  assert.equal(resp.unlocked, true);
  assert.equal(client.pendingCount, 0);
});

test('超时未响应：reject TIMEOUT，定时器已清理', async () => {
  const fake = createFakePort();
  const client = track(createNativeClient({ connectNative: () => fake.port, timeoutMs: 30 }));

  const started = Date.now();
  await assert.rejects(
    () => client.request({ type: 'ping' }),
    (err) => {
      assert.ok(err instanceof NativeClientError);
      assert.equal(err.code, 'TIMEOUT');
      return true;
    },
  );
  assert.ok(Date.now() - started < 500, '超时用例应快速结束');
  assert.equal(client.pendingCount, 0);
});

test('onDisconnect 批量拒绝全部 pending（PORT_DISCONNECTED）', async () => {
  const fake = createFakePort();
  const client = track(createNativeClient({ connectNative: () => fake.port, timeoutMs: 1_000 }));

  const p1 = client.request({ type: 'search', params: { q: 'a' } });
  const p2 = client.request({ type: 'getCredential', params: { entryId: 'e1' } });
  assert.equal(client.pendingCount, 2);

  fake.disconnect();

  await assert.rejects(p1, (err) => err.code === 'PORT_DISCONNECTED');
  await assert.rejects(p2, (err) => err.code === 'PORT_DISCONNECTED');
  assert.equal(client.pendingCount, 0);
});

test('close() 拒绝 pending（CLOSED）并清空计数，重复 close 安全', async () => {
  const fake = createFakePort();
  const client = track(createNativeClient({ connectNative: () => fake.port, timeoutMs: 1_000 }));

  const pending = client.request({ type: 'ping' });
  client.close();
  await assert.rejects(pending, (err) => err.code === 'CLOSED');
  assert.equal(client.pendingCount, 0);
  // 重复 close 不抛异常
  client.close();
  assert.equal(client.pendingCount, 0);
});

test('未注入连接器：request reject NO_CONNECTOR', async () => {
  const client = track(createNativeClient({}));
  await assert.rejects(
    () => client.request({ type: 'ping' }),
    (err) => err instanceof NativeClientError && err.code === 'NO_CONNECTOR',
  );
});

test('connectNative 抛错：新请求 reject UNAVAILABLE（重连中），close 清理重连定时器', async () => {
  const boom = new Error('native host not installed');
  const client = track(
    createNativeClient({ connectNative: () => { throw boom; }, timeoutMs: 1_000 }),
  );
  await assert.rejects(
    () => client.request({ type: 'ping' }),
    (err) => err instanceof NativeClientError && err.code === 'UNAVAILABLE',
  );
  assert.equal(client.pendingCount, 0);
  // close 会清除 scheduleReconnect 挂起的定时器
  client.close();
});
