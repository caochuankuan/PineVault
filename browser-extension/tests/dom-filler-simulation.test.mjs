/**
 * dom-filler-simulation.test.mjs
 *
 * 真实 DOM 行为级模拟测试：在 Node 22 内用 tests/helpers/mini-dom.mjs 的轻量
 * DOM / Event / MutationObserver / ShadowRoot 沙盒，验证填充、事件派发与浮层
 * 生命周期在真实页面结构上的行为。不引入任何 npm 外部依赖。
 *
 * 覆盖场景：
 *  1. 原生 setter 与框架受控组件兼容（React 风格实例 value accessor 追踪）；
 *  2. 字段类型与状态保护（null / 非元素 / 空值 / disabled / readOnly）；
 *  3. 多步骤登录：username-only 首屏 → MutationObserver 动态插入 password；
 *  4. closed Shadow DOM 隔离与密码不残留 DOM；
 *  5. 完整表单分类矩阵（login / create / change / reset / 搜索联系表单）；
 *  6. content-script.js 经典脚本静态安全校验与 classifyPassword 镜像一致性。
 */

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  createPage,
  el,
  allTextContent,
  MutationObserver,
  HTMLInputElement,
} from './helpers/mini-dom.mjs';

import {
  classifyPassword,
  classifyField,
  detectFieldContext,
} from '../src/content/form-detector.js';

import {
  fillField,
  fillBestForm,
  setNativeInputValue,
} from '../src/content/filler.js';

import {
  createMenu,
  openMenu,
  closeMenu,
  renderEntries,
} from '../src/content/inline-menu.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CONTENT_SCRIPT_PATH = path.join(__dirname, '../src/content/content-script.js');

const RECT = { width: 220, height: 24, top: 80, bottom: 104, left: 120, right: 340 };

// ---------------------------------------------------------------------------
// 1. 原生 setter 与框架受控组件兼容
// ---------------------------------------------------------------------------

test('受控组件：填充走原型原生 value setter，绕过实例自身 setter，写入正确值', () => {
  const { doc } = createPage();
  const input = el(doc, 'input', { type: 'text', name: 'username' });
  doc.body.appendChild(input);

  // React 风格：实例上挂自己的 value accessor（追踪 _valueTracker / 计数），
  // 原生原型 setter 仍需被显式调用以触发框架 onChange 同步。
  const protoDesc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
  input.instanceSetterCalls = 0;
  Object.defineProperty(input, 'value', {
    configurable: true,
    enumerable: true,
    get() { return protoDesc.get.call(this); },
    set(v) {
      this.instanceSetterCalls += 1;
      protoDesc.set.call(this, v);
    },
  });

  const ok = fillField(input, 'alice');
  assert.equal(ok, true);
  // 原型原生 setter 被调用；实例自身 setter 未被绕过路径触发
  assert.equal(input._protoSetterCalls, 1);
  assert.equal(input.instanceSetterCalls, 0);
  assert.equal(input.value, 'alice');
});

test('事件派发：依次派发 input、change，bubbles/composed 为真，input 为 InputEvent', () => {
  const { doc } = createPage();
  const input = el(doc, 'input', { type: 'text', name: 'username' });
  doc.body.appendChild(input);

  const seen = [];
  input.addEventListener('input', (e) => seen.push(e));
  input.addEventListener('change', (e) => seen.push(e));

  fillField(input, 'bob');

  assert.equal(seen.length, 2);
  assert.equal(seen[0].type, 'input');
  assert.equal(seen[1].type, 'change');
  assert.ok(seen[0] instanceof globalThis.InputEvent);
  assert.equal(seen[0].bubbles, true);
  assert.equal(seen[0].composed, true);
  // change 事件按 filler 契约只声明 bubbles（普通 Event）
  assert.equal(seen[1].bubbles, true);
  assert.equal(seen[0].inputType, 'insertText');
});

test('聚焦行为：默认写值后聚焦；focus:false 不聚焦；fillBestForm 最后聚焦密码框', () => {
  const { doc } = createPage();
  const noFocus = el(doc, 'input', { type: 'text' });
  fillField(noFocus, 'x', { focus: false });
  assert.equal(noFocus._focused, undefined);

  const focused = el(doc, 'input', { type: 'text' });
  fillField(focused, 'y');
  assert.equal(focused._focused, true);

  const user = el(doc, 'input', { type: 'text', name: 'username' });
  const pw = el(doc, 'input', { type: 'password' });
  const result = fillBestForm(
    { usernameInput: user, passwordInput: pw },
    { username: 'u', password: 'p' },
    {},
  );
  assert.deepEqual(result.filled, { username: true, password: true, totp: false });
  assert.equal(result.submitted, false);
  assert.equal(pw._focused, true, '应最后聚焦密码框');
  assert.equal(user._focused, undefined, '账号框不应被聚焦');
});

// ---------------------------------------------------------------------------
// 2. 字段类型与状态保护
// ---------------------------------------------------------------------------

test('安全处理：null / undefined / 无 dispatchEvent 的对象不抛异常且返回 false', () => {
  assert.equal(fillField(null, 'x'), false);
  assert.equal(fillField(undefined, 'x'), false);
  const plain = { value: '' };
  assert.equal(setNativeInputValue(plain, 'x'), false);
});

test('非 input/textarea 元素：无原型 setter 时走回退赋值，不抛异常', () => {
  const { doc } = createPage();
  const div = el(doc, 'div', {});
  assert.equal(div instanceof HTMLInputElement, false);
  const ok = setNativeInputValue(div, 'fallback');
  assert.equal(ok, true);
  assert.equal(div.value, 'fallback');
});

test('空值策略：空字符串跳过且不覆盖已有输入；null 跳过；0 视为合法值写入', () => {
  const { doc } = createPage();
  const input = el(doc, 'input', { type: 'text' });
  input.value = 'existing-user';

  assert.equal(fillField(input, ''), false);
  assert.equal(input.value, 'existing-user', '空字符串不得覆盖已有值');
  assert.equal(fillField(input, null), false);
  assert.equal(input.value, 'existing-user');

  assert.equal(fillField(input, 0), true);
  assert.equal(input.value, '0');
});

test('状态保护：filler 层当前契约不拦截 disabled / readOnly（按现有策略记录行为）', () => {
  // 设计契约核查：filler.js / content-script.js 的 fillField 未对 disabled、
  // readOnly 做拒绝分支；过滤隐藏字段由 detector 可见性启发式负责。此处断言
  // 现有行为：填充路径对二者仍写值；若后续在 filler 层加状态闸门，需同步更新。
  const { doc } = createPage();

  const disabled = el(doc, 'input', { type: 'text', disabled: true });
  assert.equal(disabled.disabled, true);
  assert.equal(fillField(disabled, 'secret'), true);
  assert.equal(disabled.value, 'secret');

  const readOnly = el(doc, 'input', { type: 'text', readonly: true });
  assert.equal(readOnly.readOnly, true);
  assert.equal(fillField(readOnly, 'ro'), true);
  assert.equal(readOnly.value, 'ro');
});

// ---------------------------------------------------------------------------
// 3. 多步骤登录：username-only 首屏 → 动态插入 password
// ---------------------------------------------------------------------------

test('分步登录首屏：仅 username 字段时识别为 username 阶段、无密码框、默认 login', () => {
  const { doc, win } = createPage();
  const user = el(doc, 'input', { type: 'text', name: 'username', autocomplete: 'username' });
  doc.body.appendChild(user);

  const ctx = detectFieldContext(user, [user], win);
  assert.equal(ctx.field, 'username');
  assert.equal(ctx.passwordInput, null);
  assert.equal(ctx.usernameInput, user);
  assert.equal(ctx.scenario, 'login');
  assert.equal(ctx.role, '');
});

test('动态插入 password：MutationObserver 通知后重算识别完整 login 并配对账号框', () => {
  const { doc, win } = createPage();
  const user = el(doc, 'input', { type: 'text', name: 'username', autocomplete: 'username' });
  doc.body.appendChild(user);

  let observed = 0;
  const observer = new MutationObserver(() => { observed += 1; });
  observer.observe(doc.body, { childList: true });

  const pw = el(doc, 'input', { type: 'password', autocomplete: 'current-password' });
  doc.body.appendChild(pw);
  observer.notify([{ addedNodes: [pw] }]);
  assert.equal(observed, 1);

  const inputs = [user, pw];
  const ctx = detectFieldContext(pw, inputs, win);
  assert.equal(ctx.field, 'password');
  assert.equal(ctx.passwordInput, pw);
  assert.equal(ctx.usernameInput, user);
  assert.equal(ctx.scenario, 'login');
  assert.equal(ctx.role, 'current-password');
});

test('MutationObserver：disconnect 后不再触发回调', () => {
  const { doc } = createPage();
  let calls = 0;
  const observer = new MutationObserver(() => { calls += 1; });
  observer.observe(doc.body, { childList: true });
  observer.notify([{ addedNodes: [doc.body] }]);
  assert.equal(calls, 1);

  observer.disconnect();
  observer.notify([{ addedNodes: [] }]);
  assert.equal(calls, 1);
});

test('浮层单实例：重复打开只保留一个菜单 host，文档监听只绑定一次', () => {
  const { doc } = createPage();
  const entries = [{ title: 'GitHub', username: 'alice' }];
  const state = createMenu(doc, {});

  openMenu(state, entries, RECT);
  assert.equal(doc.body.querySelectorAll('.pv-inline-menu-host').length, 1);

  // 模拟 content-script 路径：再次打开同一浮层状态，不得叠加第二个 host
  openMenu(state, entries, RECT);
  assert.equal(doc.body.querySelectorAll('.pv-inline-menu-host').length, 1);

  assert.equal(doc._listeners.get('keydown').length, 1);
  assert.equal(doc._listeners.get('mousedown').length, 1);

  closeMenu(state);
  assert.equal(doc._listeners.get('keydown').length, 0);
  assert.equal(doc._listeners.get('mousedown').length, 0);
});

// ---------------------------------------------------------------------------
// 4. Shadow DOM closed 隔离与密码不残留 DOM
// ---------------------------------------------------------------------------

test('closed Shadow DOM：host.shadowRoot 为 null，内部 shadow mode 为 closed', () => {
  const { doc } = createPage();
  const state = createMenu(doc, {});
  openMenu(state, [{ title: 'GitLab', username: 'bob' }], RECT);

  assert.equal(state.host.shadowRoot, null, 'closed 模式外部不可访问 shadowRoot');
  assert.equal(state.shadow.mode, 'closed');
  assert.ok(state.shadow.children.length >= 2, 'shadow 内挂载了样式与列表');
  closeMenu(state);
});

test('密码不残留 DOM：浮层文本只含 title/username，密码明文不出现在任何 light/shadow 文本', () => {
  const { doc } = createPage();
  const secret = 'Zx9!Secret-Pass-2026';

  const pw = el(doc, 'input', { type: 'password', autocomplete: 'current-password' });
  doc.body.appendChild(pw);
  fillField(pw, secret);

  const state = createMenu(doc, {});
  openMenu(state, [{ title: 'GitHub 工作', username: 'alice@example.com' }], RECT);

  const bodyText = allTextContent(doc.body);
  assert.ok(!bodyText.includes(secret), '密码明文不得出现在页面上浮层文本中');
  assert.ok(bodyText.includes('GitHub 工作'));
  assert.ok(bodyText.includes('alice@example.com'));

  const items = state.list.querySelectorAll('.pv-item');
  assert.equal(items.length, 1);
  const itemText = items[0].textContent;
  assert.ok(itemText.includes('GitHub 工作'));
  assert.ok(itemText.includes('alice@example.com'));
  assert.ok(!itemText.includes(secret));
  closeMenu(state);
});

test('浮层生命周期：打开后挂 body，关闭后移除并复位状态', () => {
  const { doc } = createPage();
  const state = createMenu(doc, {});
  assert.equal(state.host.parentNode, null);

  openMenu(state, [{ title: 'Google', username: 'carol' }], RECT);
  assert.equal(state.host.parentNode, doc.body);
  assert.equal(state.open, true);

  closeMenu(state);
  assert.equal(state.host.parentNode, null);
  assert.equal(state.open, false);
  assert.equal(state.entries.length, 0);
});

// ---------------------------------------------------------------------------
// 5. 完整表单分类矩阵（真实 DOM 树）
// ---------------------------------------------------------------------------

function buildForm(doc, inputs) {
  const form = el(doc, 'form', {}, inputs);
  doc.body.appendChild(form);
  return form;
}

test('矩阵-登录：username(text/email) + current-password → login，账号框配对成功', () => {
  const { doc, win } = createPage();
  const user = el(doc, 'input', { type: 'text', name: 'login_username', autocomplete: 'username' });
  const pw = el(doc, 'input', { type: 'password', autocomplete: 'current-password' });
  buildForm(doc, [user, pw]);

  const inputs = doc.querySelectorAll('input');
  const ctx = detectFieldContext(pw, inputs, win);
  assert.equal(ctx.scenario, 'login');
  assert.equal(ctx.role, 'current-password');
  assert.equal(ctx.usernameInput, user);
  assert.equal(classifyField(user), 'username');
});

test('矩阵-注册：username + 2 个 new-password → 主密码框 create，confirm 角色清晰', () => {
  const { doc, win } = createPage();
  const email = el(doc, 'input', { type: 'email', name: 'email', autocomplete: 'email' });
  const pw1 = el(doc, 'input', { type: 'password', name: 'register_password', autocomplete: 'new-password' });
  const pw2 = el(doc, 'input', { type: 'password', name: 'confirm-password', autocomplete: 'new-password' });
  buildForm(doc, [email, pw1, pw2]);

  const inputs = doc.querySelectorAll('input');
  const ctx1 = detectFieldContext(pw1, inputs, win);
  assert.equal(ctx1.scenario, 'create');
  assert.equal(ctx1.role, 'new-password');
  assert.equal(ctx1.usernameInput, email);

  const c2 = classifyPassword(pw2);
  assert.equal(c2.role, 'new-password');
  // 确认框按 token 规则归入 change 分支；表单整体由主密码框判定为 create
  assert.ok(['create', 'change'].includes(c2.scenario));
});

test('矩阵-修改密码：current-password + new-password 显式 autocomplete，角色判定正确', () => {
  const { doc, win } = createPage();
  const oldPw = el(doc, 'input', { type: 'password', name: 'current-password', autocomplete: 'current-password' });
  const newPw = el(doc, 'input', { type: 'password', name: 'new-password', autocomplete: 'new-password' });
  buildForm(doc, [oldPw, newPw]);

  const inputs = doc.querySelectorAll('input');
  assert.equal(classifyPassword(oldPw).role, 'current-password');
  assert.equal(classifyPassword(oldPw).scenario, 'login');
  assert.equal(classifyPassword(newPw).role, 'new-password');

  // 旧密码框存在，可与纯注册表单区分
  assert.equal(inputs.filter((i) => classifyPassword(i).role === 'current-password').length, 1);
  const ctx = detectFieldContext(newPw, inputs, win);
  assert.equal(ctx.field, 'password');
});

test('矩阵-重置密码：name/id 含 reset-password/resetPassword 不被误判为 create', () => {
  const cases = [
    { name: 'reset-password' },
    { id: 'resetPassword' },
    { name: 'reset-password', autocomplete: 'new-password' },
    { id: 'reset_password', autocomplete: 'new-password' },
  ];
  for (const attrs of cases) {
    const { doc } = createPage();
    const pw = el(doc, 'input', { type: 'password', ...attrs });
    const r = classifyPassword(pw);
    assert.notEqual(r.scenario, 'create', `attrs=${JSON.stringify(attrs)} 不应判为 create`);
    assert.equal(r.scenario, 'change');
    assert.equal(r.role, 'new-password');
  }
});

test('矩阵-搜索框 / 普通联系表单：无密码字段，不识别为密码登录表单', () => {
  const { doc, win } = createPage();

  const search = el(doc, 'input', { type: 'search', name: 'q' });
  doc.body.appendChild(search);
  assert.equal(classifyField(search), 'text');
  const searchCtx = detectFieldContext(search, [search], win);
  assert.equal(searchCtx.passwordInput, null);

  const contactForm = el(doc, 'form', {}, [
    el(doc, 'input', { type: 'text', name: 'name' }),
    el(doc, 'input', { type: 'email', name: 'email', autocomplete: 'email' }),
    el(doc, 'textarea', { name: 'message' }),
  ]);
  doc.body.appendChild(contactForm);
  const contactInputs = contactForm.querySelectorAll('input, textarea');
  assert.equal(contactForm.querySelectorAll('input[type="password"]').length, 0);
  const emailField = contactInputs.find((i) => i.getAttribute('type') === 'email');
  const ctx = detectFieldContext(emailField, contactInputs, win);
  assert.equal(ctx.field, 'email');
  assert.equal(ctx.passwordInput, null);
});

// ---------------------------------------------------------------------------
// 6. content-script.js 静态安全与镜像一致性
// ---------------------------------------------------------------------------

test('content-script.js：不含顶层 import / export 语句（可作为经典脚本注入）', () => {
  const src = fs.readFileSync(CONTENT_SCRIPT_PATH, 'utf8');
  const lines = src.split('\n');
  for (const [i, line] of lines.entries()) {
    assert.ok(
      !/^\s*(import|export)\b/.test(line),
      `第 ${i + 1} 行出现顶层 import/export：${line.trim()}`,
    );
  }
});

test('content-script.js：可通过经典脚本语法编译（vm.Script 无 SyntaxError）', () => {
  const src = fs.readFileSync(CONTENT_SCRIPT_PATH, 'utf8');
  let compiled;
  assert.doesNotThrow(() => { compiled = new vm.Script(src); });
  assert.ok(compiled instanceof vm.Script);
});

test('镜像一致性：内联 classifyPassword 与模块 classifyPassword 在同组元素上结果一致', () => {
  const src = fs.readFileSync(CONTENT_SCRIPT_PATH, 'utf8');

  function extractFunction(source, name) {
    const start = source.indexOf(`function ${name}(`);
    assert.ok(start >= 0, `未找到内联函数 ${name}`);
    const braceStart = source.indexOf('{', start);
    let depth = 0;
    for (let j = braceStart; j < source.length; j++) {
      if (source[j] === '{') depth++;
      else if (source[j] === '}') {
        depth--;
        if (depth === 0) return source.slice(start, j + 1);
      }
    }
    throw new Error(`函数 ${name} 花括号不匹配`);
  }

  const sandbox = {};
  const mirrorCode = [
    extractFunction(src, 'attr'),
    extractFunction(src, 'lowerAttr'),
    extractFunction(src, 'fieldToken'),
    extractFunction(src, 'classifyPassword'),
  ].join('\n');
  vm.runInNewContext(mirrorCode, sandbox);
  assert.equal(typeof sandbox.classifyPassword, 'function');

  const { doc } = createPage();
  const cases = [
    { autocomplete: 'current-password' },
    { autocomplete: 'new-password' },
    { name: 'change-password' },
    { name: 'confirm-password' },
    { name: 'reset-password' },
    { id: 'resetPassword' },
    { name: 'new-password' },
    { name: 'register-password' },
    { name: 'set-password' },
    {},
  ];

  for (const attrs of cases) {
    const input = el(doc, 'input', { type: 'password', ...attrs });
    const moduleResult = classifyPassword(input);
    const mirrorResult = sandbox.classifyPassword(input);
    assert.equal(mirrorResult.role, moduleResult.role, `role 不一致：${JSON.stringify(attrs)}`);
    assert.equal(mirrorResult.scenario, moduleResult.scenario, `scenario 不一致：${JSON.stringify(attrs)}`);
  }
});
