// 调网关、本地存储与几个公共小工具。
//
// 鉴权用 Coding Balance 自动提供的「本地工作台」专用 Key：网关返回页面时写在 <meta name="coding-balance-key"> 里，
// 这里直接读出来用，不需要用户填写，也不往浏览器里存任何东西。真实的上游凭据始终留在 Coding Balance 的钥匙串里。
// 所以脚本文件里不能出现 Key，也不能写死占位符：它只在网关返回的那一份 HTML 文档里

import { Toast } from '@douyinfe/semi-ui';

/** 网关注入的工作台专用 Key；专用 Key 被停用或删除时为空串 */
export const CLIENT_KEY = (document.querySelector('meta[name="coding-balance-key"]') || {}).content || '';

/** 401 说明工作台专用 Key 被停用或删除了，由入口在页面顶部提示怎么恢复 */
const keyListeners = new Set();
export const onKeyInvalid = (handler) => {
  keyListeners.add(handler);
  return () => keyListeners.delete(handler);
};

/** 请求失败时给用户的提示：把网关的状态码翻成人话 */
export function explain(error) {
  const message = (error && error.message) || String(error);
  if (!error || !error.status) return message;
  if (error.status === 402) return `${message} —— 上游账户余额不足`;
  if (error.status === 503) return `${message} —— 请在 Coding Balance 里确认账户可用、调度已打开`;
  if (error.status === 429) return `${message} —— 上游限流，稍后再试`;
  return message;
}

export async function api(path, options = {}) {
  const headers = { 'Content-Type': 'application/json', ...options.headers };
  if (CLIENT_KEY) headers.Authorization = `Bearer ${CLIENT_KEY}`;
  const res = await fetch(path, { ...options, headers });
  const data = await res.json().catch(() => ({}));
  if (res.status === 401) {
    keyListeners.forEach((handler) => handler());
    const err = new Error('工作台专用 Key 无效或已停用');
    err.status = 401;
    throw err;
  }
  if (!res.ok) {
    const err = new Error((data.error && data.error.message) || data.error || `HTTP ${res.status}`);
    err.status = res.status;
    throw err;
  }
  return data;
}

/** 提示一句话。Semi 的 Toast 是全局的，任何地方都能调 */
export const toast = {
  info: (content) => Toast.info({ content, duration: 2.6 }),
  success: (content) => Toast.success({ content, duration: 2.6 }),
  warning: (content) => Toast.warning({ content, duration: 3.6 }),
  error: (content) => Toast.error({ content, duration: 4 }),
};

/** 复制到剪贴板；浏览器不让用时告诉用户，不假装成功 */
export async function copyText(text, done = '已复制到剪贴板') {
  try {
    await navigator.clipboard.writeText(text);
    toast.success(done);
    return true;
  } catch {
    toast.warning('浏览器没有允许访问剪贴板，请手动选中复制');
    return false;
  }
}

/** 只放行 http(s) 地址：提示词库里的原帖链接、图片地址来自第三方，不能让 javascript: 之类的地址进到 href / src 里 */
export function httpURL(value) {
  return /^https?:\/\/\S+$/i.test(value || '') ? value : '';
}

/* ---------- 记住上次的输入 ----------
   只存界面上的草稿与选择（提示词、参数、选过的模型、筛选条件），不含任何 Key。
   存不下（隐私模式、空间满了）就算了，草稿只是锦上添花。键名与旧版一致，升级后草稿还在 */

const PREFIX = 'cb_image_';

export const store = {
  get(key, fallback) {
    try {
      const raw = localStorage.getItem(PREFIX + key);
      if (raw == null) return fallback;
      try {
        return JSON.parse(raw);
      } catch {
        return raw;
      }
    } catch {
      return fallback;
    }
  },
  set(key, value) {
    try {
      localStorage.setItem(PREFIX + key, typeof value === 'string' ? value : JSON.stringify(value));
    } catch {
      /* 存不下就算了 */
    }
  },
};

/** 字数按字符（不是 UTF-16 码元）算：表情、组合字符都算一个 */
export const countChars = (text) => [...String(text || '')].length;

export const formatBytes = (bytes) => (bytes >= 1024 * 1024 ? `${(bytes / 1024 / 1024).toFixed(1)}MB` : `${Math.max(1, Math.round(bytes / 1024))}KB`);
