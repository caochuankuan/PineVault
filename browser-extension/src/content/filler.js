/**
 * filler.js
 * 受控组件填充纯逻辑（ES module，供 Node --test 单测与扩展模块复用）。
 *
 * 同步维护说明：与 form-detector.js 同理，content-script.js 内联了同源精简
 * 实现，修改此处填充 / 事件触发规则时请同步检查 content-script.js。
 *
 * 关键点：
 *  - 通过原型上的原生 value setter 赋值，绕过 React/Vue/Angular 对 value 的
 *    劫持，再依次派发 input / change 事件触发受控组件状态更新；
 *  - 密码 / TOTP 只存在于内存，填充后立即擦除引用，绝不写入 DOM；
 *  - autoSubmit 默认 false，不自动提交表单。
 */

'use strict';

/**
 * 取到元素对应的原生 value setter（textarea 用 HTMLTextAreaElement 原型，
 * 其余用 HTMLInputElement 原型）。无真实 DOM 环境时返回 null。
 */
export function getNativeSetter(input, prop) {
  const key = prop || 'value';
  if (typeof HTMLTextAreaElement !== 'undefined' && input instanceof HTMLTextAreaElement) {
    const desc = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, key);
    if (desc && desc.set) return desc.set;
  }
  if (typeof HTMLInputElement !== 'undefined' && input instanceof HTMLInputElement) {
    const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, key);
    if (desc && desc.set) return desc.set;
  }
  return null;
}

/** 构造兼容的 input 事件：优先 InputEvent，不支持时回退普通 Event。 */
export function buildInputEvent(input, view) {
  const v = view || (typeof window !== 'undefined' ? window : null);
  const Ctor = (v && v.InputEvent) || (typeof InputEvent !== 'undefined' ? InputEvent : null);
  if (Ctor) {
    try {
      return new Ctor('input', {
        bubbles: true,
        composed: true,
        data: null,
        inputType: 'insertText',
      });
    } catch (_) { /* 继续回退 */ }
  }
  return new Event('input', { bubbles: true, composed: true });
}

/**
 * 用原生 setter 写入值并派发 input / change 事件。
 * @param {HTMLInputElement|HTMLTextAreaElement} input
 * @param {string} value
 * @returns {boolean} 是否执行成功
 */
export function setNativeInputValue(input, value) {
  if (!input || typeof input.dispatchEvent !== 'function') return false;

  const setter = getNativeSetter(input);
  if (setter) {
    setter.call(input, value);
  } else {
    // 回退：环境里没有原型描述符时直接赋值
    input.value = value;
  }

  const view = (input.ownerDocument && input.ownerDocument.defaultView) ||
    (typeof window !== 'undefined' ? window : null);

  input.dispatchEvent(buildInputEvent(input, view));
  input.dispatchEvent(new Event('change', { bubbles: true }));
  return true;
}

/**
 * 填充单个字段，可选聚焦。空值跳过。
 * @returns {boolean} 是否写入了值
 */
export function fillField(input, value, options) {
  const opts = options || {};
  if (!input || value == null) return false;
  const str = String(value);
  if (str === '' && opts.skipEmpty !== false) return false;
  setNativeInputValue(input, str);
  if (opts.focus !== false && typeof input.focus === 'function') {
    input.focus();
  }
  return true;
}

/**
 * 在容器内查找提交按钮：button[type=submit] / input[type=submit] /
 * 带 submit 语义关键词的按钮。
 * @returns {Element|null}
 */
export function findSubmitButton(container) {
  if (!container || typeof container.querySelector !== 'function') return null;
  const byType = container.querySelector('button[type="submit"], input[type="submit"]');
  if (byType) return byType;

  const buttons = container.querySelectorAll('button, input[type="button"]');
  const kw = /^(submit|sign\s?in|log\s?in|login|continue|next|提交|登录|下一步|继续)/i;
  for (const btn of buttons) {
    const label = (btn.textContent || btn.value || '').trim();
    if (kw.test(label)) return btn;
  }
  return null;
}

/**
 * 按上下文填充表单。
 * @param {object} context { passwordInput, usernameInput, totpInput? }
 * @param {object} credentials { username, password, totp? }
 * @param {object} options { autoSubmit=false, focusPassword=true }
 * @returns {{ filled:{username:boolean,password:boolean,totp:boolean}, submitted:boolean }}
 */
export function fillBestForm(context, credentials, options) {
  const opts = options || {};
  const creds = credentials || {};
  const ctx = context || {};

  const filled = { username: false, password: false, totp: false };

  if (ctx.usernameInput && creds.username != null) {
    filled.username = fillField(ctx.usernameInput, creds.username, { focus: false });
  }
  if (ctx.passwordInput && creds.password != null) {
    filled.password = fillField(ctx.passwordInput, creds.password, { focus: false });
  }
  if (ctx.totpInput && creds.totp != null) {
    filled.totp = fillField(ctx.totpInput, creds.totp, { focus: false });
  }

  // 最后聚焦密码框（或 TOTP 框），方便用户继续操作
  const focusTarget = ctx.passwordInput || ctx.totpInput;
  if (opts.focusPassword !== false && focusTarget && typeof focusTarget.focus === 'function') {
    focusTarget.focus();
  }

  let submitted = false;
  if (opts.autoSubmit === true) {
    const form = ctx.passwordInput && ctx.passwordInput.form
      ? ctx.passwordInput.form
      : (ctx.usernameInput ? ctx.usernameInput.form : null);
    const container = form || (ctx.passwordInput && ctx.passwordInput.closest ? ctx.passwordInput.closest('form') : null);
    const fallback = typeof document !== 'undefined' ? document : null;
    const submitBtn = findSubmitButton(container || fallback);
    if (submitBtn && typeof submitBtn.click === 'function') {
      submitBtn.click();
      submitted = true;
    }
  }

  return { filled, submitted };
}

/**
 * 擦除内存中的密钥引用。填充 / 发送完成后必须调用，避免密码、TOTP 残留在
 * 闭包或变量中被页面脚本读到。
 * @param {object} holder 持有 password / totp 字段的对象
 */
export function scrubSecret(holder) {
  if (!holder) return;
  if ('password' in holder) holder.password = null;
  if ('totp' in holder) holder.totp = null;
}

/**
 * 内容侧是否允许自动填充。origin 合法性不在此判断，由后台校验；
 * 这里只依据页面安全性、frame 放行与解锁状态做本地闸门。
 * @param {object} gate { securePage, frameAllowed, unlocked }
 */
export function isAutofillAllowed(gate) {
  const g = gate || {};
  return g.securePage === true && g.frameAllowed === true && g.unlocked !== false;
}
