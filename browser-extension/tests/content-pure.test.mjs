/**
 * content 侧纯逻辑单测：form-detector.js / filler.js / inline-menu.js 中不依赖真实 DOM 的导出函数。
 * 需要 DOM 节点的路径用极简 fake 对象；不引入任何 npm 依赖。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  attr,
  lowerAttr,
  isHiddenType,
  isVisibleKindType,
  isElementVisible,
  classifyField,
  classifyPassword,
  isPasswordInput,
  scoreUsernameField,
  findUsernameForPassword,
  detectFieldContext,
  frameIsAllowed,
  isInsecureHttp,
  originOf,
} from '../src/content/form-detector.js';

import {
  getNativeSetter,
  buildInputEvent,
  fillField,
  findSubmitButton,
  fillBestForm,
  scrubSecret,
  isAutofillAllowed,
} from '../src/content/filler.js';

import { filterEntries, nextIndex } from '../src/content/inline-menu.js';

// ---------- 极简 fake 元素 ----------

function makeEl(attrs = {}) {
  const rect = attrs.rect || { width: 120, height: 24 };
  return {
    getAttribute(n) { return attrs[n] ?? ''; },
    getBoundingClientRect() { return rect; },
    value: '',
    form: attrs.form || null,
    labels: attrs.labels || [],
  };
}

function makeInput() {
  const listeners = {};
  const events = [];
  return {
    value: '',
    form: null,
    closest() { return null; },
    events,
    listeners,
    addEventListener(t, cb) { (listeners[t] ||= []).push(cb); },
    dispatchEvent(e) { events.push(e); (listeners[e.type] || []).forEach((cb) => cb(e)); return true; },
    focus() { this.focused = true; },
  };
}

// ---------- form-detector：属性与可见性 ----------

test('attr / lowerAttr / isHiddenType / isVisibleKindType', () => {
  const el = makeEl({ type: 'PASSWORD', name: 'User' });
  assert.equal(attr(el, 'type'), 'PASSWORD');
  assert.equal(lowerAttr(el, 'type'), 'password');
  assert.equal(isHiddenType(makeEl({ type: 'hidden' })), true);
  assert.equal(isHiddenType(el), false);
  assert.equal(isVisibleKindType(el), true);
  assert.equal(isVisibleKindType(makeEl({ type: 'hidden' })), false);
  assert.equal(attr(null, 'x'), '');
});

test('isElementVisible：hidden 类型 / 零尺寸视为不可见，正常尺寸可见', () => {
  assert.equal(isElementVisible(makeEl({ type: 'hidden' })), false);
  assert.equal(isElementVisible(makeEl({ rect: { width: 0, height: 24 } })), false);
  assert.equal(isElementVisible(makeEl()), true);
  assert.equal(isElementVisible(null), false);
});

test('classifyField：识别 username / email / totp / 文本', () => {
  assert.equal(classifyField(makeEl({ name: 'username', type: 'text' })), 'username');
  assert.equal(classifyField(makeEl({ type: 'email' })), 'email');
  assert.equal(classifyField(makeEl({ name: 'one-time-code', autocomplete: 'one-time-code' })), 'totp');
  assert.equal(classifyField(makeEl({ type: 'text', name: 'search-box' })), 'text');
});

test('classifyPassword：按 autocomplete 与关键词区分 login / create / change', () => {
  assert.deepEqual(classifyPassword(makeEl({ autocomplete: 'current-password' })), {
    kind: 'password', role: 'current-password', scenario: 'login',
  });
  assert.deepEqual(classifyPassword(makeEl({ autocomplete: 'new-password' })), {
    kind: 'password', role: 'new-password', scenario: 'create',
  });
  assert.equal(classifyPassword(makeEl({ name: 'register-password' })).scenario, 'create');
  assert.equal(classifyPassword(makeEl({ name: 'change-password' })).scenario, 'change');
  assert.equal(classifyPassword(makeEl({ name: 'confirm-password' })).scenario, 'change');
  assert.equal(classifyPassword(makeEl({})).role, 'current-password');
});

test('classifyPassword：reset-password 不得被 set-password 子串误判为 create', () => {
  // reset-password 属于重置 / 修改密码流程
  assert.equal(classifyPassword(makeEl({ name: 'reset-password' })).scenario, 'change');
  assert.equal(classifyPassword(makeEl({ id: 'reset_password' })).scenario, 'change');
  // set-password / new-password / create-password 仍判为 create
  assert.equal(classifyPassword(makeEl({ name: 'set-password' })).scenario, 'create');
  assert.equal(classifyPassword(makeEl({ name: 'new-password' })).scenario, 'create');
  assert.equal(classifyPassword(makeEl({ name: 'create-password' })).scenario, 'create');
  // autocomplete=current-password 优先级最高，仍为 login
  assert.equal(classifyPassword(makeEl({ name: 'reset-password', autocomplete: 'current-password' })).scenario, 'login');
});

test('isPasswordInput / scoreUsernameField 打分', () => {
  assert.equal(isPasswordInput(makeEl({ type: 'password' })), true);
  assert.equal(scoreUsernameField(makeEl({ type: 'email' })), 3);
  assert.equal(scoreUsernameField(makeEl({ name: 'username' })), 2);
  assert.equal(scoreUsernameField(makeEl({ type: 'password' })), 0);
  assert.equal(scoreUsernameField(makeEl({ name: 'otp' })), 0);
});

test('findUsernameForPassword：在同一表单内配对账号框', () => {
  const form = {};
  const pw = makeEl({ type: 'password', form });
  const user = makeEl({ name: 'username', form });
  const other = makeEl({ name: 'search', form });
  const found = findUsernameForPassword(pw, [pw, user, other], null);
  assert.equal(found, user);
});

test('detectFieldContext：密码框返回场景与角色，并配对账号框', () => {
  const pw = makeEl({ type: 'password', autocomplete: 'current-password' });
  const user = makeEl({ name: 'username' });
  const ctx = detectFieldContext(pw, [pw, user], null);
  assert.equal(ctx.field, 'password');
  assert.equal(ctx.scenario, 'login');
  assert.equal(ctx.role, 'current-password');
  assert.equal(ctx.usernameInput, user);
  assert.equal(detectFieldContext(null, []), null);
});

test('frameIsAllowed：顶层页面放行，跨域 iframe 默认拒绝，白名单标记放行', () => {
  const top = { top: null, self: null };
  top.top = top.self = top;
  assert.equal(frameIsAllowed(top), true);

  const iframe = { top: {}, self: {}, __PV_ALLOW_IFRAME__: false };
  assert.equal(frameIsAllowed(iframe), false);
  iframe.__PV_ALLOW_IFRAME__ = true;
  assert.equal(frameIsAllowed(iframe), true);
  assert.equal(frameIsAllowed(null), false);
});

test('isInsecureHttp / originOf：http 公网判为不安全，本地例外', () => {
  assert.equal(isInsecureHttp('http://example.com/login'), true);
  assert.equal(isInsecureHttp('https://example.com'), false);
  assert.equal(isInsecureHttp('http://localhost:3000'), false);
  assert.equal(isInsecureHttp('http://127.0.0.1:8080'), false);
  assert.equal(isInsecureHttp('http://app.localhost'), false);
  assert.equal(originOf('https://example.com/a?b=1'), 'https://example.com');
  assert.equal(originOf('bad-url'), null);
});

// ---------- filler：填充与安全闸门 ----------

test('scrubSecret：擦除 password / totp，保留其它字段', () => {
  const holder = { username: 'u', password: 'p', totp: '123', other: 1 };
  scrubSecret(holder);
  assert.equal(holder.password, null);
  assert.equal(holder.totp, null);
  assert.equal(holder.username, 'u');
  assert.equal(holder.other, 1);
  scrubSecret(null);
});

test('isAutofillAllowed：三闸门同时满足才放行', () => {
  assert.equal(isAutofillAllowed({ securePage: true, frameAllowed: true, unlocked: true }), true);
  assert.equal(isAutofillAllowed({ securePage: false, frameAllowed: true, unlocked: true }), false);
  assert.equal(isAutofillAllowed({ securePage: true, frameAllowed: false, unlocked: true }), false);
  assert.equal(isAutofillAllowed({ securePage: true, frameAllowed: true, unlocked: false }), false);
});

test('getNativeSetter 在无 DOM 原型环境返回 null（走回退赋值路径）', () => {
  assert.equal(getNativeSetter(makeInput()), null);
});

test('buildInputEvent：回退 Event 带 bubbles / composed', () => {
  const ev = buildInputEvent(makeInput(), null);
  assert.equal(ev.type, 'input');
  assert.equal(ev.bubbles, true);
  assert.equal(ev.composed, true);
});

test('fillField：写值、派发 input/change 并聚焦；空值跳过', () => {
  const input = makeInput();
  assert.equal(fillField(input, ''), false);
  assert.equal(fillField(input, null), false);

  const ok = fillField(input, 'alice', { focus: true });
  assert.equal(ok, true);
  assert.equal(input.value, 'alice');
  const types = input.events.map((e) => e.type);
  assert.deepEqual(types, ['input', 'change']);
  assert.equal(input.focused, true);
});

test('findSubmitButton：优先 type=submit，其次关键词按钮', () => {
  const submitBtn = { textContent: '提交' };
  const container = {
    querySelector(sel) { return sel.includes('submit') ? submitBtn : null; },
    querySelectorAll() { return []; },
  };
  assert.equal(findSubmitButton(container), submitBtn);

  const alt = { textContent: 'Sign in' };
  const container2 = {
    querySelector: () => null,
    querySelectorAll: () => [alt],
  };
  assert.equal(findSubmitButton(container2), alt);
  assert.equal(findSubmitButton(null), null);
});

test('fillBestForm：填充账号 / 密码 / TOTP，默认不自动提交', () => {
  const user = makeInput();
  const pw = makeInput();
  const totp = makeInput();
  const result = fillBestForm(
    { usernameInput: user, passwordInput: pw, totpInput: totp },
    { username: 'alice', password: 's3cret', totp: '999' },
    {},
  );
  assert.deepEqual(result.filled, { username: true, password: true, totp: true });
  assert.equal(result.submitted, false);
  assert.equal(pw.focused, true, '应聚焦密码框');
  assert.equal(user.value, 'alice');
  assert.equal(pw.value, 's3cret');
});

// ---------- inline-menu：纯函数 ----------

test('filterEntries：空查询原样返回；按标题 / 用户名不区分大小写过滤', () => {
  const entries = [
    { title: 'GitHub', username: 'alice' },
    { title: 'Google', username: 'bob' },
  ];
  assert.equal(filterEntries(entries, '').length, 2);
  assert.equal(filterEntries(entries, 'git').length, 1);
  assert.equal(filterEntries(entries, 'ALICE').length, 1);
  assert.equal(filterEntries(entries, 'nope').length, 0);
  assert.deepEqual(filterEntries('not-array', 'q'), []);
});

test('nextIndex：循环上下移动，空列表返回 -1', () => {
  assert.equal(nextIndex(0, 3, 1), 1);
  assert.equal(nextIndex(2, 3, 1), 0);
  assert.equal(nextIndex(0, 3, -1), 2);
  assert.equal(nextIndex(1, 3, -1), 0);
  assert.equal(nextIndex(0, 0, 1), -1);
});
