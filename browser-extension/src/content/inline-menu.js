/**
 * inline-menu.js
 * 内联凭据选择浮层（ES module，供 Node --test 单测与扩展模块复用）。
 *
 * 同步维护说明：content-script.js 内联了同源精简浮层实现，修改此处 DOM 结构、
 * 键盘交互或定位规则时请同步检查 content-script.js。
 *
 * 安全要点：
 *  - attachShadow({ mode: 'closed' })，页面脚本无法从外部访问 shadow 内部，
 *    避免页面 CSS 污染与页面脚本篡改浮层样式；
 *  - 列表条目只渲染 title 与 username，密码 / TOTP 绝不进入 DOM（不用
 *    innerHTML，统一用 textContent）；密码仅存于内存临时变量，填充后擦除；
 *  - 点击外部、Escape 关闭；上下键选择、Enter 填充；定位基于
 *    getBoundingClientRect，避免遮挡输入框。
 */

'use strict';

/** 菜单基础样式（同时注入 shadow root；content.css 提供 light DOM 兜底）。 */
const MENU_STYLE = `
  :host { all: initial; }
  .pv-menu {
    min-width: 220px; max-width: 320px;
    background: #fff; color: #1f2329;
    border: 1px solid #e5e6eb; border-radius: 10px;
    box-shadow: 0 8px 24px rgba(15, 23, 42, 0.18);
    font: 13px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC",
      "Microsoft YaHei", sans-serif;
    overflow: hidden;
  }
  .pv-list { list-style: none; margin: 0; padding: 6px; }
  .pv-item {
    padding: 8px 10px; border-radius: 6px; cursor: pointer;
    display: flex; flex-direction: column; gap: 2px;
  }
  .pv-item.pv-active { background: #f0f4ff; }
  .pv-title { font-weight: 600; }
  .pv-username { color: #646a73; font-size: 12px; }
  .pv-empty { padding: 10px; color: #8f959e; text-align: center; }
`;

/** Toast 样式（shadow 内）。 */
const TOAST_STYLE = `
  :host { all: initial; }
  .pv-toast {
    position: fixed; left: 50%; transform: translateX(-50%);
    bottom: 48px; z-index: 2147483647;
    padding: 8px 14px; border-radius: 8px;
    font: 13px/1.4 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC",
      "Microsoft YaHei", sans-serif;
    color: #fff; background: rgba(31, 35, 41, 0.92);
    box-shadow: 0 4px 16px rgba(15, 23, 42, 0.25);
    max-width: 70vw; text-align: center;
  }
  .pv-toast.pv-warn { background: rgba(180, 100, 20, 0.95); }
  .pv-toast.pv-error { background: rgba(180, 40, 40, 0.95); }
`;

/**
 * 按关键词过滤条目（纯函数）。query 为空时原样返回。
 * 条目字段：{ entryId, title, username }——不含密码。
 */
export function filterEntries(entries, query) {
  if (!Array.isArray(entries)) return [];
  const q = (query || '').trim().toLowerCase();
  if (!q) return entries.slice();
  return entries.filter((e) => {
    const hay = `${e.title || ''} ${e.username || ''}`.toLowerCase();
    return hay.includes(q);
  });
}

/** 计算下一个选中下标（循环）。纯函数。 */
export function nextIndex(current, length, delta) {
  if (length <= 0) return -1;
  let n = (current + delta) % length;
  if (n < 0) n += length;
  return n;
}

/**
 * 创建浮层。
 * @param {Document} doc
 * @param {object} handlers { onSelect(entry), onClose() }
 * @returns {object} menu state
 */
export function createMenu(doc, handlers) {
  const d = doc || (typeof document !== 'undefined' ? document : null);
  if (!d) throw new Error('createMenu: document unavailable');

  const host = d.createElement('div');
  host.className = 'pv-inline-menu-host';
  const shadow = host.attachShadow({ mode: 'closed' });

  const style = d.createElement('style');
  style.textContent = MENU_STYLE;
  const list = d.createElement('ul');
  list.className = 'pv-list';
  shadow.append(style, list);

  const state = {
    host,
    shadow,
    list,
    entries: [],
    selected: 0,
    open: false,
    handlers: handlers || {},
    _onKeyDown: null,
    _onDocDown: null,
  };

  attachDocumentHandlers(state);
  return state;
}

/** 绑定文档级键盘 / 点击外部关闭监听。 */
function attachDocumentHandlers(state) {
  const doc = state.host.ownerDocument;

  state._onKeyDown = (e) => {
    if (!state.open) return;
    if (e.key === 'ArrowDown') {
      state.selected = nextIndex(state.selected, state.entries.length, 1);
      renderSelection(state);
      e.preventDefault();
      e.stopPropagation();
    } else if (e.key === 'ArrowUp') {
      state.selected = nextIndex(state.selected, state.entries.length, -1);
      renderSelection(state);
      e.preventDefault();
      e.stopPropagation();
    } else if (e.key === 'Enter') {
      const entry = state.entries[state.selected];
      if (entry) {
        if (state.handlers.onSelect) state.handlers.onSelect(entry);
      }
      e.preventDefault();
      e.stopPropagation();
    } else if (e.key === 'Escape') {
      closeMenu(state);
      e.preventDefault();
      e.stopPropagation();
    }
  };

  state._onDocDown = (e) => {
    if (!state.open) return;
    if (state.host.contains(e.target)) return;
    closeMenu(state);
  };

  doc.addEventListener('keydown', state._onKeyDown, true);
  doc.addEventListener('mousedown', state._onDocDown, true);
}

/** 渲染条目列表（textContent 写入，杜绝密码 / HTML 注入）。 */
export function renderEntries(state, entries) {
  state.entries = entries.slice();
  state.selected = state.entries.length > 0 ? 0 : -1;
  state.list.textContent = '';

  if (state.entries.length === 0) {
    const empty = state.host.ownerDocument.createElement('li');
    empty.className = 'pv-empty';
    empty.textContent = '没有匹配的条目';
    state.list.appendChild(empty);
    return;
  }

  state.entries.forEach((entry, i) => {
    const li = state.host.ownerDocument.createElement('li');
    li.className = 'pv-item';
    if (i === state.selected) li.classList.add('pv-active');

    const title = state.host.ownerDocument.createElement('div');
    title.className = 'pv-title';
    title.textContent = entry.title || entry.username || '未命名条目';

    const user = state.host.ownerDocument.createElement('div');
    user.className = 'pv-username';
    user.textContent = entry.username || '';

    li.append(title, user);
    li.addEventListener('mousedown', (ev) => ev.preventDefault());
    li.addEventListener('click', () => {
      if (state.handlers.onSelect) state.handlers.onSelect(entry);
    });
    state.list.appendChild(li);
  });
}

/** 更新高亮选中项。 */
function renderSelection(state) {
  const items = state.list.querySelectorAll('.pv-item');
  items.forEach((li, i) => li.classList.toggle('pv-active', i === state.selected));
}

/**
 * 基于锚点矩形定位浮层：默认显示在输入框下方；下方空间不足时翻转到上方；
 * 右侧溢出时向左收回。
 * @param {DOMRect} anchorRect
 */
export function positionMenu(state, anchorRect) {
  if (!anchorRect) return;
  const gap = 6;
  const menuW = Math.min(anchorRect.width || 220, 320);
  const host = state.host;
  host.style.position = 'fixed';
  host.style.zIndex = '2147483647';
  host.style.width = `${menuW}px`;

  const viewportH = state.host.ownerDocument.documentElement.clientHeight || window.innerHeight;
  const viewportW = state.host.ownerDocument.documentElement.clientWidth || window.innerWidth;

  // 先放到文档里量高度
  if (!host.parentNode) state.host.ownerDocument.body.appendChild(host);
  const menuH = host.offsetHeight || 80;

  let top = anchorRect.bottom + gap;
  if (top + menuH > viewportH && anchorRect.top - menuH - gap > 0) {
    top = anchorRect.top - menuH - gap;
  }
  let left = anchorRect.left;
  if (left + menuW > viewportW) left = Math.max(8, viewportW - menuW - 8);

  host.style.top = `${top}px`;
  host.style.left = `${left}px`;
}

/** 打开浮层并渲染。 */
export function openMenu(state, entries, anchorRect) {
  renderEntries(state, entries);
  positionMenu(state, anchorRect);
  state.open = true;
}

/** 关闭浮层并解绑文档监听（节点保留可复用）。 */
export function closeMenu(state) {
  if (!state) return;
  state.open = false;
  state.entries = [];
  state.selected = -1;
  if (state.host.parentNode) state.host.parentNode.removeChild(state.host);
  const doc = state.host.ownerDocument;
  if (state._onKeyDown) doc.removeEventListener('keydown', state._onKeyDown, true);
  if (state._onDocDown) doc.removeEventListener('mousedown', state._onDocDown, true);
  if (state.handlers.onClose) state.handlers.onClose();
}

/**
 * 显示一条非敏感 toast。level: 'ok' | 'warn' | 'error'。
 * 自动消失，不展示任何密码 / TOTP 内容。
 */
export function showToast(doc, message, level) {
  const d = doc || (typeof document !== 'undefined' ? document : null);
  if (!d) return;
  const host = d.createElement('div');
  const shadow = host.attachShadow({ mode: 'closed' });
  const style = d.createElement('style');
  style.textContent = TOAST_STYLE;
  const box = d.createElement('div');
  box.className = `pv-toast${level ? ` pv-${level}` : ''}`;
  box.textContent = String(message || '');
  shadow.append(style, box);
  d.body.appendChild(host);

  setTimeout(() => {
    if (host.parentNode) host.parentNode.removeChild(host);
  }, 2400);
}
