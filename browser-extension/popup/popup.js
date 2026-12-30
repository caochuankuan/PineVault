/**
 * PineVault 松匣 —— popup 逻辑。
 *
 * 约束：
 *  - 不 import background 模块（避免在 popup 上下文重复注册 chrome API 监听）；
 *    所有与 Service Worker 的通信只走 chrome.runtime.sendMessage。
 *  - 消息类型与 src/background/protocol.js 对齐（见下方常量）。
 *  - 不读写凭据明文；只展示条目标题 / 用户名摘要。
 */

// ---- 与 protocol.js 对齐的内部消息类型（content/popup -> SW）----
const MSG_IN = {
  SEARCH: 'PV_SEARCH',
  GET_STATUS: 'PV_GET_STATUS',
  UNLOCK: 'PV_UNLOCK',
  FILL_ACTIVE_TAB: 'PV_FILL_ACTIVE_TAB',
};

// ---- chrome.storage.local 非敏感设置键 ----
const SETTING_INLINE_MENU = 'inlineMenuEnabled';
const SETTING_SAVE_PROMPT = 'savePromptEnabled';

/** @type {{currentTab: chrome.tabs.Tab|null, entries: Array<object>, unlocked: boolean, connected: boolean}} */
const state = {
  currentTab: null,
  entries: [],
  unlocked: false,
  connected: false,
};

let toastTimer = null;

const $ = (id) => document.getElementById(id);

// ---------- 响应解析纯函数（与 DOM / chrome 解耦，可在 Node 单测中复用） ----------

/**
 * 读取 SW 响应中的条目列表。
 * SW 经 buildOkResponse({ entries }) 把字段平铺到顶层；这里顶层优先，
 * 同时兼容嵌套信封 resp.data.entries / resp.data.items。
 * @param {object|null|undefined} resp
 * @returns {Array<object>}
 */
export function readEntries(resp) {
  if (!resp || typeof resp !== 'object') return [];
  const nested = resp.data && typeof resp.data === 'object' ? resp.data : {};
  const list = Array.isArray(resp.entries)
    ? resp.entries
    : (Array.isArray(nested.entries) ? nested.entries : nested.items);
  return Array.isArray(list) ? list : [];
}

/**
 * 读取解锁状态：顶层 resp.unlocked 优先，回退 resp.data.unlocked。
 * @param {object|null|undefined} resp
 * @returns {boolean}
 */
export function readUnlocked(resp) {
  if (!resp || typeof resp !== 'object') return false;
  if (resp.unlocked === true) return true;
  return !!(resp.data && resp.data.unlocked === true);
}

/**
 * 提取错误码：顶层 resp.code 优先，回退 resp.data.code。
 * @param {object|null|undefined} resp
 * @returns {string|null}
 */
export function readCode(resp) {
  if (!resp || typeof resp !== 'object') return null;
  if (resp.code != null) return resp.code;
  return resp.data ? resp.data.code : null;
}

/**
 * 提取错误文案：顶层 resp.error 优先，回退 resp.data.error；兼容字符串与 { message } 对象。
 * @param {object|null|undefined} resp
 * @returns {string|null}
 */
export function readError(resp) {
  if (!resp || typeof resp !== 'object') return null;
  const raw = resp.error != null ? resp.error : (resp.data ? resp.data.error : null);
  if (raw == null) return null;
  if (typeof raw === 'string') return raw;
  if (typeof raw === 'object' && typeof raw.message === 'string') return raw.message;
  return String(raw);
}

// ---------- 消息封装 ----------

/**
 * 向 Service Worker 发送消息并等待响应。
 * @param {object} message
 * @returns {Promise<object>}
 */
function sendMessage(message) {
  return new Promise((resolve) => {
    chrome.runtime.sendMessage(message, (resp) => {
      if (chrome.runtime.lastError) {
        resolve({ ok: false, error: chrome.runtime.lastError.message || '通信失败' });
        return;
      }
      resolve(resp || { ok: false, error: '无响应' });
    });
  });
}

// ---------- 数据加载 ----------

/** 查询当前活动标签页。 */
async function queryCurrentTab() {
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    state.currentTab = tabs && tabs[0] ? tabs[0] : null;
  } catch {
    state.currentTab = null;
  }
}

/** 拉取解锁 / 连接状态。 */
async function loadStatus() {
  const resp = await sendMessage({ type: MSG_IN.GET_STATUS });
  if (resp && resp.ok) {
    state.connected = true;
    state.unlocked = readUnlocked(resp);
  } else if (readCode(resp) === 'LOCKED') {
    state.connected = true;
    state.unlocked = false;
  } else {
    state.connected = false;
    state.unlocked = false;
  }
}

/** 拉取当前站点匹配条目（不含明文）。 */
async function loadEntries() {
  const url = state.currentTab && state.currentTab.url;
  if (!url) {
    state.entries = [];
    return;
  }
  const resp = await sendMessage({
    type: MSG_IN.SEARCH,
    payload: { url, query: '', all: true },
  });
  if (resp && resp.ok) {
    state.entries = readEntries(resp);
  } else {
    state.entries = [];
  }
}

/** 刷新状态与列表。 */
async function refresh() {
  await queryCurrentTab();
  await loadStatus();
  if (state.unlocked) await loadEntries();
  render();
}

// ---------- 渲染 ----------

function render() {
  const badge = $('statusBadge');
  const lockedPanel = $('lockedPanel');
  const listPanel = $('listPanel');

  if (state.connected && state.unlocked) {
    badge.textContent = '已解锁';
    badge.className = 'badge badge-green';
    lockedPanel.classList.add('hidden');
    listPanel.classList.remove('hidden');
    renderEntries();
  } else if (state.connected) {
    badge.textContent = '未解锁';
    badge.className = 'badge badge-amber';
    lockedPanel.classList.remove('hidden');
    listPanel.classList.add('hidden');
  } else {
    badge.textContent = 'Native Host 未连接';
    badge.className = 'badge badge-muted';
    lockedPanel.classList.remove('hidden');
    listPanel.classList.add('hidden');
  }
}

/** 按搜索框关键词过滤并渲染条目。 */
function renderEntries() {
  const query = ($('searchInput').value || '').trim().toLowerCase();
  const list = $('entryList');
  list.innerHTML = '';

  const filtered = state.entries.filter((entry) => {
    if (!query) return true;
    const title = String(entry.title || '').toLowerCase();
    const username = String(entry.username || '').toLowerCase();
    return title.includes(query) || username.includes(query);
  });

  $('emptyHint').classList.toggle('hidden', filtered.length > 0);

  for (const entry of filtered) {
    const li = document.createElement('li');
    li.className = 'entry-item';

    const meta = document.createElement('div');
    meta.className = 'entry-meta';

    const title = document.createElement('div');
    title.className = 'entry-title';
    title.textContent = entry.title || entry.username || '未命名条目';

    const username = document.createElement('div');
    username.className = 'entry-username';
    username.textContent = entry.username || '';

    meta.appendChild(title);
    meta.appendChild(username);

    const fillBtn = document.createElement('button');
    fillBtn.type = 'button';
    fillBtn.className = 'fill-btn';
    fillBtn.textContent = '填充';
    fillBtn.title = '点击填充到当前网页';
    fillBtn.addEventListener('click', () => onFill(entry.id || entry.entryId));

    li.style.cursor = 'pointer';
    li.addEventListener('click', function (ev) {
      if (ev.target !== fillBtn) onFill(entry.id || entry.entryId);
    });
    li.appendChild(meta);
    li.appendChild(fillBtn);
    list.appendChild(li);
  }
}

// ---------- 交互 ----------

/**
 * 请求 SW 向当前活动标签页填充指定条目。
 * @param {string} entryId
 */
async function onFill(entryId) {
  if (!entryId) {
    showToast('条目标识缺失', true);
    return;
  }
  const resp = await sendMessage({
    type: MSG_IN.FILL_ACTIVE_TAB,
    payload: { entryId },
  });
  if (resp && resp.ok) {
    window.close();
  } else {
    showToast(readError(resp) || '填充失败', true);
  }
}

/** 加载设置开关状态。 */
async function loadSettings() {
  try {
    const got = await chrome.storage.local.get({
      [SETTING_INLINE_MENU]: true,
      [SETTING_SAVE_PROMPT]: true,
    });
    $('toggleMenu').checked = got[SETTING_INLINE_MENU] !== false;
    $('toggleSave').checked = got[SETTING_SAVE_PROMPT] !== false;
  } catch {
    // 读取失败时保持默认勾选。
  }
}

/**
 * 持久化开关并提示。
 * @param {string} key
 * @param {boolean} value
 * @param {string} label
 */
async function saveSetting(key, value, label) {
  try {
    await chrome.storage.local.set({ [key]: value });
    showToast(`${label}已${value ? '开启' : '关闭'}`);
  } catch {
    showToast('设置保存失败', true);
  }
}

/**
 * 弹出轻提示。
 * @param {string} message
 * @param {boolean} [isError]
 */
function showToast(message, isError = false) {
  const toast = $('toast');
  toast.textContent = message;
  toast.className = `toast${isError ? ' toast-error' : ''}`;
  if (toastTimer) clearTimeout(toastTimer);
  toastTimer = setTimeout(() => toast.classList.add('hidden'), 1800);
}

// ---------- 事件绑定 ----------

async function pollUntilUnlocked() {
  for (let i = 0; i < 60; i++) {
    await new Promise((r) => setTimeout(r, 1500));
    const resp = await sendMessage({ type: MSG_IN.GET_STATUS });
    if (resp && resp.ok && readUnlocked(resp)) {
      await refresh();
      return;
    }
  }
}

function bindEvents() {
  $('retryBtn').addEventListener('click', () => {
    void refresh();
  });
  $('unlockBtn').addEventListener('click', () => {
    const btn = $('unlockBtn');
    btn.disabled = true;
    btn.textContent = '验证中…';
    sendMessage({ type: MSG_IN.UNLOCK }).then(async (resp) => {
      if (resp && resp.ok && (readUnlocked(resp) || resp.unlocked === true)) {
        await refresh();
      } else if (resp && resp.ok && resp.pending === true) {
        showToast('请在松匣窗口输入主密码完成解锁');
        await pollUntilUnlocked();
      } else {
        showToast((resp && resp.error) || '解锁未完成', true);
      }
    }).finally(() => {
      btn.disabled = false;
      btn.textContent = '解锁';
    });
  });
  $('searchInput').addEventListener('input', renderEntries);
  $('toggleMenu').addEventListener('change', (e) => {
    void saveSetting(SETTING_INLINE_MENU, e.target.checked, '右键菜单');
  });
  $('toggleSave').addEventListener('change', (e) => {
    void saveSetting(SETTING_SAVE_PROMPT, e.target.checked, '保存提示');
  });
}

if (typeof document !== 'undefined') {
  document.addEventListener('DOMContentLoaded', () => {
    bindEvents();
    void (async () => {
      await loadSettings();
      await refresh();
    })();
  });
}
