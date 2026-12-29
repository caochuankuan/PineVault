/**
 * PineVault 松匣 —— 协议约定常量与纯函数。
 *
 * 本模块不依赖 chrome API，可直接在 Node 下单测。
 *
 * 内部消息方向：
 *   content / popup  -> Service Worker:
 *     PV_SEARCH             { payload: { url, query } }
 *     PV_FILL_REQUEST       { payload: { entryId, origin, field? } }
 *     PV_SAVE_PROMPT        { payload: { url, username, password } }
 *     PV_GET_STATUS
 *     PV_FILL_ACTIVE_TAB    { payload: { entryId } }
 *
 *   Service Worker -> content:
 *     PV_FILL_CREDENTIAL    { payload: { username, password, totp } }
 *     PV_SAVE_FEEDBACK      { payload: { ok, message } }
 *
 *   SW <-> Native Host（JSON，经 nativeMessaging）:
 *     { id: uuid, type: 'search|getCredential|unlockStatus|saveCredential|ping',
 *       origin: 'https://...', params: { ... }, auth: { ... } }
 */

/** Native Host 固定名称（nativeMessaging 通信端口名）。 */
export const NATIVE_HOST_NAME = 'app.pinevault.bridge';

/** Native Host 请求类型。 */
export const NATIVE_MESSAGE_TYPE = Object.freeze({
  SEARCH: 'search',
  GET_CREDENTIAL: 'getCredential',
  UNLOCK_STATUS: 'unlockStatus',
  UNLOCK: 'unlock',
  SAVE_CREDENTIAL: 'saveCredential',
  PING: 'ping',
});

/** 扩展内部消息：content / popup -> SW。 */
export const MSG_IN = Object.freeze({
  SEARCH: 'PV_SEARCH',
  FILL_REQUEST: 'PV_FILL_REQUEST',
  SAVE_PROMPT: 'PV_SAVE_PROMPT',
  GET_STATUS: 'PV_GET_STATUS',
  UNLOCK: 'PV_UNLOCK',
  FILL_ACTIVE_TAB: 'PV_FILL_ACTIVE_TAB',
});

/** 扩展内部消息：SW -> content。 */
export const MSG_OUT = Object.freeze({
  FILL_CREDENTIAL: 'PV_FILL_CREDENTIAL',
  SAVE_FEEDBACK: 'PV_SAVE_FEEDBACK',
});

/** 未解锁错误码。 */
export const LOCKED_CODE = 'LOCKED';

/** 未解锁提示文案（与主 App 解锁状态对齐）。 */
export const LOCKED_MESSAGE = '松匣未解锁，请点浏览器工具栏的松匣图标解锁';

/**
 * 生成请求 id。优先使用 crypto.randomUUID，测试环境兜底为时间戳 + 随机串。
 * @returns {string}
 */
export function newRequestId() {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `req-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
}

/**
 * 封装发往 Native Host 的请求报文。
 * @param {{id?:string, type:string, origin?:string|null, params?:object|null, auth?:object|null}} fields
 * @returns {object}
 */
export function buildNativeMessage({ id, type, origin, params, auth } = {}) {
  return {
    id: id ?? newRequestId(),
    type,
    origin: origin ?? null,
    params: params ?? {},
    auth: auth ?? null,
  };
}

/**
 * 判断 Native 响应是否与请求 id 匹配。
 * @param {object|null|undefined} response
 * @param {string} id
 * @returns {boolean}
 */
export function matchNativeResponse(response, id) {
  return !!response && typeof response === 'object' && response.id === id;
}

/**
 * 判断 Native Host 返回的是否为未解锁 / 未鉴权状态。
 *
 * 兼容写法：
 *  - 顶层 `status` / `code` 字段（历史扩展形态）；
 *  - Rust / Dart 信封的 `error: { code, message }` 对象（code 取小写 `'locked'`，
 *    同时兼容历史大写 `'LOCKED'`）；
 *  - 其它未鉴权码 `unauthenticated` / `locked_out`。
 *
 * 注意：`unauthorized` / `challengeInvalid` 属于会话 / HMAC 失败，
 * 不属于“未解锁”，这里不识别为 locked，交由上层映射为可读错误。
 *
 * @param {object|null|undefined} response
 * @returns {boolean}
 */
export function isLockedNativeResponse(response) {
  if (!response || typeof response !== 'object') return false;
  const err =
    response.error && typeof response.error === 'object' ? response.error : null;
  const rawStatus = response.status ?? response.code ?? (err && err.code);
  if (rawStatus == null) return false;
  const status = String(rawStatus).toLowerCase();
  return (
    status === 'locked' || status === 'unauthenticated' || status === 'locked_out'
  );
}

/**
 * 把 Rust Native Host 回给扩展的响应帧归一化到 SW 消费的扁平结构。
 *
 * 信封基线（与 `lib/domain/services/ipc_protocol.dart` `buildResponse`、
 * Rust `translate_app_response` 对齐）：
 * ```
 * { id, type, ok, body?: { ... }, error?: { code, message }, challenge? }
 * ```
 * Dart 侧 body 真实结构（逐项读自 `local_ipc_service.dart`，不靠猜）：
 *  - `search`         -> `body.items: [{id,title,username,urls,tags,favorite}]`
 *  - `getCredential`  -> `body.item: {id,title,username,password,urls,notes,tags,totpSecret}`
 *  - `saveCredential` -> `body.saved: bool`, `body.id`
 *  - `unlockStatus`   -> `body.unlocked: bool`
 *  - `ping`           -> `body.pong`, `body.serverTime`
 *
 * 归一化规则：
 *  - 非对象 / `ok === false`：原样返回；`error` 对象 `{code,message}` 摊平到顶层
 *    `code` / `error` 文案，便于上层识别错误码与提示。
 *  - `ok === true` 且 `body` 为对象：把 `body` 展开到顶层，并做字段别名映射：
 *      * `body.items` -> `entries`（同时保留 `items`）
 *      * `body.item`  -> `credential`（同时保留 `item`）；`item.totpSecret` 同步
 *        暴露为 `totp`，对齐扩展侧填充字段。
 *  - 已是扁平形态（无 `body` 或 `body` 非对象）：不破坏现有调用，原样返回。
 *
 * @param {object|null|undefined} response
 * @returns {object|null|undefined}
 */
export function unwrapNativeResponse(response) {
  if (!response || typeof response !== 'object') return response;

  const normalized = { ...response };

  // 摊平 error 对象：Rust/Dart 错误帧为 `error: { code, message }`。
  if (normalized.error && typeof normalized.error === 'object') {
    const errCode = normalized.error.code;
    if (errCode != null && normalized.code == null) normalized.code = errCode;
    const errMessage = normalized.error.message;
    if (errMessage != null && typeof normalized.error !== 'string') {
      normalized.error = errMessage;
    }
  }

  if (normalized.ok === false) return normalized;

  const body = normalized.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) return normalized;

  const unwrapped = { ...normalized, ...body };

  // 列表映射：Dart `body.items` -> SW 期望的 `entries`。
  if (Array.isArray(body.items) && unwrapped.entries == null) {
    unwrapped.entries = body.items;
  }

  // 凭据映射：Dart `body.item` -> SW 期望的 `credential`。
  if (body.item && typeof body.item === 'object' && unwrapped.credential == null) {
    const item = { ...body.item };
    if (item.totpSecret != null && item.totp == null) {
      item.totp = item.totpSecret;
    }
    unwrapped.credential = item;
  }

  delete unwrapped.body;
  return unwrapped;
}

/**
 * 为浏览器侧新保存条目生成稳定的本地归档 id（FNV-1a 32-bit hex，不含明文口令）。
 * 同一 url + 用户名重复保存生成同一 id，便于去重；仅作本地归档标识，不参与安全校验。
 * @param {{url?:string, username?:string}} [fields]
 * @returns {string}
 */
export function webEntryId(fields = {}) {
  const url = typeof fields.url === 'string' ? fields.url : '';
  const username = typeof fields.username === 'string' ? fields.username : '';
  let h = 0x811c9dc5;
  const text = `${url}\n${username}`;
  for (let i = 0; i < text.length; i += 1) {
    h ^= text.charCodeAt(i);
    h = Math.imul(h, 0x01000193);
  }
  return `web-${(h >>> 0).toString(16)}`;
}

/**
 * 构造结构化的“未解锁”响应。
 * @returns {{ok:false, code:string, error:string}}
 */
export function buildLockedResponse() {
  return { ok: false, code: LOCKED_CODE, error: LOCKED_MESSAGE };
}

/**
 * 构造错误响应。
 * @param {string} code
 * @param {string} error
 * @param {object} [extra]
 * @returns {object}
 */
export function buildErrorResponse(code, error, extra = {}) {
  return { ok: false, code, error, ...extra };
}

/**
 * 构造成功响应。
 * @param {object} [data]
 * @returns {object}
 */
export function buildOkResponse(data) {
  return { ok: true, ...(data && typeof data === 'object' ? data : { data }) };
}
