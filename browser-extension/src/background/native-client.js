/**
 * PineVault 松匣 —— Native Host 客户端（仅 Service Worker 使用）。
 *
 * 安全约束：
 *  - nativeMessaging 端口只能由 Service Worker 调用 chrome.runtime.connectNative(...)。
 *  - content script / popup 上下文禁止直接 import 本模块或发起 nativeMessaging，
 *    所有凭据请求必须经 SW 转发，避免凭据泄露到不可信页面上下文。
 *
 * 能力：
 *  - 请求 id 匹配响应；默认 8s 超时 reject。
 *  - port.onDisconnect 后清理全部 pending callbacks 并批量 reject。
 *  - 断线重连退避：1s / 2s / 5s / 10s，达到 10s 后回到 1s 循环。
 *  - 连接器 connectNative 可依赖注入，便于 Node 单测（fake port）。
 */

import {
  NATIVE_HOST_NAME,
  buildNativeMessage,
  newRequestId,
} from './protocol.js';

/** 重连退避序列（毫秒）。 */
export const RECONNECT_BACKOFF_MS = Object.freeze([1000, 2000, 5000, 10000]);

/** 默认请求超时（毫秒）。 */
export const DEFAULT_TIMEOUT_MS = 8000;

/**
 * 计算第 attempt 次重连的退避时长。
 * 退避序列：1s / 2s / 5s / 10s；超过末位后保持末位，由调用方在重连成功后重置计数。
 * @param {number} attempt 从 0 开始
 * @returns {number}
 */
export function reconnectDelay(attempt) {
  const idx = Math.min(Math.max(attempt, 0), RECONNECT_BACKOFF_MS.length - 1);
  return RECONNECT_BACKOFF_MS[idx];
}

/** Native 客户端错误。 */
export class NativeClientError extends Error {
  /**
   * @param {string} code 错误码
   * @param {string} message 错误信息
   * @param {object} [extra] 附加字段
   */
  constructor(code, message, extra) {
    super(message);
    this.name = 'NativeClientError';
    this.code = code;
    if (extra) Object.assign(this, extra);
  }
}

/**
 * 创建 Native Client 实例（工厂函数，连接器可注入）。
 *
 * @param {{connectNative:(hostName:string)=>FakePort|NativePort, hostName?:string,
 *          timeoutMs?:number, logger?:(...args:any[])=>void}} options
 * @returns {{request:(req:object)=>Promise<object>, close:()=>void, pendingCount:number}}
 */
export function createNativeClient({
  connectNative,
  hostName = NATIVE_HOST_NAME,
  timeoutMs = DEFAULT_TIMEOUT_MS,
  logger,
} = {}) {
  /**
   * @typedef {object} FakePort
   * @property {object} onMessage  { addListener:(cb:(msg:object)=>void)=>void }
   * @property {object} onDisconnect { addListener:(cb:()=>void)=>void }
   * @property {(msg:object)=>void} postMessage
   * @property {()=>void} [disconnect]
   */

  /** @type {Map<string, {resolve:(v:object)=>void, reject:(e:Error)=>void, timer:ReturnType<typeof setTimeout>}>} */
  const pending = new Map();
  /** @type {FakePort|NativePort|null} */
  let port = null;
  let disconnected = true;
  let reconnectAttempt = 0;
  /** @type {ReturnType<typeof setTimeout>|null} */
  let reconnectTimer = null;
  let closed = false;

  function log(...args) {
    if (typeof logger === 'function') logger(...args);
  }

  /** 断开时批量拒绝全部 pending 请求。 */
  function failPending(code, message) {
    if (pending.size === 0) return;
    const err = new NativeClientError(code, message);
    for (const entry of pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    pending.clear();
  }

  function scheduleReconnect() {
    if (closed || reconnectTimer) return;
    const delay = reconnectDelay(reconnectAttempt);
    reconnectAttempt += 1;
    log('[native] reconnect in', delay, 'ms');
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      ensurePort();
    }, delay);
  }

  function ensurePort() {
    if (closed) return null;
    if (port && !disconnected) return port;
    if (typeof connectNative !== 'function') {
      throw new NativeClientError('NO_CONNECTOR', 'connectNative 未注入');
    }
    try {
      port = connectNative(hostName);
      disconnected = false;
      reconnectAttempt = 0;
      port.onMessage.addListener(onPortMessage);
      port.onDisconnect.addListener(onPortDisconnect);
      return port;
    } catch (e) {
      disconnected = true;
      port = null;
      failPending('CONNECT_FAILED', e && e.message ? e.message : 'native connect failed');
      scheduleReconnect();
      return null;
    }
  }

  /** @param {object} message */
  function onPortMessage(message) {
    if (!message || typeof message !== 'object') return;
    const entry = pending.get(message.id);
    if (!entry) return;
    clearTimeout(entry.timer);
    pending.delete(message.id);
    entry.resolve(message);
  }

  function onPortDisconnect() {
    if (disconnected || closed) return; // 防止 disconnect() 二次触发 / 关闭后重复 reject
    disconnected = true;
    if (port && typeof port.disconnect === 'function') {
      try { port.disconnect(); } catch { /* noop */ }
    }
    port = null;
    failPending('PORT_DISCONNECTED', 'Native host 连接已断开');
    scheduleReconnect();
  }

  /**
   * 发起一次 Native Host 请求。
   * @param {{type:string, origin?:string|null, params?:object|null, auth?:object|null, timeoutMs?:number}} req
   * @returns {Promise<object>}
   */
  function request(req = {}) {
    const id = newRequestId();
    const message = buildNativeMessage({
      id,
      type: req.type,
      origin: req.origin,
      params: req.params,
      auth: req.auth,
    });

    return new Promise((resolve, reject) => {
      let activePort;
      try {
        activePort = ensurePort();
      } catch (e) {
        reject(e instanceof Error ? e : new NativeClientError('UNAVAILABLE', String(e)));
        return;
      }
      if (!activePort) {
        reject(new NativeClientError('UNAVAILABLE', 'Native host 不可用，重连中'));
        return;
      }

      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new NativeClientError('TIMEOUT', `Native host 请求超时 (${req.timeoutMs ?? timeoutMs}ms)`));
      }, req.timeoutMs ?? timeoutMs);

      pending.set(id, { resolve, reject, timer });

      try {
        activePort.postMessage(message);
      } catch (e) {
        clearTimeout(timer);
        pending.delete(id);
        reject(new NativeClientError('POST_FAILED', e && e.message ? e.message : 'postMessage 失败'));
      }
    });
  }

  /** 关闭客户端，停止重连并拒绝全部 pending。 */
  function close() {
    closed = true;
    if (reconnectTimer) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
    }
    if (port && typeof port.disconnect === 'function') {
      try { port.disconnect(); } catch { /* noop */ }
    }
    port = null;
    failPending('CLOSED', 'Native client 已关闭');
  }

  return {
    request,
    close,
    get pendingCount() {
      return pending.size;
    },
  };
}

/**
 * 模块级单例（懒初始化）。
 * 注意：仅 Service Worker 入口可调用；content script / popup 禁止使用。
 * @returns {ReturnType<typeof createNativeClient>}
 */
let singleton = null;
export function getNativeClient() {
  if (singleton) return singleton;
  const connector = (/** @type {string} */ host) => chrome.runtime.connectNative(host);
  singleton = createNativeClient({
    connectNative: connector,
    hostName: NATIVE_HOST_NAME,
    timeoutMs: DEFAULT_TIMEOUT_MS,
  });
  return singleton;
}
