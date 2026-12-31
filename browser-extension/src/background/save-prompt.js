/**
 * PineVault 松匣 —— 保存凭据提示处理（Service Worker 上下文）。
 *
 * 与 service-worker.js 的约定导出：
 *  - handleSavePromptMessage(message, sender, deps)
 *      非保存消息返回 null；deps = { requestNative(payload, senderOrigin), notifyTab(tabId, message) }。
 *  - shouldPromptSave(existingMeta, candidate)：纯函数，供测试 / 策略复用。
 *
 * 安全约束：
 *  - 校验 sender.origin 与 payload.url 同源；用户名 / 密码非空且长度受限。
 *  - 60 秒防抖（去重 key 为 origin + 用户名的 FNV-1a 哈希，不含明文），避免连点重复提示。
 *  - 不记录用户名 / 密码 / TOTP 等明文日志；反馈消息只带非敏感文案。
 */

import {
  MSG_IN,
  MSG_OUT,
  NATIVE_MESSAGE_TYPE,
  isLockedNativeResponse,
  webEntryId,
} from './protocol.js';
import { getSenderOrigin, originsMatch, urlOrigin } from './origin-policy.js';

/** 密码长度上限（字符数）。 */
export const PASSWORD_MAX_LEN = 1024;
/** 用户名长度上限（字符数）。 */
export const USERNAME_MAX_LEN = 256;
/** 同一条目防抖窗口（毫秒）：60 秒。 */
export const DEBOUNCE_WINDOW_MS = 60_000;
/** 防抖缓存条目上限，超出后整体清理过期项。 */
const DEBOUNCE_CACHE_LIMIT = 200;

/** 保存提示开关存储键（chrome.storage.local，非敏感设置）。 */
const SETTING_SAVE_PROMPT = 'savePromptEnabled';

/** 防抖时间戳记账：dedupeKey -> 上次处理时间（epoch ms）。 */
const _lastPromptAt = new Map();

/**
 * FNV-1a 32-bit 哈希，输出小写 hex。仅用于去重 key，不参与安全校验。
 * @param {string} text
 * @returns {string}
 */
function dedupeKey(text) {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i += 1) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return (h >>> 0).toString(16);
}

/**
 * 纯函数：判断是否应就候选凭据向用户提示保存。
 *
 * @param {object|null|undefined} existingMeta 库中已有条目元数据，可为 null
 * @param {{urls?:string[], username?:string, password?:string}} [existingMeta.urls]
 * @param {{url:string, username:string, password?:string}} candidate 候选凭据
 * @returns {boolean} true 表示需要提示保存
 */
export function shouldPromptSave(existingMeta, candidate) {
  if (!candidate || typeof candidate.url !== 'string') return false;
  if (typeof candidate.username !== 'string') return false;
  const candidateOrigin = urlOrigin(candidate.url);
  if (!candidateOrigin) return false;

  if (!existingMeta || typeof existingMeta !== 'object') return true;

  const existingUrls = Array.isArray(existingMeta.urls) ? existingMeta.urls : [];
  const sameOrigin = existingUrls.some((u) => urlOrigin(u) === candidateOrigin);
  if (!sameOrigin) return true;
  if ((existingMeta.username ?? '') !== candidate.username) return true;
  if (
    typeof existingMeta.password === 'string' &&
    existingMeta.password !== candidate.password
  ) {
    return true;
  }
  return false;
}

/**
 * 处理保存提示消息。
 *
 * @param {object} message 内部消息，形如 { type, payload: { url, username, password } }
 * @param {object} sender chrome.runtime.MessageSender
 * @param {{requestNative:(payload:object, senderOrigin:string|null)=>Promise<object>,
 *          notifyTab:(tabId:number|null|undefined, message:object)=>Promise<void>}} [deps]
 * @returns {Promise<null|{ok:boolean, code?:string, error?:string, data?:object}>}
 *          非保存消息返回 null；其余返回结构化结果。
 */
export async function handleSavePromptMessage(message, sender, deps) {
  if (!message || message.type !== MSG_IN.SAVE_PROMPT) return null;

  const payload = (message && message.payload) || {};
  const { url, username, password } = payload;

  // 1. 同源校验：sender.origin 必须与 payload.url 同源。
  const senderOrigin = getSenderOrigin(sender);
  const match = originsMatch(senderOrigin, url);
  if (!match.ok) {
    return { ok: false, code: match.code, error: 'Origin 不一致，已忽略' };
  }

  // 2. 字段与长度校验（非敏感反馈，不含输入值本身）。
  if (
    typeof username !== 'string' ||
    !username.trim() ||
    username.length > USERNAME_MAX_LEN
  ) {
    await notifySafe(deps, sender, { ok: false, message: '用户名无效或过长' });
    return { ok: false, code: 'BAD_REQUEST', error: '用户名无效或过长' };
  }
  if (
    typeof password !== 'string' ||
    !password ||
    password.length > PASSWORD_MAX_LEN
  ) {
    await notifySafe(deps, sender, { ok: false, message: '密码无效或过长' });
    return { ok: false, code: 'BAD_REQUEST', error: '密码无效或过长' };
  }

  // 3. 保存提示开关（默认开启；读取失败按开启处理）。
  let savePromptEnabled = true;
  try {
    const got = await chrome.storage.local.get({ [SETTING_SAVE_PROMPT]: true });
    savePromptEnabled = got[SETTING_SAVE_PROMPT] !== false;
  } catch {
    // 存储不可用时不阻断保存流程。
  }
  if (!savePromptEnabled) {
    return { ok: true, data: { accepted: false, reason: 'disabled' } };
  }

  // 4. 60 秒防抖：同一 origin + 用户名窗口内只请求一次 Native Host。
  const candidateOrigin = urlOrigin(url);
  const key = dedupeKey(`${candidateOrigin}\n${username.trim()}`);
  const now = Date.now();
  const last = _lastPromptAt.get(key) ?? 0;
  if (now - last < DEBOUNCE_WINDOW_MS) {
    return { ok: true, data: { accepted: true, debounced: true } };
  }
  _lastPromptAt.set(key, now);
  if (_lastPromptAt.size > DEBOUNCE_CACHE_LIMIT) pruneDebounce(now);

  const requestNative =
    deps && typeof deps.requestNative === 'function' ? deps.requestNative : null;

  if (!requestNative) {
    await notifySafe(deps, sender, { ok: false, message: 'Native Host 未连接' });
    return { ok: false, code: 'UNAVAILABLE', error: 'Native Host 未连接' };
  }

  // 5. 转发保存请求（type 与 protocol.js 对齐：saveCredential）。
  // 与 Dart `IpcCredentialRecord` 对齐：`urls` 数组为主；`url` 单值与 `title`
  // 保留兼容旧宿主；`id` 由扩展侧生成稳定本地归档 id（与 service-worker 降级路径一致）。
  const usernameValue = username.trim();
  let resp;
  try {
    resp = await requestNative(
      {
        type: NATIVE_MESSAGE_TYPE.SAVE_CREDENTIAL,
        params: {
          id: webEntryId({ url, username: usernameValue }),
          urls: [url],
          url,
          username: usernameValue,
          password,
          title: candidateOrigin,
        },
      },
      candidateOrigin,
    );
  } catch {
    await notifySafe(deps, sender, { ok: false, message: '保存失败，请稍后重试' });
    return { ok: false, code: 'INTERNAL', error: '保存失败' };
  }

  if (isLockedNativeResponse(resp)) {
    await notifySafe(deps, sender, {
      ok: false,
      message: '松匣未解锁，请点工具栏松匣图标解锁',
    });
    return { ok: false, code: 'LOCKED', error: '松匣未解锁' };
  }

  if (resp && resp.ok === false && resp.code === 'readonly') {
    return { ok: true, data: { accepted: false, reason: 'readonly' } };
  }

  const ok = !!(resp && resp.ok !== false);
  await notifySafe(deps, sender, {
    ok,
    message: ok ? '已保存到松匣' : (resp && resp.error) || '保存失败',
  });

  if (ok) return { ok: true, data: { accepted: true } };
  return {
    ok: false,
    code: (resp && resp.code) || 'SAVE_FAILED',
    error: (resp && resp.error) || '保存失败',
  };
}

/**
 * 清理超过防抖窗口的记账项。
 * @param {number} now
 */
function pruneDebounce(now) {
  for (const [k, ts] of _lastPromptAt) {
    if (now - ts >= DEBOUNCE_WINDOW_MS) _lastPromptAt.delete(k);
  }
}

/**
 * 安全通知页面：deps 不可用时静默跳过，不抛异常。
 * @param {object|undefined} deps
 * @param {object} sender
 * @param {{ok:boolean, message:string}} feedback
 */
async function notifySafe(deps, sender, feedback) {
  const notifyTab = deps && typeof deps.notifyTab === 'function' ? deps.notifyTab : null;
  if (!notifyTab) return;
  const tabId = sender && sender.tab ? sender.tab.id : null;
  try {
    await notifyTab(tabId, { type: MSG_OUT.SAVE_FEEDBACK, payload: feedback });
  } catch {
    // 页面不可达时忽略。
  }
}
