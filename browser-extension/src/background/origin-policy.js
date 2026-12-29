/**
 * PineVault 松匣 —— Origin 安全策略纯函数。
 *
 * 校验层次（全部可在 Node 下单测，依赖注入时钟）：
 *  1. sender.id 若存在，必须等于扩展自身 runtime.id（防扩展上下文伪造）。
 *  2. content script 消息的 sender.origin 必须与 payload.url 的 origin 同源一致，
 *     防止被注入页面伪造其它域 origin 套取密码。
 *  3. 非安全上下文（HTTP）默认拒绝取密；localhost / 127.0.0.1 / [::1] 本地例外。
 *  4. iframe（sender.frameId !== 0）默认拒绝返回密码，除非策略显式允许。
 *  5. 每 origin 每分钟取密次数限流（默认 30 次）。
 */

/** 视为本地例外的主机名（HTTP 可放行）。 */
export const LOCAL_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]', '::1']);

/** 策略默认值。 */
export const POLICY_DEFAULTS = Object.freeze({
  /** 每分钟每 origin 取密次数上限。 */
  limitPerMinute: 30,
  /** 是否允许本地 HTTP（localhost 等）取密。 */
  allowLocalHttp: true,
  /** 是否允许 iframe 取密（默认拒绝）。 */
  allowIframes: false,
  /** 显式允许取密的 iframe origin 白名单。 */
  allowedIframeOrigins: [],
});

/**
 * 从 sender 中提取 origin：优先 sender.origin，其次解析 sender.url。
 * @param {object|null|undefined} sender
 * @returns {string|null}
 */
export function getSenderOrigin(sender) {
  if (!sender || typeof sender !== 'object') return null;
  if (typeof sender.origin === 'string' && sender.origin) return sender.origin;
  if (typeof sender.url === 'string' && sender.url) {
    try {
      return new URL(sender.url).origin;
    } catch {
      return null;
    }
  }
  return null;
}

/**
 * 解析一个 URL 的 origin。
 * @param {string|null|undefined} url
 * @returns {string|null}
 */
export function urlOrigin(url) {
  if (typeof url !== 'string' || !url) return null;
  try {
    return new URL(url).origin;
  } catch {
    return null;
  }
}

/**
 * 校验扩展发送方身份：sender.id 存在时必须等于 runtimeId。
 * @param {object|null|undefined} sender
 * @param {string|null} runtimeId
 * @returns {{ok:boolean, code?:string}}
 */
export function validateExtensionSender(sender, runtimeId) {
  if (!sender || typeof sender !== 'object') {
    return { ok: false, code: 'BAD_SENDER' };
  }
  if (sender.id != null && runtimeId != null && sender.id !== runtimeId) {
    return { ok: false, code: 'SENDER_ID_MISMATCH' };
  }
  return { ok: true };
}

/**
 * 校验 sender.origin 与 payload.url 的 origin 同源一致。
 * @param {string|null} senderOrigin
 * @param {string|null|undefined} payloadUrl
 * @returns {{ok:boolean, code?:string}}
 */
export function originsMatch(senderOrigin, payloadUrl) {
  const target = urlOrigin(payloadUrl);
  if (!senderOrigin || !target) {
    return { ok: false, code: 'ORIGIN_UNPARSEABLE' };
  }
  if (senderOrigin !== target) {
    return { ok: false, code: 'ORIGIN_MISMATCH' };
  }
  return { ok: true };
}

/**
 * 判断 origin 是否为安全上下文。
 * @param {string} origin
 * @param {{allowLocalHttp?:boolean}} [options]
 * @returns {{ok:boolean, code?:string}}
 */
export function isSecureOrigin(origin, { allowLocalHttp = true } = {}) {
  let u;
  try {
    u = new URL(origin);
  } catch {
    return { ok: false, code: 'ORIGIN_UNPARSEABLE' };
  }
  if (u.protocol === 'https:') return { ok: true };
  if (u.protocol === 'http:') {
    if (allowLocalHttp && LOCAL_HOSTS.has(u.hostname)) return { ok: true };
    return { ok: false, code: 'INSECURE_HTTP' };
  }
  return { ok: false, code: 'UNSUPPORTED_PROTOCOL' };
}

/**
 * 判断 iframe 消息是否允许返回密码。
 * @param {object|null|undefined} sender
 * @param {typeof POLICY_DEFAULTS} policy
 * @returns {{ok:boolean, code?:string}}
 */
export function iframeAllowed(sender, policy) {
  const frameId = sender && sender.frameId;
  // 主框架（frameId === 0）或未提供 frameId（popup 等上下文）放行。
  if (frameId === 0 || frameId == null) return { ok: true };
  if (policy.allowIframes) return { ok: true };
  const origin = getSenderOrigin(sender);
  if (Array.isArray(policy.allowedIframeOrigins) && policy.allowedIframeOrigins.includes(origin)) {
    return { ok: true };
  }
  return { ok: false, code: 'IFRAME_BLOCKED' };
}

/**
 * 取密请求的完整 Origin 策略校验。
 * @param {{sender:object, payloadUrl:string, runtimeId?:string|null, policy?:Partial<typeof POLICY_DEFAULTS>}} args
 * @returns {{ok:boolean, code?:string, origin?:string}}
 */
export function checkCredentialRequest({ sender, payloadUrl, runtimeId = null, policy } = {}) {
  const p = { ...POLICY_DEFAULTS, ...(policy || {}) };

  const ext = validateExtensionSender(sender, runtimeId);
  if (!ext.ok) return ext;

  const senderOrigin = getSenderOrigin(sender);
  const match = originsMatch(senderOrigin, payloadUrl);
  if (!match.ok) return match;

  const secure = isSecureOrigin(senderOrigin, { allowLocalHttp: p.allowLocalHttp });
  if (!secure.ok) return secure;

  const frame = iframeAllowed(sender, p);
  if (!frame.ok) return frame;

  return { ok: true, origin: senderOrigin };
}

/**
 * 滑动窗口限流器工厂（纯函数，时钟可注入，便于单测）。
 * @param {{limit?:number, windowMs?:number, clock?:()=>number}} [options]
 * @returns {{check:(origin:string, t?:number)=>{allowed:boolean, code?:string, remaining:number}, reset:()=>void}}
 */
export function createRateLimiter({ limit = POLICY_DEFAULTS.limitPerMinute, windowMs = 60_000, clock } = {}) {
  /** @type {Map<string, number[]>} */
  const hits = new Map();
  const now = typeof clock === 'function' ? clock : () => Date.now();

  function prune(origin, t) {
    const arr = hits.get(origin);
    if (!arr) return;
    const kept = arr.filter((ts) => t - ts < windowMs);
    if (kept.length === 0) hits.delete(origin);
    else hits.set(origin, kept);
  }

  return {
    /**
     * 记录一次访问并判断是否放行。
     * @param {string} origin
     * @param {number} [t]
     */
    check(origin, t = now()) {
      if (!origin) return { allowed: false, code: 'ORIGIN_MISSING', remaining: 0 };
      prune(origin, t);
      const arr = hits.get(origin) || [];
      if (arr.length >= limit) {
        return { allowed: false, code: 'RATE_LIMITED', remaining: 0 };
      }
      arr.push(t);
      hits.set(origin, arr);
      return { allowed: true, remaining: limit - arr.length };
    },
    /** 清空全部计数。 */
    reset() {
      hits.clear();
    },
  };
}
