/**
 * PineVault 松匣 —— 右键菜单注册与点击处理（Service Worker 上下文）。
 *
 * 与 service-worker.js 的约定导出：
 *  - registerContextMenus(): Promise<void>
 *      onInstalled / onStartup 时由 SW 调用，先 removeAll 再创建，避免重复 id 错误。
 *  - handleContextMenuClick(info, tab): boolean | Promise<boolean>
 *      SW 从 chrome.contextMenus.onClicked 转发；返回 true 表示已处理，false 表示未处理。
 *
 * 安全约束：
 *  - 只识别本扩展创建的菜单 id；其它菜单点击直接返回 false。
 *  - 仅在 https 或本机回环 http 上下文取密，其余情况向页面回非敏感提示。
 *  - 不打印用户名 / 密码 / TOTP 等任何明文日志。
 *  - Native Host 访问走 native-client.js 模块级单例（与 SW 共用同一连接）。
 */

import {
  MSG_OUT,
  NATIVE_MESSAGE_TYPE,
  isLockedNativeResponse,
} from './protocol.js';
import { urlOrigin, isSecureOrigin } from './origin-policy.js';
import { getNativeClient } from './native-client.js';

/** 菜单 id（固定值，SW 降级逻辑与测试均依赖）。 */
export const MENU_IDS = Object.freeze({
  ROOT: 'pinevault-root',
  USERNAME: 'pinevault-fill-username',
  PASSWORD: 'pinevault-fill-password',
  TOTP: 'pinevault-fill-totp',
});

/** 本扩展菜单 id 集合，用于过滤其它扩展 / 内置菜单。 */
const MENU_ID_SET = new Set(Object.values(MENU_IDS));

/** 菜单动作 → 填充字段标识。 */
const ACTION_BY_ID = Object.freeze({
  [MENU_IDS.USERNAME]: 'username',
  [MENU_IDS.PASSWORD]: 'password',
  [MENU_IDS.TOTP]: 'totp',
});

/** 开关设置键名（与 SW getSettings() 使用同一 chrome.storage.local 键）。 */
const SETTING_INLINE_MENU = 'inlineMenuEnabled';

/**
 * 可注入的 Native 请求函数（测试 / 旁路接入用）。
 * 缺省时走 native-client.js 单例。
 * @type {((req:object) => Promise<object>) | null}
 */
let nativeRequester = null;

/**
 * 注入 Native 请求函数（仅测试或特殊接入使用）。
 * @param {(req:object) => Promise<object>} fn
 */
export function bindNativeRequester(fn) {
  nativeRequester = typeof fn === 'function' ? fn : null;
}

/** 默认 Native 请求：经 native-client 单例转发。 */
async function defaultRequestNative(req) {
  const client = getNativeClient();
  return client.request(req);
}

/**
 * 读取内联菜单开关（非敏感设置）。
 * @returns {Promise<boolean>}
 */
async function inlineMenuEnabled() {
  try {
    const got = await chrome.storage.local.get({ [SETTING_INLINE_MENU]: true });
    return got[SETTING_INLINE_MENU] !== false;
  } catch {
    return true;
  }
}

/**
 * 注册右键菜单。先 removeAll 再创建，规避重复 id / 残留菜单问题。
 * @returns {Promise<void>}
 */
export function registerContextMenus() {
  return new Promise((resolve) => {
    if (typeof chrome === 'undefined' || !chrome.contextMenus) return resolve();

    void (async () => {
      if (!(await inlineMenuEnabled())) return resolve();
      try {
        await new Promise((done) => chrome.contextMenus.removeAll(() => done()));
        createMenuItem({
          id: MENU_IDS.ROOT,
          title: '松匣 PineVault',
          contexts: ['editable', 'page'],
        });
        createMenuItem({
          id: MENU_IDS.USERNAME,
          parentId: MENU_IDS.ROOT,
          title: '填入用户名',
          contexts: ['editable'],
        });
        createMenuItem({
          id: MENU_IDS.PASSWORD,
          parentId: MENU_IDS.ROOT,
          title: '填入密码',
          contexts: ['editable'],
        });
        createMenuItem({
          id: MENU_IDS.TOTP,
          parentId: MENU_IDS.ROOT,
          title: '填入一次性验证码',
          contexts: ['editable'],
        });
      } catch {
        // 菜单注册失败不阻断 SW。
      } finally {
        resolve();
      }
    })();
  });
}

/**
 * 创建单个菜单项，吞掉 runtime.lastError / 同步异常。
 * @param {object} props
 */
function createMenuItem(props) {
  try {
    chrome.contextMenus.create(props, () => void chrome.runtime.lastError);
  } catch {
    // 忽略重复创建等错误。
  }
}

/**
 * 处理右键菜单点击。
 * @param {object} info chrome.contextMenus.OnClickData
 * @param {object} tab 目标标签页
 * @returns {Promise<boolean>} 是否已处理
 */
export async function handleContextMenuClick(info, tab) {
  try {
    if (!info || !MENU_ID_SET.has(info.menuItemId)) return false;
    if (!tab || tab.id == null) return false;

    const action = ACTION_BY_ID[info.menuItemId] ?? null;

    const origin = urlOrigin(tab.url);
    if (!origin) {
      await pushNotice(tab.id, '无法识别当前页面地址');
      return false;
    }

    const secure = isSecureOrigin(origin);
    if (!secure.ok) {
      await pushNotice(
        tab.id,
        secure.code === 'INSECURE_HTTP'
          ? '仅允许在 https 或本机回环地址上填充'
          : '当前页面协议不支持填充',
      );
      return false;
    }

    const requester = nativeRequester ?? defaultRequestNative;
    let searchResp;
    try {
      searchResp = await requester({
        type: NATIVE_MESSAGE_TYPE.SEARCH,
        origin,
        params: { url: tab.url, query: hostOf(origin), limit: 10 },
      });
    } catch {
      await pushNotice(tab.id, 'Native Host 未连接或请求失败');
      return false;
    }

    if (isLockedNativeResponse(searchResp)) {
      await pushNotice(tab.id, '松匣未解锁，请点工具栏松匣图标解锁');
      return false;
    }

    const entries = extractEntries(searchResp);
    const match = pickMatch(entries, hostOf(origin));
    if (!match) {
      await pushNotice(tab.id, '未找到当前站点的匹配凭据');
      return false;
    }

    let credential = match;
    if (!match.password) {
      let detail;
      try {
        detail = await requester({
          type: NATIVE_MESSAGE_TYPE.GET_CREDENTIAL,
          origin,
          params: { entryId: match.id, origin, field: action },
        });
      } catch {
        await pushNotice(tab.id, '取密失败，请稍后重试');
        return false;
      }
      const detailCred = extractCredential(detail);
      if (detailCred) credential = detailCred;
    }

    const payload = {
      field: action,
      username: credential.username ?? '',
      password: credential.password ?? '',
      totp: credential.totp ?? '',
    };
    await pushFill(tab.id, payload);
    return true;
  } catch {
    // 未捕获异常不外溢：SW 监听器已兜底，这里再保证返回 false。
    return false;
  }
}

/**
 * 从 search 响应中提取条目列表，兼容多种响应封装。
 * @param {object|null|undefined} resp
 * @returns {Array<object>}
 */
function extractEntries(resp) {
  if (!resp || typeof resp !== 'object') return [];
  const data = resp.data && typeof resp.data === 'object' ? resp.data : resp;
  const body = resp.body && typeof resp.body === 'object' ? resp.body : data;
  const raw =
    Array.isArray(resp.entries) ? resp.entries
      : Array.isArray(data.entries) ? data.entries
        : Array.isArray(body.items) ? body.items
          : Array.isArray(resp.items) ? resp.items
            : [];
  return raw.filter((x) => x && typeof x === 'object');
}

/**
 * 从 getCredential 响应中提取整条凭据。
 * @param {object|null|undefined} resp
 * @returns {object|null}
 */
function extractCredential(resp) {
  if (!resp || typeof resp !== 'object') return null;
  if (resp.credential && typeof resp.credential === 'object') return resp.credential;
  if (resp.data && typeof resp.data === 'object') return resp.data;
  if (resp.body && typeof resp.body === 'object' && resp.body.item) return resp.body.item;
  if (resp.item && typeof resp.item === 'object') return resp.item;
  return null;
}

/**
 * 在候选条目中挑选与当前主机匹配的条目。
 * @param {Array<object>} entries
 * @param {string} host
 * @returns {object|null}
 */
function pickMatch(entries, host) {
  if (entries.length === 0) return null;
  const matched = entries.find((e) => entryHostMatches(e, host));
  return matched ?? entries[0];
}

/**
 * 条目保存的 URL 列表是否命中当前主机（精确 / 子域，防后缀混淆）。
 * @param {object} entry
 * @param {string} host
 * @returns {boolean}
 */
function entryHostMatches(entry, host) {
  const urls = Array.isArray(entry.urls) ? entry.urls : [];
  return urls.some((u) => {
    const recorded = hostOf(u);
    return recorded && (recorded === host || host.endsWith(`.${recorded}`));
  });
}

/**
 * 提取 URL / origin 的主机名。
 * @param {string|null|undefined} raw
 * @returns {string}
 */
function hostOf(raw) {
  if (typeof raw !== 'string' || !raw) return '';
  try {
    return new URL(raw).hostname;
  } catch {
    return '';
  }
}

/**
 * 向页面推送填充消息。
 * @param {number} tabId
 * @param {object} payload
 */
async function pushFill(tabId, payload) {
  await safeSend(tabId, { type: MSG_OUT.FILL_CREDENTIAL, payload });
}

/**
 * 向页面推送非敏感提示（复用 SAVE_FEEDBACK 通道作为页面 toast）。
 * @param {number} tabId
 * @param {string} message
 */
async function pushNotice(tabId, message) {
  await safeSend(tabId, {
    type: MSG_OUT.SAVE_FEEDBACK,
    payload: { ok: false, message },
  });
}

/**
 * 发送标签页消息，吞掉 content script 未注入 / 标签已关闭等错误。
 * @param {number} tabId
 * @param {object} message
 */
async function safeSend(tabId, message) {
  if (tabId == null) return;
  try {
    await chrome.tabs.sendMessage(tabId, message);
  } catch {
    // 忽略：页面不可达时不重试。
  }
}
