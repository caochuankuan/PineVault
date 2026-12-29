/**
 * content-script.js — PineVault 浏览器扩展内容脚本（manifest 注入入口）。
 *
 * 运行环境与模块约定：
 *  - manifest 的 content_scripts 默认以普通脚本（classic script，非 ES module）
 *    注入，顶层不允许 `import` / `export`。本文件因此是自包含 IIFE，不依赖
 *    其它 content 脚本加载顺序；
 *  - 可单测的纯逻辑拆在同目录 form-detector.js / filler.js / inline-menu.js
 *    （ES module，Node --test 直接 import）。本文件内联了同源精简实现，
 *    两侧规则必须同步维护；修改分类 / 填充 / 浮层逻辑时请一并检查模块文件。
 *
 * 通信契约（全部经 chrome.runtime.sendMessage，本机 IPC，不联网）：
 *  出站（content -> Service Worker）
 *    PV_SEARCH          { payload: { url: location.href, query: string } }
 *    PV_FILL_REQUEST    { payload: { entryId: string, origin: location.origin } }
 *    PV_SAVE_PROMPT     { payload: { url: location.href, username, password } }
 *  入站（Service Worker -> content）
 *    PV_FILL_CREDENTIAL { payload: { username, password, totp } }   异步填充路径
 *    PV_SAVE_FEEDBACK   { payload: { ok: boolean, message?: string } }
 *  同步响应：PV_FILL_REQUEST 可直接回 { ok:true, data:{username,password,totp} }，
 *  或 { ok:false, reason:'locked' }；异步路径则由 SW 后续下发 PV_FILL_CREDENTIAL。
 *
 * 安全边界：
 *  - content 侧绝不调用 chrome.runtime.connectNative（nativeMessaging 仅允许
 *    扩展后台 Service Worker 使用）；
 *  - origin / sender 合法性由后台校验，content 侧不伪造 origin；
 *  - 密码 / TOTP 只存内存临时变量，填充后立即擦除引用，不写入 DOM；
 *  - HTTP 明文页面（localhost 等本地地址除外）禁用自动填充，仅给手动复制提示；
 *  - 跨域 iframe 默认不放行自动填充。
 *
 * 保存提示行为：密码表单提交时会把当前账号 / 密码暂存内存并通过
 * PV_SAVE_PROMPT 发给已安装扩展后台（本机 IPC，不联网）。用户可在
 * chrome.storage.local 中以布尔值 `savePromptEnabled` 关闭该行为，默认开启。
 */

(function () {
  'use strict';

  if (window.__PV_CONTENT_LOADED__) return;
  window.__PV_CONTENT_LOADED__ = true;

  // ---------------------------------------------------------------------------
  // 消息类型常量
  // ---------------------------------------------------------------------------
  var MSG = {
    SEARCH: 'PV_SEARCH',
    FILL_REQUEST: 'PV_FILL_REQUEST',
    FILL_CREDENTIAL: 'PV_FILL_CREDENTIAL',
    SAVE_PROMPT: 'PV_SAVE_PROMPT',
    SAVE_FEEDBACK: 'PV_SAVE_FEEDBACK',
  };

  // ---------------------------------------------------------------------------
  // 内联识别启发式（镜像 form-detector.js，保持规则同步）
  // ---------------------------------------------------------------------------

  function attr(el, name) {
    if (!el || typeof el.getAttribute !== 'function') return '';
    return el.getAttribute(name) || '';
  }

  function lowerAttr(el, name) {
    return attr(el, name).toLowerCase();
  }

  function isHiddenType(el) {
    return lowerAttr(el, 'type') === 'hidden';
  }

  function isElementVisible(el) {
    if (!el || typeof el.getBoundingClientRect !== 'function') return false;
    if (isHiddenType(el)) return false;
    var style = null;
    try { style = window.getComputedStyle(el); } catch (_) { style = null; }
    if (style) {
      if (style.display === 'none') return false;
      if (style.visibility === 'hidden' || style.visibility === 'collapse') return false;
    }
    var rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  }

  function fieldToken(el) {
    return [
      attr(el, 'name'), attr(el, 'id'), attr(el, 'placeholder'),
      attr(el, 'aria-label'), attr(el, 'autocomplete'),
    ].join(' ').toLowerCase();
  }

  function classifyPassword(el) {
    var autocomplete = lowerAttr(el, 'autocomplete');
    var token = fieldToken(el);
    // current-password 显式声明优先级最高（与 form-detector.js 保持一致）。
    if (autocomplete === 'current-password') {
      return { role: 'current-password', scenario: 'login' };
    }
    // 重置 / 修改 / 确认密码优先于“新建”规则；否则 reset-password 会被
    // 内层 set-password 子串或 autocomplete=new-password 误判为 create。
    if (/(reset[-_]?password|change[-_]?password|confirm[-_]?password|reenter[-_]?password|re-enter)/.test(token)) {
      return { role: 'new-password', scenario: 'change' };
    }
    if (autocomplete === 'new-password') {
      return { role: 'new-password', scenario: 'create' };
    }
    if (/(new[-_]?password|create[-_]?password|\bset[-_]?password|register|signup|sign-up)/.test(token)) {
      return { role: 'new-password', scenario: 'create' };
    }
    return { role: 'current-password', scenario: 'login' };
  }

  function classifyField(el) {
    var type = lowerAttr(el, 'type');
    if (type === 'password') return 'password';
    var autocomplete = lowerAttr(el, 'autocomplete');
    var token = fieldToken(el);
    if (/one-time-code|otp|totp|2fa|mfa|two-factor|verification-code|auth-code|验证码|动态码/.test(token)) return 'totp';
    if (autocomplete === 'email' || type === 'email' || /e-mail|email|mail|邮箱|邮件/.test(token)) return 'email';
    if (autocomplete === 'username' || /user-name|username|\buser\b|login|account|sign-in|signin|uid|member|账号|帐户|账户|登录/.test(token)) return 'username';
    return 'text';
  }

  function isPasswordInput(el) {
    return lowerAttr(el, 'type') === 'password';
  }

  function scoreUsernameField(el) {
    var cls = classifyField(el);
    if (cls === 'email') return 3;
    if (cls === 'username') return 2;
    if (cls === 'totp' || cls === 'password') return 0;
    return 1;
  }

  function findUsernameForPassword(passwordInput, allInputs) {
    if (!passwordInput || !Array.isArray(allInputs)) return null;
    var pool = allInputs.filter(function (el) {
      return el !== passwordInput && !isPasswordInput(el) && isElementVisible(el);
    });
    var sameScope = pool;
    var form = passwordInput.form || null;
    if (form) {
      var inForm = pool.filter(function (el) { return el.form === form || form.contains(el); });
      if (inForm.length > 0) sameScope = inForm;
    }
    var scored = sameScope
      .map(function (el) { return { el: el, score: scoreUsernameField(el) }; })
      .filter(function (x) { return x.score > 0; })
      .sort(function (a, b) { return b.score - a.score; });
    return scored.length > 0 ? scored[0].el : null;
  }

  function isInsecureHttp(url) {
    var u;
    try { u = new URL(url); } catch (_) { return false; }
    if (u.protocol !== 'http:') return false;
    var host = u.hostname.replace(/^\[|\]$/g, '').toLowerCase();
    if (host === 'localhost' || host === '127.0.0.1' || host === '::1') return false;
    if (host.endsWith('.localhost')) return false;
    return true;
  }

  function frameIsAllowed() {
    if (window.top === window.self) return true;
    return window.__PV_ALLOW_IFRAME__ === true;
  }

  // ---------------------------------------------------------------------------
  // 内联填充逻辑（镜像 filler.js，保持规则同步）
  // ---------------------------------------------------------------------------

  function getNativeSetter(input) {
    if (typeof HTMLTextAreaElement !== 'undefined' && input instanceof HTMLTextAreaElement) {
      var d1 = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value');
      if (d1 && d1.set) return d1.set;
    }
    if (typeof HTMLInputElement !== 'undefined' && input instanceof HTMLInputElement) {
      var d2 = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
      if (d2 && d2.set) return d2.set;
    }
    return null;
  }

  function setNativeValue(input, value) {
    if (!input || typeof input.dispatchEvent !== 'function') return false;
    var setter = getNativeSetter(input);
    if (setter) {
      setter.call(input, value);
    } else {
      input.value = value;
    }
    var InputEventCtor = (window && window.InputEvent) || (typeof InputEvent !== 'undefined' ? InputEvent : null);
    var inputEvt;
    if (InputEventCtor) {
      try {
        inputEvt = new InputEventCtor('input', { bubbles: true, composed: true, data: null, inputType: 'insertText' });
      } catch (_) { inputEvt = new Event('input', { bubbles: true, composed: true }); }
    } else {
      inputEvt = new Event('input', { bubbles: true, composed: true });
    }
    input.dispatchEvent(inputEvt);
    input.dispatchEvent(new Event('change', { bubbles: true }));
    return true;
  }

  function fillField(input, value, focus) {
    if (!input || value == null) return false;
    var str = String(value);
    if (str === '') return false;
    setNativeValue(input, str);
    if (focus !== false && typeof input.focus === 'function') input.focus();
    return true;
  }

  function findSubmitButton(container) {
    if (!container || typeof container.querySelector !== 'function') return null;
    var byType = container.querySelector('button[type="submit"], input[type="submit"]');
    if (byType) return byType;
    var buttons = container.querySelectorAll('button, input[type="button"]');
    var kw = /^(submit|sign\s?in|log\s?in|login|continue|next|提交|登录|下一步|继续)/i;
    for (var i = 0; i < buttons.length; i++) {
      var btn = buttons[i];
      var label = (btn.textContent || btn.value || '').trim();
      if (kw.test(label)) return btn;
    }
    return null;
  }

  function scrubSecret(holder) {
    if (!holder) return;
    if ('password' in holder) holder.password = null;
    if ('totp' in holder) holder.totp = null;
  }

  // ---------------------------------------------------------------------------
  // 本地状态与闸门
  // ---------------------------------------------------------------------------

  var securePage = !isInsecureHttp(location.href);
  var allowedFrame = frameIsAllowed();
  var autofillEnabled = securePage && allowedFrame;

  var savePromptEnabled = true;
  var lastActiveField = null;
  var lastFieldKind = null;
  var menu = null;            // 内联浮层状态
  var searchTimer = null;
  var bannerEl = null;

  // 与后台 protocol.js 对齐：未解锁响应为 { ok:false, code:'LOCKED', error }。
  var LOCKED_CODE = 'LOCKED';
  var LOCKED_FALLBACK_MESSAGE = '松匣未解锁，请先解锁主 App';

  function sendMessage(type, payload) {
    return new Promise(function (resolve) {
    if (!chrome || !chrome.runtime || !chrome.runtime.sendMessage) {
      resolve({ ok: false, reason: 'unavailable' });
      return;
    }
    try {
      chrome.runtime.sendMessage({ type: type, payload: payload }, function (resp) {
        if (chrome.runtime.lastError) {
          resolve({ ok: false, reason: 'last_error', message: chrome.runtime.lastError.message });
          return;
        }
        resolve(resp || { ok: false });
      });
    } catch (e) {
      resolve({ ok: false, reason: 'exception', message: String(e) });
    }
    });
  }

  // ---------------------------------------------------------------------------
  // Toast（非敏感提示；密码 / TOTP 绝不进入文案）
  // ---------------------------------------------------------------------------

  function showToast(message, level) {
    var host = document.createElement('div');
    var shadow = host.attachShadow({ mode: 'closed' });
    var style = document.createElement('style');
    style.textContent =
      '.pv-toast{position:fixed;left:50%;transform:translateX(-50%);bottom:48px;z-index:2147483647;' +
      'padding:8px 14px;border-radius:8px;font:13px/1.4 -apple-system,BlinkMacSystemFont,"Segoe UI",' +
      '"PingFang SC","Microsoft YaHei",sans-serif;color:#fff;background:rgba(31,35,41,0.92);' +
      'box-shadow:0 4px 16px rgba(15,23,42,0.25);max-width:70vw;text-align:center;}' +
      '.pv-toast.pv-warn{background:rgba(180,100,20,0.95);}' +
      '.pv-toast.pv-error{background:rgba(180,40,40,0.95);}';
    var box = document.createElement('div');
    box.className = 'pv-toast' + (level ? ' pv-' + level : '');
    box.textContent = String(message || '');
    shadow.append(style, box);
    document.body.appendChild(host);
    setTimeout(function () {
      if (host.parentNode) host.parentNode.removeChild(host);
    }, 2400);
  }

  // ---------------------------------------------------------------------------
  // 内联浮层（镜像 inline-menu.js：closed Shadow DOM，密码不入 DOM）
  // ---------------------------------------------------------------------------

  var MENU_STYLE =
    '.pv-menu{min-width:220px;max-width:320px;background:#fff;color:#1f2329;border:1px solid #e5e6eb;' +
    'border-radius:10px;box-shadow:0 8px 24px rgba(15,23,42,0.18);font:13px/1.5 -apple-system,BlinkMacSystemFont,' +
    '"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;overflow:hidden;width:100%;box-sizing:border-box;}' +
    '.pv-list{list-style:none;margin:0;padding:6px;max-height:264px;overflow-y:auto;overscroll-behavior:contain;}' +
    '.pv-item{padding:8px 10px;border-radius:6px;cursor:pointer;display:flex;flex-direction:column;gap:2px;}' +
    '.pv-item.pv-active{background:#f0f4ff;}' +
    '.pv-title{font-weight:600;}.pv-username{color:#646a73;font-size:12px;}' +
    '.pv-empty{padding:10px;color:#8f959e;text-align:center;}';

  function openMenu(entries, anchorRect) {
    closeMenu();
    var host = document.createElement('div');
    var shadow = host.attachShadow({ mode: 'closed' });
    var style = document.createElement('style');
    style.textContent = MENU_STYLE;
    var list = document.createElement('ul');
    list.className = 'pv-list';
    var menuBox = document.createElement('div');
    menuBox.className = 'pv-menu';
    menuBox.appendChild(list);
    shadow.append(style, menuBox);

    menu = { host: host, list: list, entries: entries.slice(), selected: 0, open: true };
    renderMenuEntries();
    positionMenu(anchorRect);
    document.body.appendChild(host);

    document.addEventListener('keydown', onMenuKeyDown, true);
    document.addEventListener('mousedown', onMenuDocDown, true);
  }

  function renderMenuEntries() {
    if (!menu) return;
    menu.list.textContent = '';
    if (menu.entries.length === 0) {
      var empty = document.createElement('li');
      empty.className = 'pv-empty';
      empty.textContent = '没有匹配的条目';
      menu.list.appendChild(empty);
      return;
    }
    menu.entries.forEach(function (entry, i) {
      var li = document.createElement('li');
      li.className = 'pv-item' + (i === menu.selected ? ' pv-active' : '');
      var title = document.createElement('div');
      title.className = 'pv-title';
      title.textContent = entry.title || entry.username || '未命名条目';
      var user = document.createElement('div');
      user.className = 'pv-username';
      user.textContent = entry.username || '';
      li.append(title, user);
      li.addEventListener('mousedown', function (ev) { ev.preventDefault(); });
      li.addEventListener('click', function () { pickEntry(entry); });
      menu.list.appendChild(li);
    });
  }

  function renderMenuSelection() {
    if (!menu) return;
    var items = menu.list.querySelectorAll('.pv-item');
    for (var i = 0; i < items.length; i++) {
      items[i].classList.toggle('pv-active', i === menu.selected);
    }
    if (items[menu.selected] && items[menu.selected].scrollIntoView) {
      items[menu.selected].scrollIntoView({ block: 'nearest' });
    }
  }

  function positionMenu(anchorRect) {
    if (!menu || !anchorRect) return;
    var gap = 6;
    var menuW = Math.min(anchorRect.width || 220, 320);
    var host = menu.host;
    host.style.position = 'fixed';
    host.style.zIndex = '2147483647';
    host.style.width = menuW + 'px';
    var vh = document.documentElement.clientHeight || window.innerHeight;
    var vw = document.documentElement.clientWidth || window.innerWidth;
    var menuH = Math.min(host.offsetHeight || 80, 276);
    // 优先放输入框上方：Chrome 原生自动填充固定往下方弹，上下错开避免两个下拉重叠。
    var top;
    if (anchorRect.top - menuH - gap >= 8) {
      top = anchorRect.top - menuH - gap;
    } else {
      top = anchorRect.bottom + gap;
      if (top + menuH > vh - 8) top = Math.max(8, vh - menuH - 8);
    }
    var left = anchorRect.left;
    if (left + menuW > vw) left = Math.max(8, vw - menuW - 8);
    host.style.top = top + 'px';
    host.style.left = left + 'px';
  }

  function closeMenu() {
    if (!menu) return;
    document.removeEventListener('keydown', onMenuKeyDown, true);
    document.removeEventListener('mousedown', onMenuDocDown, true);
    if (menu.host.parentNode) menu.host.parentNode.removeChild(menu.host);
    menu = null;
  }

  function onMenuKeyDown(e) {
    if (!menu || !menu.open) return;
    if (e.key === 'ArrowDown') {
      menu.selected = (menu.selected + 1) % menu.entries.length;
      renderMenuSelection();
      e.preventDefault(); e.stopPropagation();
    } else if (e.key === 'ArrowUp') {
      menu.selected = (menu.selected - 1 + menu.entries.length) % menu.entries.length;
      renderMenuSelection();
      e.preventDefault(); e.stopPropagation();
    } else if (e.key === 'Enter') {
      var entry = menu.entries[menu.selected];
      if (entry) pickEntry(entry);
      e.preventDefault(); e.stopPropagation();
    } else if (e.key === 'Escape') {
      closeMenu();
      e.preventDefault(); e.stopPropagation();
    }
  }

  function onMenuDocDown(e) {
    if (!menu) return;
    if (menu.host.contains(e.target)) return;
    closeMenu();
  }

  // ---------------------------------------------------------------------------
  // 填充流程
  // ---------------------------------------------------------------------------

  function buildContextFor(field) {
    var inputs = Array.prototype.slice.call(document.querySelectorAll('input, textarea'))
      .filter(isElementVisible);
    if (isPasswordInput(field)) {
      return { passwordInput: field, usernameInput: findUsernameForPassword(field, inputs), totpInput: null };
    }
    var pw = inputs.find(isPasswordInput) || null;
    var totp = inputs.find(function (el) { return classifyField(el) === 'totp'; }) || null;
    return {
      passwordInput: pw,
      usernameInput: (field && (classifyField(field) === 'username' || classifyField(field) === 'email'))
        ? field
        : (inputs.find(function (el) {
            var c = classifyField(el);
            return c === 'username' || c === 'email';
          }) || null),
      totpInput: totp,
    };
  }

  function applyCredentials(creds) {
    if (!creds) return;
    suppressMenuUntil = Date.now() + 800;
    var context = buildContextFor(lastActiveField);
    var filled = { username: false, password: false, totp: false };

    if (context.usernameInput && creds.username != null) {
      filled.username = fillField(context.usernameInput, creds.username, false);
    }
    if (context.passwordInput && creds.password != null) {
      filled.password = fillField(context.passwordInput, creds.password, false);
    }
    if (context.totpInput && creds.totp != null) {
      filled.totp = fillField(context.totpInput, creds.totp, false);
    }

    var focusTarget = context.passwordInput || context.totpInput;
    if (focusTarget && typeof focusTarget.focus === 'function') focusTarget.focus();

    // 填充完成后立即擦除内存中的密钥引用
    scrubSecret(creds);

    if (filled.totp) showToast('已填充账号与验证码', 'ok');
    else if (filled.password) showToast('已填充账号', 'ok');
    else showToast('未找到可填充的字段', 'warn');
  }

  function pickEntry(entry) {
    if (!entry) return;
    closeMenu();
    var entryId = entry.entryId || entry.id;
    sendMessage(MSG.FILL_REQUEST, {
      entryId: entryId,
      origin: location.origin,
      url: location.href,
      field: lastFieldKind,
    })
      .then(function (resp) {
        if (!resp) return;
        if (resp.code === LOCKED_CODE) {
          showToast(resp.error || LOCKED_FALLBACK_MESSAGE, 'warn');
          return;
        }
        if (resp.ok === true) {
          // 同步返回路径：成功数据由 buildOkResponse 平铺在顶层，兼容 data 嵌套写法
          var cred = resp.data || resp;
          if (cred && (cred.password != null || cred.username != null)) {
            applyCredentials(cred);
          }
          return;
        }
        showToast(resp.error || resp.message || '获取凭据失败', 'error');
        // 异步路径：SW 稍后下发 PV_FILL_CREDENTIAL，由 onMessage 处理
      });
  }

  var suppressMenuUntil = 0;

  function triggerSearch(field) {
    if (!autofillEnabled || Date.now() < suppressMenuUntil) return;
    var cls = classifyField(field);
    if (cls !== 'password' && cls !== 'username' && cls !== 'email' && cls !== 'totp') return;
    lastFieldKind = cls;

    if (searchTimer) clearTimeout(searchTimer);
    searchTimer = setTimeout(function () {
      var query = field.value || '';
      sendMessage(MSG.SEARCH, { url: location.href, query: query })
        .then(function (resp) {
          if (!resp || resp.ok !== true) {
            if (resp && resp.code === LOCKED_CODE) {
              showToast(resp.error || LOCKED_FALLBACK_MESSAGE, 'warn');
            }
            return;
          }
          var entries = resp.entries || (resp.data && resp.data.entries) || [];
          if (entries.length > 0) openMenu(entries, field.getBoundingClientRect());
          else closeMenu();
        });
    }, 150);
  }

  // ---------------------------------------------------------------------------
  // 提交时收集凭据，提示后台保存（本机 IPC，不联网）
  // ---------------------------------------------------------------------------

  function maybeSaveFromForm(form) {
    if (!savePromptEnabled || !autofillEnabled) return;
    if (!form || typeof form.querySelectorAll !== 'function') return;
    var inputs = Array.prototype.slice.call(form.querySelectorAll('input'));
    var pw = inputs.find(function (el) {
      return isPasswordInput(el) && isElementVisible(el) && el.value;
    });
    if (!pw) return;
    var user = findUsernameForPassword(pw, inputs);
    var payload = {
      url: location.href,
      username: user ? user.value : '',
      password: pw.value,
    };
    // 内存暂存；发送后立即擦除密码
    sendMessage(MSG.SAVE_PROMPT, payload);
    payload.password = null;
  }

  function attachSaveCapture() {
    document.addEventListener('submit', function (e) {
      maybeSaveFromForm(e.target);
    }, true);
    document.addEventListener('click', function (e) {
      var target = e.target;
      if (!target || !target.closest) return;
      var btn = target.closest('button, input[type="submit"], input[type="button"]');
      if (btn) maybeSaveFromForm(btn.form || btn.closest('form'));
    }, true);
  }

  // ---------------------------------------------------------------------------
  // 不安全 HTTP 横幅（可关闭；关闭后仅保留手动复制提示，禁用自动填充）
  // ---------------------------------------------------------------------------

  function showInsecureBanner() {
    if (bannerEl) return;
    bannerEl = document.createElement('div');
    bannerEl.className = 'pv-warning-banner';
    bannerEl.setAttribute('role', 'alert');
    // 内联兜底样式：manifest 的 css 数组未挂 content.css 时横幅仍可见可用；
    // 正式样式见 content.css。
    bannerEl.style.cssText = 'position:fixed;top:0;left:0;right:0;z-index:2147483646;display:flex;' +
      'align-items:center;gap:12px;padding:10px 16px;background:#fdf3e7;color:#8a5a14;' +
      'border-bottom:1px solid #f0d9b5;font:13px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",' +
      '"PingFang SC","Microsoft YaHei",sans-serif;box-sizing:border-box;';
    var text = document.createElement('span');
    text.className = 'pv-warning-text';
    text.style.flex = '1';
    text.textContent = '当前页面为 HTTP 明文连接，松匣已禁用自动填充；可在主 App 中手动复制账号密码。';
    var close = document.createElement('button');
    close.className = 'pv-warning-close';
    close.setAttribute('aria-label', '关闭提示');
    close.style.cssText = 'flex:0 0 auto;width:24px;height:24px;padding:0;border:none;border-radius:6px;' +
      'background:transparent;color:#8a5a14;font-size:16px;line-height:24px;cursor:pointer;';
    close.textContent = '×';
    close.addEventListener('click', function () {
      if (bannerEl && bannerEl.parentNode) bannerEl.parentNode.removeChild(bannerEl);
      bannerEl = null;
    });
    bannerEl.append(text, close);
    document.body.appendChild(bannerEl);
  }

  // ---------------------------------------------------------------------------
  // 入站消息监听
  // ---------------------------------------------------------------------------

  function attachMessageListener() {
    if (!chrome || !chrome.runtime || !chrome.runtime.onMessage) return;
    chrome.runtime.onMessage.addListener(function (msg, sender, sendResponse) {
      if (!msg || !msg.type) return;
      // sender / origin 合法性由后台校验，content 侧不重复伪造 origin
      if (msg.type === MSG.FILL_CREDENTIAL) {
        applyCredentials(msg.payload || {});
        sendResponse({ ok: true });
        return true;
      }
      if (msg.type === MSG.SAVE_FEEDBACK) {
        var p = msg.payload || {};
        showToast(p.message || (p.ok ? '保存成功' : '保存失败'), p.ok ? 'ok' : 'error');
        sendResponse({ ok: true });
        return true;
      }
      return false;
    });
  }

  // ---------------------------------------------------------------------------
  // 初始化
  // ---------------------------------------------------------------------------

  function init() {
    // 读取保存提示开关（默认开启）；读取失败保持默认
    try {
      if (chrome && chrome.storage && chrome.storage.local) {
        chrome.storage.local.get('savePromptEnabled', function (res) {
          if (res && typeof res.savePromptEnabled === 'boolean') {
            savePromptEnabled = res.savePromptEnabled;
          }
        });
      }
    } catch (_) { savePromptEnabled = true; }

    if (!securePage) showInsecureBanner();

    document.addEventListener('focusin', function (e) {
      var el = e.target;
      if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return;
      lastActiveField = el;
      triggerSearch(el);
    }, true);

    document.addEventListener('input', function (e) {
      var el = e.target;
      if (!el || el !== lastActiveField) return;
      triggerSearch(el);
    }, true);

    attachSaveCapture();
    attachMessageListener();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
