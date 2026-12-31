/**
 * PineVault 松匣 —— MV3 Service Worker 入口（Chrome / Edge 优先；Firefox 兼容见 manifest.firefox.json）。
 *
 * 职责：
 *  - 接收 content / popup 内部消息并做 Origin 安全校验（origin-policy.js）。
 *  - 经 native-client.js 与本地 Native Host（app.pinevault.bridge）通信。
 *  - 分发右键菜单 / 保存提示兄弟模块（约定导出；模块缺失时降级处理）。
 *  - 未解锁时返回结构化 { ok:false, code:'LOCKED', error:'松匣未解锁...' }。
 *
 * 存储红线：
 *  - 绝不把密码 / 凭据写入 chrome.storage.local；
 *  - storage 只保存非敏感设置（autoSubmit、inlineMenuEnabled 等）。
 *
 * 兄弟模块约定（不在本文件改动范围）：
 *  - ./context-menus.js  导出 registerContextMenus()、handleContextMenuClick(info, tab)
 *      -> boolean | Promise<boolean>，表示是否已处理该菜单点击。
 *  - ./save-prompt.js    导出 async handleSavePromptMessage(message, sender, deps)
 *      -> null 表示非保存消息；deps = { requestNative(payload, senderOrigin), notifyTab(tabId, message) }。
 */

import {
  MSG_IN,
  MSG_OUT,
  NATIVE_MESSAGE_TYPE,
  isLockedNativeResponse,
  buildLockedResponse,
  buildErrorResponse,
  buildOkResponse,
  unwrapNativeResponse,
  webEntryId,
} from './protocol.js';
import {
  getSenderOrigin,
  originsMatch,
  checkCredentialRequest,
  createRateLimiter,
  POLICY_DEFAULTS,
} from './origin-policy.js';
import { getNativeClient } from './native-client.js';

const runtimeId =
  (typeof chrome !== 'undefined' && chrome.runtime && chrome.runtime.id) || null;

/** 每 origin 取密限流（默认 30 次 / 分钟）。 */
const rateLimiter = createRateLimiter({ limit: POLICY_DEFAULTS.limitPerMinute });

/** @type {import('./context-menus.js')|null} */
let contextMenusModule = null;
/** @type {import('./save-prompt.js')|null} */
let savePromptModule = null;

/**
 * 动态加载兄弟模块；缺失或加载失败时降级为内置默认行为，不影响 SW 启动。
 */
async function loadSiblingModules() {
  if (!contextMenusModule) {
    try {
      contextMenusModule = await import('./context-menus.js');
    } catch {
      contextMenusModule = null;
    }
  }
  if (!savePromptModule) {
    try {
      savePromptModule = await import('./save-prompt.js');
    } catch {
      savePromptModule = null;
    }
  }
}
loadSiblingModules();

// ---------- 基础依赖 ----------

/**
 * 经 Native Client 转发一次本地 IPC 请求。
 *
 * 统一在此层解包 Rust 信封（`{ok, body, error}`）：SW 路由、保存提示 deps、
 * 右键菜单降级路径都经此包装，保证四条路读到归一化后的扁平结构。
 * @param {{type?:string, params?:object, auth?:object}} payload
 * @param {string|null} senderOrigin
 * @returns {Promise<object>}
 */
async function requestNative(payload = {}, senderOrigin = null, timeoutMs = 0) {
  const client = getNativeClient();
  const req = {
    type: payload.type,
    origin: senderOrigin,
    params: payload.params ?? payload ?? {},
    auth: payload.auth ?? null,
  };
  if (timeoutMs > 0) req.timeoutMs = timeoutMs;
  const raw = await client.request(req);
  return unwrapNativeResponse(raw);
}

/**
 * 向指定标签页推送内部消息（SW -> content）。
 * @param {number|null|undefined} tabId
 * @param {object} message
 */
async function notifyTab(tabId, message) {
  if (tabId == null) return;
  try {
    await chrome.tabs.sendMessage(tabId, message);
  } catch {
    // content script 尚未注入 / 标签已关闭等：忽略。
  }
}

/**
 * 读取非敏感设置（只允许 autoSubmit、inlineMenuEnabled 等开关，不存凭据）。
 * @returns {Promise<{autoSubmit:boolean, inlineMenuEnabled:boolean}>}
 */
async function getSettings() {
  const defaults = { autoSubmit: false, inlineMenuEnabled: true };
  try {
    const got = await chrome.storage.local.get(defaults);
    return { ...defaults, ...got };
  } catch {
    return defaults;
  }
}

// ---------- 消息处理 ----------

/**
 * PV_SEARCH：按 url + query 搜索条目。
 * @param {object} message
 * @param {object} sender
 */
async function handleSearch(message, sender) {
  const ext = validateSender(sender);
  if (!ext.ok) return ext;

  const senderOrigin = getSenderOrigin(sender);
  const senderUrl = sender && typeof sender.url === 'string' ? sender.url : '';
  // 扩展自身页面（popup）的 sender.url 是 chrome-extension://...，查询当前站/全库不做网页同源比对；
  // 网页内联菜单的 sender.url 是网页地址，仍严格校验 origin 一致。
  if (!senderUrl.startsWith(`chrome-extension://${runtimeId}/`)) {
    const match = originsMatch(senderOrigin, message.payload && message.payload.url);
    if (!match.ok) return buildErrorResponse(match.code, 'Origin 不一致');
  }

  const resp = await requestNative(
    {
      type: NATIVE_MESSAGE_TYPE.SEARCH,
      params: Object.assign(
        {
          url: message.payload && message.payload.url,
          query: message.payload && message.payload.query,
        },
        message.payload && message.payload.all ? { all: true } : {},
        message.payload && message.payload.limit ? { limit: message.payload.limit } : {},
      ),
    },
    senderOrigin,
  );
  if (isLockedNativeResponse(resp)) return buildLockedResponse();
  if (resp && resp.ok === false) {
    return buildErrorResponse(
      resp.code || 'NATIVE_ERROR',
      resp.error || 'Native Host 返回错误',
    );
  }

  const entries = (resp && (resp.entries || (resp.data && resp.data.entries))) || [];
  return buildOkResponse({ entries });
}

/**
 * PV_FILL_REQUEST：content script 取密（完整 Origin 策略 + 限流）。
 * @param {object} message
 * @param {object} sender
 */
async function handleFillRequest(message, sender) {
  const payload = message.payload || {};
  const check = checkCredentialRequest({ sender, payloadUrl: payload.url, runtimeId });
  if (!check.ok) return buildErrorResponse(check.code, 'Origin 策略拒绝取密');

  const limit = rateLimiter.check(check.origin);
  if (!limit.allowed) return buildErrorResponse(limit.code, '取密频率超限，请稍后再试');

  const resp = await requestNative(
    {
      type: NATIVE_MESSAGE_TYPE.GET_CREDENTIAL,
      // 双发兼容：Dart 契约字段 `id` 为主，`entryId` 保留向后兼容旧宿主。
      params: {
        id: payload.entryId,
        entryId: payload.entryId,
        origin: check.origin,
        field: payload.field,
      },
    },
    check.origin,
  );
  if (isLockedNativeResponse(resp)) return buildLockedResponse();
  if (resp && resp.ok === false) {
    return buildErrorResponse(
      resp.code || 'NATIVE_ERROR',
      resp.error || '取密失败',
    );
  }

  const cred = (resp && (resp.credential || resp.data)) || {};
  const credential = {
    username: cred.username ?? '',
    password: cred.password ?? '',
    totp: cred.totp ?? '',
  };

  // 取密成功后把凭据推回发起请求的 content script。
  await notifyTab(sender.tab && sender.tab.id, {
    type: MSG_OUT.FILL_CREDENTIAL,
    payload: credential,
  });
  return buildOkResponse(credential);
}

/**
 * PV_SAVE_PROMPT：保存提示，优先交给 save-prompt 兄弟模块处理；
 * 模块缺失时降级为直接转发 saveCredential 并回写反馈。
 * @param {object} message
 * @param {object} sender
 */
async function handleSavePrompt(message, sender) {
  if (savePromptModule && typeof savePromptModule.handleSavePromptMessage === 'function') {
    const deps = {
      requestNative: (payload, senderOrigin) => requestNative(payload, senderOrigin),
      notifyTab: (tabId, msg) => notifyTab(tabId, msg),
    };
    const result = await savePromptModule.handleSavePromptMessage(message, sender, deps);
    if (result !== null && result !== undefined) return result;
  }

  // 降级：校验 -> 转发 saveCredential -> 反馈。
  const payload = message.payload || {};
  const ext = validateSender(sender);
  if (!ext.ok) return ext;
  const senderOrigin = getSenderOrigin(sender);
  const match = originsMatch(senderOrigin, payload.url);
  if (!match.ok) return buildErrorResponse(match.code, 'Origin 不一致');

  const resp = await requestNative(
    {
      type: NATIVE_MESSAGE_TYPE.SAVE_CREDENTIAL,
      // 与 Dart `IpcCredentialRecord` 对齐：`urls` 数组为主；`url` 单值与 `title`
      // 保留兼容旧宿主；`id` 由扩展侧生成稳定本地归档 id。
      params: {
        id: webEntryId({ url: payload.url, username: payload.username }),
        urls: [payload.url],
        url: payload.url,
        username: payload.username,
        password: payload.password,
        title: payload.title || payload.username || payload.url,
      },
    },
    senderOrigin,
  );
  if (isLockedNativeResponse(resp)) {
    await notifyTab(sender.tab && sender.tab.id, {
      type: MSG_OUT.SAVE_FEEDBACK,
      payload: { ok: false, message: buildLockedResponse().error },
    });
    return buildLockedResponse();
  }

  if (resp && resp.ok === false && resp.code === 'readonly') {
    return { ok: true, data: { accepted: false, reason: 'readonly' } };
  }

  const ok = !!(resp && resp.ok !== false);
  await notifyTab(sender.tab && sender.tab.id, {
    type: MSG_OUT.SAVE_FEEDBACK,
    payload: { ok, message: ok ? '已保存' : (resp && resp.error) || '保存失败' },
  });
  return buildOkResponse({ saved: ok });
}

/**
 * PV_GET_STATUS：查询 Native Host 解锁状态。
 */
async function handleGetStatus() {
  const resp = await requestNative({ type: NATIVE_MESSAGE_TYPE.UNLOCK_STATUS, params: {} }, null);
  if (isLockedNativeResponse(resp)) return buildLockedResponse();
  const unlocked = !!(resp && (resp.unlocked === true || resp.status === 'unlocked'));
  return buildOkResponse({ unlocked });
}

/** PV_UNLOCK：请求 Native Host 解锁（Mac 独立版本地验证；桥接模式走设备验证或唤起主 App）。 */
async function handleUnlock() {
  const resp = await requestNative(
    { type: NATIVE_MESSAGE_TYPE.UNLOCK, params: {} },
    null,
    90000,
  );
  const unlocked = !!(resp && (resp.unlocked === true || resp.status === 'unlocked'));
  if (unlocked) return buildOkResponse({ unlocked: true });
  if (resp && resp.ok !== false && resp.pending === true) {
    return buildOkResponse({ unlocked: false, pending: true });
  }
  return buildErrorResponse(
    (resp && resp.code) || 'UNLOCK_FAILED',
    (resp && resp.error) || '解锁失败或已取消验证',
  );
}

/**
 * PV_FILL_ACTIVE_TAB：popup 要求向当前活动标签页填充凭据。
 * @param {object} message
 */
async function handleFillActiveTab(message) {
  const entryId = message.payload && message.payload.entryId;
  let tab;
  try {
    [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  } catch {
    return buildErrorResponse('NO_TAB', '查询活动标签页失败');
  }
  if (!tab || tab.id == null) return buildErrorResponse('NO_TAB', '没有活动标签页');

  const tabOrigin = urlOriginOf(tab.url);
  const check = checkCredentialRequest({
    sender: { origin: tabOrigin, url: tab.url, frameId: 0 },
    payloadUrl: tab.url,
    runtimeId,
  });
  if (!check.ok) return buildErrorResponse(check.code, 'Origin 策略拒绝取密');

  const limit = rateLimiter.check(check.origin);
  if (!limit.allowed) return buildErrorResponse(limit.code, '取密频率超限，请稍后再试');

  const resp = await requestNative(
    {
      type: NATIVE_MESSAGE_TYPE.GET_CREDENTIAL,
      // 双发兼容：`id` 为主，`entryId` 保留向后兼容旧宿主。
      params: { id: entryId, entryId, origin: check.origin },
    },
    check.origin,
  );
  if (isLockedNativeResponse(resp)) {
    await notifyTab(tab.id, {
      type: MSG_OUT.SAVE_FEEDBACK,
      payload: { ok: false, message: buildLockedResponse().error },
    });
    return buildLockedResponse();
  }
  if (resp && resp.ok === false) {
    const message = (resp && resp.error) || '取密失败';
    await notifyTab(tab.id, {
      type: MSG_OUT.SAVE_FEEDBACK,
      payload: { ok: false, message },
    });
    return buildErrorResponse(resp.code || 'NATIVE_ERROR', message);
  }

  const cred = (resp && (resp.credential || resp.data)) || {};
  await notifyTab(tab.id, {
    type: MSG_OUT.FILL_CREDENTIAL,
    payload: {
      username: cred.username ?? '',
      password: cred.password ?? '',
      totp: cred.totp ?? '',
    },
  });
  return buildOkResponse({ tabId: tab.id });
}

/**
 * 校验发送方身份（sender.id 存在时必须等于 runtimeId）。
 * @param {object} sender
 */
function validateSender(sender) {
  if (!sender || typeof sender !== 'object') return buildErrorResponse('BAD_SENDER', '非法发送方');
  if (sender.id != null && runtimeId != null && sender.id !== runtimeId) {
    return buildErrorResponse('SENDER_ID_MISMATCH', '发送方扩展身份不匹配');
  }
  return { ok: true };
}

/** @param {string|undefined} url */
function urlOriginOf(url) {
  if (typeof url !== 'string' || !url) return null;
  try {
    return new URL(url).origin;
  } catch {
    return null;
  }
}

/**
 * 路由内部消息。
 * @param {object} message
 * @param {object} sender
 */
async function routeMessage(message, sender) {
  if (!message || typeof message !== 'object') {
    return buildErrorResponse('BAD_MESSAGE', '消息格式非法');
  }
  switch (message.type) {
    case MSG_IN.SEARCH:
      return handleSearch(message, sender);
    case MSG_IN.FILL_REQUEST:
      return handleFillRequest(message, sender);
    case MSG_IN.SAVE_PROMPT:
      return handleSavePrompt(message, sender);
    case MSG_IN.GET_STATUS:
      return handleGetStatus();
    case MSG_IN.UNLOCK:
      return handleUnlock();
    case MSG_IN.FILL_ACTIVE_TAB:
      return handleFillActiveTab(message);
    default:
      return buildErrorResponse('UNKNOWN_TYPE', '未知消息类型');
  }
}

// ---------- 事件注册 ----------

/**
 * MV3 Chrome：异步监听器返回 true 保持 sendResponse 通道，稍后回调 sendResponse。
 */
chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  routeMessage(message, sender)
    .then((result) => sendResponse(result))
    .catch((e) => sendResponse(buildErrorResponse('INTERNAL', e && e.message ? e.message : '内部错误')));
  return true;
});

/** 右键菜单点击：优先交给 context-menus 兄弟模块；未处理再走默认行为。 */
chrome.contextMenus.onClicked.addListener((info, tab) => {
  (async () => {
    let handled = false;
    if (contextMenusModule && typeof contextMenusModule.handleContextMenuClick === 'function') {
      try {
        handled = !!(await contextMenusModule.handleContextMenuClick(info, tab));
      } catch {
        handled = false;
      }
    }
    if (!handled) {
      // 默认降级：选中文字时发起一次搜索（结果由 popup / content 侧展示）。
      if (info && info.selectionText) {
        await requestNative({
          type: NATIVE_MESSAGE_TYPE.SEARCH,
          params: { query: info.selectionText },
        }, null);
      }
    }
  })();
});

/** 注册右键菜单：优先兄弟模块实现，缺失时创建默认菜单项。 */
async function registerContextMenus() {
  if (contextMenusModule && typeof contextMenusModule.registerContextMenus === 'function') {
    try {
      await contextMenusModule.registerContextMenus();
      return;
    } catch {
      // 落到默认实现。
    }
  }
  try {
    await chrome.contextMenus.removeAll();
    chrome.contextMenus.create({
      id: 'pinevault-search-selection',
      title: '用松匣搜索“%s”',
      contexts: ['selection'],
    });
  } catch {
    // 菜单注册失败不阻断 SW。
  }
}

chrome.runtime.onInstalled.addListener(() => {
  void registerContextMenus();
  // 启动时读取一次非敏感设置（确保默认值落库）。
  void getSettings();
});

/**
 * 启动桥接探测：拉起 Native Host 与主 App 完成一次握手与解锁状态查询，
 * 让主 App「一键安装浏览器扩展」卡片能自动检测到扩展已上线。
 * 失败（未装 Native Host / 主 App 未启动）静默忽略，不影响扩展其它功能。
 */
function probeBridgeConnection() {
  try {
    if (typeof chrome === 'undefined' || !chrome.runtime || !chrome.runtime.id) return;
    void handleGetStatus().catch(() => {});
  } catch {
    // 忽略探测异常。
  }
}

chrome.runtime.onStartup.addListener(() => {
  void registerContextMenus();
  probeBridgeConnection();
});

// 模块首次求值（含刚加载未打包扩展）后异步探测一次。
// 使用定时器并在 Node 测试环境 unref，避免拖住测试进程或干扰同步断言。
(() => {
  try {
    const timer = setTimeout(probeBridgeConnection, 400);
    if (timer && typeof timer === 'object' && typeof timer.unref === 'function') {
      timer.unref();
    }
  } catch {
    // 忽略。
  }
})();
