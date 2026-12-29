/**
 * form-detector.js
 * 表单 / 字段识别纯逻辑（ES module，供 Node --test 单测与扩展模块复用）。
 *
 * 同步维护说明：
 * manifest 的 content_scripts 默认以普通脚本（非 module）注入，顶层 `export`
 * 在普通脚本中会报 SyntaxError。因此 content-script.js 内联了同源精简判定实现，
 * 本文件是纯函数的“事实来源”；修改这里的规则时，请同步检查 content-script.js
 * 中的镜像函数。
 *
 * 识别范围：
 *  - login / password 表单；分步登录（先账号、后密码）；
 *  - 区分 current-password（登录）与 new-password（创建 / 修改密码）；
 *  - 过滤隐藏字段；autocomplete=off 不误判；
 *  - 跨域 iframe 默认不放行自动填充。
 */

'use strict';

const VISIBLE_INPUT_TYPES = new Set([
  'text', 'email', 'tel', 'url', 'password', 'search', 'number', '',
]);

/** 读取元素属性，元素缺失时返回空串（测试友好：不依赖真实 DOM 节点）。 */
export function attr(el, name) {
  if (!el || typeof el.getAttribute !== 'function') return '';
  return el.getAttribute(name) || '';
}

/** 属性值小写化。 */
export function lowerAttr(el, name) {
  return attr(el, name).toLowerCase();
}

/** type=hidden 视为隐藏字段。 */
export function isHiddenType(el) {
  return lowerAttr(el, 'type') === 'hidden';
}

/** 输入框类型是否属于可填写凭据的可见类型。 */
export function isVisibleKindType(el) {
  return VISIBLE_INPUT_TYPES.has(lowerAttr(el, 'type'));
}

/**
 * 可见性启发式：
 *  - 排除 type=hidden；
 *  - getBoundingClientRect 宽高为 0 视为不可见；
 *  - computed style 为 display:none / visibility:hidden / collapse 视为不可见。
 * 注意：fixed 定位元素 offsetParent 为 null 属正常情况，因此以 rect 为准。
 */
export function isElementVisible(el, win) {
  if (!el || typeof el.getBoundingClientRect !== 'function') return false;
  if (isHiddenType(el)) return false;

  let style = null;
  const view = win || (typeof window !== 'undefined' ? window : null);
  if (view && typeof view.getComputedStyle === 'function') {
    try { style = view.getComputedStyle(el); } catch (_) { style = null; }
  }
  if (style) {
    if (style.display === 'none') return false;
    if (style.visibility === 'hidden' || style.visibility === 'collapse') return false;
  }
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

/** 汇总用于关键词匹配的文本线索（name / id / placeholder / aria-label / label）。 */
export function fieldToken(el) {
  const parts = [
    attr(el, 'name'),
    attr(el, 'id'),
    attr(el, 'placeholder'),
    attr(el, 'aria-label'),
    attr(el, 'autocomplete'),
  ];
  if (el && typeof el.labels !== 'undefined' && el.labels) {
    for (const lab of el.labels) {
      if (lab && lab.textContent) parts.push(lab.textContent);
    }
  }
  return parts.join(' ').toLowerCase();
}

/**
 * 密码字段细分。
 * @returns {{ kind:'password', role:'current-password'|'new-password',
 *             scenario:'login'|'create'|'change' }}
 */
export function classifyPassword(el) {
  const autocomplete = lowerAttr(el, 'autocomplete');
  const token = fieldToken(el);

  // current-password 显式声明优先级最高（登录框 / 修改密码的旧密码框）。
  if (autocomplete === 'current-password') {
    return { kind: 'password', role: 'current-password', scenario: 'login' };
  }

  // 重置 / 修改 / 确认密码优先于“新建”规则；否则 reset-password 会被
  // 内层 set-password 子串或 autocomplete=new-password 误判为 create。
  if (/(reset[-_]?password|change[-_]?password|confirm[-_]?password|reenter[-_]?password|re-enter)/.test(token)) {
    return { kind: 'password', role: 'new-password', scenario: 'change' };
  }
  if (autocomplete === 'new-password') {
    return { kind: 'password', role: 'new-password', scenario: 'create' };
  }
  if (/(new[-_]?password|create[-_]?password|\bset[-_]?password|register|signup|sign-up)/.test(token)) {
    return { kind: 'password', role: 'new-password', scenario: 'create' };
  }
  return { kind: 'password', role: 'current-password', scenario: 'login' };
}

/**
 * 非密码字段分类。
 * @returns {'username'|'email'|'totp'|'text'}
 */
export function classifyField(el) {
  const type = lowerAttr(el, 'type');
  if (type === 'password') return classifyPassword(el).kind;

  const autocomplete = lowerAttr(el, 'autocomplete');
  const token = fieldToken(el);

  if (/one-time-code|^otp$|[-_]?otp[-_]?|totp|2fa|mfa|two[-_]?factor|verification[-_]?code|auth[-_]?code|验证码|动态码/.test(token)) {
    return 'totp';
  }
  if (autocomplete === 'email' || type === 'email' || /e[-_]?mail|email|mail|邮箱|邮件/.test(token)) {
    return 'email';
  }
  if (autocomplete === 'username' || /user[-_]?name|\buser\b|login|account|sign[-_]?in|uid|user[-_]?id|member|账号|帐户|账户|登录/.test(token)) {
    return 'username';
  }
  return 'text';
}

/** 是否为密码输入框（含可见性之外的类型判断）。 */
export function isPasswordInput(el) {
  return lowerAttr(el, 'type') === 'password';
}

/**
 * 给候选账号字段打分（越高越匹配）。
 * @returns {number} 0 表示不适合作为账号字段。
 */
export function scoreUsernameField(el) {
  const cls = classifyField(el);
  if (cls === 'email') return 3;
  if (cls === 'username') return 2;
  if (cls === 'totp' || cls === 'password') return 0;
  return 1;
}

/**
 * 为密码框寻找配对的账号框：优先同一 <form>，其次最近公共容器内的可见
 * text / email / username 输入框。分步登录场景下页面上可能尚无可见密码框，
 * 此时由 focusin 的账号字段直接触发提示。
 *
 * @param {Element} passwordInput
 * @param {Element[]} allInputs 页面当前可见输入框集合
 * @returns {Element|null}
 */
export function findUsernameForPassword(passwordInput, allInputs, win) {
  if (!passwordInput || !Array.isArray(allInputs)) return null;

  const pool = allInputs.filter((el) => {
    if (el === passwordInput) return false;
    if (isPasswordInput(el)) return false;
    if (!isElementVisible(el, win)) return false;
    return true;
  });

  let sameScope = pool;
  const form = typeof passwordInput.form !== 'undefined' ? passwordInput.form : null;
  if (form) {
    const inForm = pool.filter((el) => el.form === form || form.contains(el));
    if (inForm.length > 0) sameScope = inForm;
  }

  const scored = sameScope
    .map((el) => ({ el, score: scoreUsernameField(el) }))
    .filter((x) => x.score > 0)
    .sort((a, b) => b.score - a.score);

  return scored.length > 0 ? scored[0].el : null;
}

/**
 * 汇总一个输入框所在上下文的填充目标。
 * @returns {{ field:'username'|'email'|'password'|'totp'|'text',
 *             passwordInput:Element|null, usernameInput:Element|null,
 *             scenario:'login'|'create'|'change', role:string }}
 */
export function detectFieldContext(input, allInputs, win) {
  if (!input) return null;
  const cls = classifyField(input);

  if (isPasswordInput(input)) {
    const pw = classifyPassword(input);
    const usernameInput = findUsernameForPassword(input, allInputs, win);
    return {
      field: 'password',
      passwordInput: input,
      usernameInput,
      scenario: pw.scenario,
      role: pw.role,
    };
  }

  const passwordInput = allInputs.find((el) => isPasswordInput(el) && isElementVisible(el, win)) || null;
  return {
    field: cls,
    passwordInput,
    usernameInput: cls === 'username' || cls === 'email' ? input : null,
    scenario: passwordInput ? classifyPassword(passwordInput).scenario : 'login',
    role: passwordInput ? classifyPassword(passwordInput).role : '',
  };
}

/** 是否为顶层页面（非 iframe）。 */
export function isTopLevelFrame(global) {
  const g = global || (typeof window !== 'undefined' ? window : null);
  return !!(g && g.top === g.self);
}

/**
 * 跨域 iframe 安全策略：默认不在 iframe 内自动填充；仅当 frame 内页面显式
 * 标记允许（全局白名单标记）时放行。content 侧不伪造 origin，origin 校验
 * 由后台 Service Worker 完成。
 */
export function frameIsAllowed(global) {
  const g = global || (typeof window !== 'undefined' ? window : null);
  if (!g) return false;
  if (g.top === g.self) return true;
  return g.__PV_ALLOW_IFRAME__ === true;
}

/**
 * 判断是否为不安全的 HTTP 明文页面。
 * localhost / 127.0.0.1 / ::1 / *.localhost 视为安全本地开发地址。
 * @param {string} url
 * @returns {boolean}
 */
export function isInsecureHttp(url) {
  let u;
  try { u = new URL(url); } catch (_) { return false; }
  if (u.protocol !== 'http:') return false;
  const host = u.hostname.replace(/^\[|\]$/g, '').toLowerCase();
  if (host === 'localhost' || host === '127.0.0.1' || host === '::1') return false;
  if (host.endsWith('.localhost')) return false;
  return true;
}

/** 提取 origin，解析失败返回 null。 */
export function originOf(url) {
  try { return new URL(url).origin; } catch (_) { return null; }
}
