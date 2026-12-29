/**
 * mini-dom.mjs — 轻量 DOM / Event / MutationObserver / ShadowRoot 行为模拟沙盒。
 *
 * 仅用于 Node 22 下的行为级模拟测试，不引入任何 npm 外部依赖。实现粒度只覆盖
 * browser-extension 内容脚本（filler.js / form-detector.js / inline-menu.js）
 * 实际用到的 DOM API：
 *  - 事件：addEventListener / removeEventListener / dispatchEvent，含冒泡与
 *    capture 阶段；Event / InputEvent 构造器（bubbles / composed / data / inputType）；
 *  - 元素：属性读写、classList、append/appendChild/removeChild、contains、closest、
 *    querySelector / querySelectorAll（tag / [attr="v"] / .class / 逗号 / 后代组合）；
 *  - 原型 value 访问器：HTMLInputElement / HTMLTextAreaElement 原型上挂 value
 *    accessor，setter 计数，便于验证填充路径走的是原型原生 setter（React 受控
 *    组件兼容路径）；
 *  - Shadow DOM：attachShadow({ mode })，closed 模式下 host.shadowRoot 为 null；
 *  - MutationObserver：observe / disconnect / 手动 notify(records)；
 *  - Document / Window：defaultView、getComputedStyle、innerHeight/Width、location。
 *
 * 注意：本沙盒不是完整 DOM 标准实现，未实现的 API（如 innerHTML、getBoundingClientRect
 * 浮点布局、CSS 选择器优先级）不要在测试中依赖。
 */

'use strict';

// ---------------------------------------------------------------------------
// 事件
// ---------------------------------------------------------------------------

export class Event {
  constructor(type, opts = {}) {
    this.type = type;
    this.bubbles = !!opts.bubbles;
    this.composed = !!opts.composed;
    this.target = null;
    this.currentTarget = null;
    this.defaultPrevented = false;
    this.propagationStopped = false;
    this.immediatePropagationStopped = false;
  }

  preventDefault() { this.defaultPrevented = true; }
  stopPropagation() { this.propagationStopped = true; }
  stopImmediatePropagation() {
    this.propagationStopped = true;
    this.immediatePropagationStopped = true;
  }
}

export class InputEvent extends Event {
  constructor(type, opts = {}) {
    super(type, opts);
    this.data = opts.data ?? null;
    this.inputType = opts.inputType || '';
  }
}

// ---------------------------------------------------------------------------
// value 内部槽位（弱引用，避免持有元素后影响回收）
// ---------------------------------------------------------------------------

const valueSlot = new WeakMap();

function readValue(el) {
  const v = valueSlot.get(el);
  return v == null ? '' : String(v);
}

function writeValue(el, v) {
  valueSlot.set(el, v == null ? '' : String(v));
}

// ---------------------------------------------------------------------------
// 选择器匹配（最小实现）
// ---------------------------------------------------------------------------

/** 解析单个复合选择器：tag / [attr="v"] / .class，可组合。 */
function parseCompound(sel) {
  const m = /^([a-zA-Z0-9-]*)((?:\[[^\]]+\])*)(.*)$/.exec(sel);
  if (!m) return null;
  const [, tag, attrPart, classPart] = m;
  const attrs = [];
  const attrRe = /\[([^\]=~|]+)(?:="([^"]*)")?\]/g;
  let am;
  while ((am = attrRe.exec(attrPart)) !== null) attrs.push([am[1], am[2]]);
  const classes = classPart ? classPart.split('.').filter(Boolean) : [];
  return { tag: tag ? tag.toLowerCase() : '', attrs, classes };
}

function matchCompound(el, comp) {
  if (!comp) return false;
  if (comp.tag && el.tagName.toLowerCase() !== comp.tag) return false;
  for (const [name, val] of comp.attrs) {
    if (val == null) {
      if (!el.hasAttribute(name)) return false;
    } else if (el.getAttribute(name) !== val) return false;
  }
  for (const cls of comp.classes) {
    if (!el.classList.contains(cls)) return false;
  }
  return true;
}

/** 判定元素是否匹配选择器（支持逗号分组、后代组合器）。 */
export function matchesSelector(el, selector) {
  if (!el || typeof el.tagName !== 'string') return false;
  const groups = selector.split(',').map((s) => s.trim()).filter(Boolean);
  return groups.some((group) => {
    const parts = group.split(/\s+/).filter(Boolean);
    if (parts.length === 0) return false;
    const comps = parts.map(parseCompound);
    if (comps.some((c) => c === null)) return false;
    // 末级匹配当前元素，其余逐级向上匹配祖先
    if (!matchCompound(el, comps[comps.length - 1])) return false;
    let ancestor = el.parentNode;
    for (let i = comps.length - 2; i >= 0; i--) {
      while (ancestor && !matchCompound(ancestor, comps[i])) ancestor = ancestor.parentNode;
      if (!ancestor) return false;
      ancestor = ancestor.parentNode;
    }
    return true;
  });
}

// ---------------------------------------------------------------------------
// ShadowRoot
// ---------------------------------------------------------------------------

export class ShadowRoot {
  constructor(host, mode) {
    this.host = host;
    this.mode = mode;
    this.children = [];
    this.ownerDocument = host.ownerDocument;
  }

  append(...nodes) {
    for (const n of nodes) this.children.push(n);
  }

  contains(node) {
    let cur = node;
    while (cur) {
      if (this.children.includes(cur)) return true;
      cur = cur.parentNode;
    }
    return false;
  }
}

// ---------------------------------------------------------------------------
// ClassList（DOM classList 语义：contains / add / remove / toggle）
// ---------------------------------------------------------------------------

class ClassList {
  constructor() { this._set = new Set(); }
  add(...tokens) { for (const t of tokens) this._set.add(t); }
  remove(...tokens) { for (const t of tokens) this._set.delete(t); }
  toggle(token, force) {
    if (force === undefined) force = !this._set.has(token);
    if (force) this._set.add(token); else this._set.delete(token);
  }
  contains(token) { return this._set.has(token); }
  get size() { return this._set.size; }
  values() { return [...this._set]; }
}

// ---------------------------------------------------------------------------
// Element
// ---------------------------------------------------------------------------

let ELEMENT_ID = 0;

export class Element {
  constructor(tagName, ownerDocument) {
    this.tagName = tagName.toUpperCase();
    this.ownerDocument = ownerDocument || null;
    this.children = [];
    this.parentNode = null;
    this.attributes = {};
    this._listeners = new Map(); // type -> [{ cb, capture }]
    this.style = {};
    this.shadowRoot = null;
    this._shadow = null;
    this.form = null;
    this.labels = [];
    this.rect = { width: 120, height: 24, top: 0, bottom: 24, left: 0, right: 120 };
    this._text = '';
    this.id = ++ELEMENT_ID;
    this.disabled = false;
    this.readOnly = false;
  }

  // ---- 属性 ----
  getAttribute(name) {
    const v = this.attributes[String(name).toLowerCase()];
    return v == null ? null : v;
  }

  setAttribute(name, value) {
    this.attributes[String(name).toLowerCase()] = String(value);
  }

  removeAttribute(name) {
    delete this.attributes[String(name).toLowerCase()];
  }

  hasAttribute(name) {
    return Object.prototype.hasOwnProperty.call(this.attributes, String(name).toLowerCase());
  }

  // ---- class ----
  get className() {
    return this.classList.values().join(' ');
  }

  set className(value) {
    this._classList = new ClassList();
    for (const t of String(value).split(/\s+/).filter(Boolean)) this._classList.add(t);
  }

  get classList() {
    if (!this._classList) this._classList = new ClassList();
    return this._classList;
  }

  set classList(v) {
    this._classList = new ClassList();
    for (const t of v) this._classList.add(t);
  }

  // ---- 树结构 ----
  appendChild(child) {
    if (child.parentNode) child.parentNode.removeChild(child);
    this.children.push(child);
    child.parentNode = this;
    return child;
  }

  append(...nodes) {
    for (const n of nodes) this.appendChild(n);
  }

  removeChild(child) {
    const i = this.children.indexOf(child);
    if (i >= 0) this.children.splice(i, 1);
    child.parentNode = null;
    return child;
  }

  contains(node) {
    let cur = node;
    while (cur) {
      if (cur === this) return true;
      cur = cur.parentNode;
    }
    return false;
  }

  closest(selector) {
    let cur = this;
    while (cur && typeof cur.tagName === 'string') {
      if (matchesSelector(cur, selector)) return cur;
      cur = cur.parentNode;
    }
    return null;
  }

  // ---- 文本 ----
  get textContent() {
    if (this.children.length === 0) return this._text;
    return this.children.map((c) => c.textContent).join('');
  }

  set textContent(value) {
    this.children = [];
    this._text = String(value == null ? '' : value);
  }

  // ---- 事件监听 ----
  addEventListener(type, cb, capture) {
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push({ cb, capture: !!capture });
  }

  removeEventListener(type, cb, capture) {
    const list = this._listeners.get(type);
    if (!list) return;
    const idx = list.findIndex((l) => l.cb === cb && !!l.capture === !!capture);
    if (idx >= 0) list.splice(idx, 1);
  }

  _listenersFor(type, capture) {
    const list = this._listeners.get(type);
    if (!list) return [];
    return list.filter((l) => !!l.capture === !!capture);
  }

  dispatchEvent(event) {
    event.target = this;
    // 祖先链（从 document 方向到当前节点）
    const chain = [];
    let cur = this.parentNode;
    while (cur) { chain.unshift(cur); cur = cur.parentNode; }

    // capture 阶段：祖先上的 capture 监听
    for (const anc of chain) {
      if (event.propagationStopped) break;
      event.currentTarget = anc;
      for (const l of anc._listenersFor(event.type, true)) {
        l.cb(event);
        if (event.immediatePropagationStopped) break;
      }
    }
    // target 阶段
    if (!event.propagationStopped) {
      event.currentTarget = this;
      for (const l of this._listenersFor(event.type, false)) {
        l.cb(event);
        if (event.immediatePropagationStopped) break;
      }
      for (const l of this._listenersFor(event.type, true)) {
        l.cb(event);
        if (event.immediatePropagationStopped) break;
      }
    }
    // bubble 阶段：祖先上的冒泡监听
    for (const anc of [...chain].reverse()) {
      if (event.propagationStopped) break;
      event.currentTarget = anc;
      for (const l of anc._listenersFor(event.type, false)) {
        l.cb(event);
        if (event.immediatePropagationStopped) break;
      }
    }
    event.currentTarget = null;
    return !event.defaultPrevented;
  }

  // ---- 查询 ----
  querySelectorAll(selector) {
    const out = [];
    const walk = (node) => {
      for (const child of node.children) {
        if (matchesSelector(child, selector)) out.push(child);
        walk(child);
      }
    };
    walk(this);
    return out;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  // ---- 布局 / 交互 ----
  getBoundingClientRect() { return { ...this.rect }; }

  focus() { this._focused = true; }
  blur() { this._focused = false; }
  click() { this._clicked = true; }

  attachShadow({ mode } = {}) {
    const shadow = new ShadowRoot(this, mode);
    this._shadow = shadow;
    // closed 模式：外部脚本无法通过 host.shadowRoot 访问内部
    this.shadowRoot = mode === 'closed' ? null : shadow;
    return shadow;
  }
}

// ---- 输入元素：原型 value accessor + setter 调用计数 ----

export class HTMLInputElement extends Element {
  constructor(doc) { super('input', doc); }
}

export class HTMLTextAreaElement extends Element {
  constructor(doc) { super('textarea', doc); }
}

function installPrototypeValue(proto) {
  Object.defineProperty(proto, 'value', {
    configurable: true,
    enumerable: true,
    get() { return readValue(this); },
    set(v) {
      this._protoSetterCalls = (this._protoSetterCalls || 0) + 1;
      writeValue(this, v);
    },
  });
}

installPrototypeValue(HTMLInputElement.prototype);
installPrototypeValue(HTMLTextAreaElement.prototype);

// ---------------------------------------------------------------------------
// MutationObserver
// ---------------------------------------------------------------------------

export class MutationObserver {
  constructor(callback) {
    if (typeof callback !== 'function') throw new TypeError('callback required');
    this.callback = callback;
    this._observers = [];
    this.records = [];
    this._disconnected = false;
  }

  observe(target, options) {
    this._observers.push({ target, options: options || {} });
  }

  disconnect() { this._observers = []; this.records = []; this._disconnected = true; }

  /** 测试入口：手动派发一批变更记录（真实浏览器由引擎触发）。 */
  notify(records) {
    this.records.push(...records);
    if (!this._disconnected) this.callback(records, this);
  }
}

// ---------------------------------------------------------------------------
// Document / Window
// ---------------------------------------------------------------------------

export class Document {
  constructor(opts = {}) {
    this.readyState = opts.readyState || 'complete';
    this.location = opts.location || { href: 'https://example.com/', origin: 'https://example.com' };
    this.defaultView = null;
    this._listeners = new Map();

    this.documentElement = new Element('html', this);
    this.body = new Element('body', this);
    this.documentElement.appendChild(this.body);
    this.activeElement = null;
  }

  createElement(tag) {
    const lower = tag.toLowerCase();
    if (lower === 'textarea') return new HTMLTextAreaElement(this);
    if (lower === 'input') return new HTMLInputElement(this);
    return new Element(tag, this);
  }

  createTextNode(text) {
    const el = new Element('#text', this);
    el._text = String(text);
    return el;
  }

  addEventListener(type, cb, capture) {
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push({ cb, capture: !!capture });
  }

  removeEventListener(type, cb, capture) {
    const list = this._listeners.get(type);
    if (!list) return;
    const idx = list.findIndex((l) => l.cb === cb && !!l.capture === !!capture);
    if (idx >= 0) list.splice(idx, 1);
  }

  _listenersFor(type, capture) {
    const list = this._listeners.get(type);
    if (!list) return [];
    return list.filter((l) => !!l.capture === !!capture);
  }

  dispatchEvent(event) {
    event.target = this;
    for (const l of this._listenersFor(event.type, false)) {
      l.cb(event);
      if (event.immediatePropagationStopped) break;
    }
    for (const l of this._listenersFor(event.type, true)) {
      l.cb(event);
      if (event.immediatePropagationStopped) break;
    }
    return !event.defaultPrevented;
  }

  querySelectorAll(selector) {
    return this.documentElement.querySelectorAll(selector);
  }

  querySelector(selector) {
    return this.documentElement.querySelector(selector);
  }

  getElementsByTagName(tag) {
    return this.querySelectorAll(tag);
  }
}

export class Window {
  constructor(doc, opts = {}) {
    this.document = doc;
    this.top = this;
    this.self = this;
    this.innerHeight = opts.innerHeight || 800;
    this.innerWidth = opts.innerWidth || 1280;
    this.Event = Event;
    this.InputEvent = InputEvent;
    this.MutationObserver = MutationObserver;
    this.__PV_ALLOW_IFRAME__ = false;
    this.getComputedStyle = () => this._computedStyle || { display: '', visibility: '' };
    this._computedStyle = null;
  }
}

/**
 * 组装一套连通的 Document / Window，并把 DOM 构造器挂到 globalThis 上，
 * 使 filler.js 中 `typeof HTMLInputElement !== 'undefined'` 的原型 setter
 * 探测路径生效。返回 { doc, win }。
 */
export function createPage(opts = {}) {
  const doc = new Document(opts);
  const win = new Window(doc, opts);
  doc.defaultView = win;

  globalThis.HTMLInputElement = HTMLInputElement;
  globalThis.HTMLTextAreaElement = HTMLTextAreaElement;
  globalThis.Event = Event;
  globalThis.InputEvent = InputEvent;
  globalThis.MutationObserver = MutationObserver;
  globalThis.window = win;
  globalThis.document = doc;

  return { doc, win };
}

/** 便捷构造：在 doc 下创建元素并挂属性 / 子节点。 */
export function el(doc, tag, attrs = {}, children = []) {
  const node = doc.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === 'class') node.className = v;
    else if (k === 'form') node.form = v;
    else if (k === 'disabled') node.disabled = !!v;
    else if (k === 'readOnly' || k === 'readonly') node.readOnly = !!v;
    else node.setAttribute(k, v);
  }
  for (const child of children) node.appendChild(child);
  return node;
}

/** 递归收集元素（含其 shadow root 内部）的全部文本，用于密码泄漏断言。 */
export function allTextContent(node) {
  const parts = [node.textContent || ''];
  if (node._shadow) {
    for (const child of node._shadow.children) parts.push(allTextContent(child));
  }
  if (node.children) {
    for (const child of node.children) parts.push(allTextContent(child));
  }
  return parts.join('');
}
