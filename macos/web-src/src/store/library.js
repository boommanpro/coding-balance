// 提示词库的数据：案例（各个开源库）、精选预设、自己添加的，加上收藏。
// 整个库一次取回，搜索、筛选、排序都在浏览器里即时完成（见 lib/search.js）

import { api, explain, store as saved, toast } from '../lib/api.js';
import { createStore } from '../lib/createStore.js';

export const sourceOf = (item) => item.source || 'builtin';

/** 界面上各来源页签的名字；库里没列出的来源用它的全名 */
const TAB_NAMES = { awesome: '案例', builtin: '预设', custom: '我的' };

export const libraryStore = createStore({
  items: [],
  byID: new Map(),
  categories: [],
  sources: [],
  templates: [],
  negativeCommon: '',
  favorites: [],
  favoriteSet: new Set(),
  digest: '',
  /** 库是什么时候导入的、从哪些版本导入的（更新之后给用户看） */
  importedAt: '',
  status: 'loading', // loading | ready | error
  error: '',
  // 筛选条件（关键词不存）
  query: '',
  source: 'all',
  category: 'all',
  favoritesOnly: false,
  mode: 'list', // list | grid
  /** 正在亮一下的那条（随机灵感选中的） */
  flash: '',
});

/** 一次导入或更新的进度：running 为 false 且 result 为 null 时表示没更新过 */
export const libraryUpdateStore = createStore({ running: false, step: '', percent: 0, sources: [], result: null, error: '', finishedAt: '' });

/** 当前来源下用得上的分类 */
export function relevantCategories(source) {
  const all = libraryStore.get().categories;
  if (source === 'all') return all;
  if (source === 'builtin') return all.filter((category) => !category.source && category.id !== 'custom');
  if (source === 'custom') return all.filter((category) => category.id === 'custom');
  return all.filter((category) => category.source === source);
}

export const getCategoryName = (id) => (libraryStore.get().categories.find((category) => category.id === id) || {}).name || id;
export const getPrompt = (id) => libraryStore.get().byID.get(id) || null;
/** 来源在页签上的短名字 */
export const sourceTabName = (source) =>
  TAB_NAMES[source] || (libraryStore.get().sources.find((entry) => entry.id === source) || {}).name || source;

/** 缩略图地址带上库的摘要：库更新后地址跟着变，浏览器不会继续用旧图 */
export const thumbURL = (item) => (item.image ? `${item.image}?v=${encodeURIComponent(libraryStore.get().digest)}` : '');

export async function loadLibrary() {
  try {
    const data = await api('/api/images/prompts');
    const view = saved.get('libraryView', {}) || {};
    const items = data.items || [];
    const favorites = data.favorites || [];
    const present = new Set(items.map(sourceOf));
    // 记住的来源页签已经一条不剩（比如最后一条自己添加的删掉了）就回到「全部」
    let source = view.source ?? 'all';
    const sourceReset = source !== 'all' && !present.has(source);
    if (sourceReset) source = 'all';
    libraryStore.set({
      items,
      byID: new Map(items.map((item) => [item.id, item])),
      categories: data.categories || [],
      sources: data.sources || [],
      templates: data.templates || [],
      negativeCommon: data.negativeCommon || '',
      favorites,
      favoriteSet: new Set(favorites),
      digest: data.digest || '',
      importedAt: data.importedAt || '',
      status: 'ready',
      error: '',
      source,
      category: sourceReset ? 'all' : view.category ?? 'all',
      favoritesOnly: !!view.favorites,
      mode: saved.get('libraryViewMode', 'list') === 'grid' ? 'grid' : 'list',
    });
    // 记住的分类在当前来源下已经不存在时回到「全部」
    const category = libraryStore.get().category;
    if (category !== 'all' && !relevantCategories(source).some((entry) => entry.id === category)) libraryStore.set({ category: 'all' });
    rememberView();
    detailCache.clear();
  } catch (error) {
    libraryStore.set({ status: 'error', error: explain(error) });
  }
}

function rememberView() {
  const { source, category, favoritesOnly } = libraryStore.get();
  saved.set('libraryView', { source, category, favorites: favoritesOnly });
}

/** 换来源或分类 */
export function setLibraryView(patch) {
  libraryStore.set(patch);
  rememberView();
}

export function setLibraryMode(mode) {
  libraryStore.set({ mode });
  saved.set('libraryViewMode', mode);
}

export function resetLibraryView() {
  setLibraryView({ query: '', category: 'all', source: 'all', favoritesOnly: false });
}

/* ---------- 收藏与自己添加的 ---------- */

export async function toggleFavorite(id) {
  const before = libraryStore.get().favorites;
  const on = !libraryStore.get().favoriteSet.has(id);
  const next = on ? [...new Set([...before, id])] : before.filter((value) => value !== id);
  libraryStore.set({ favorites: next, favoriteSet: new Set(next) });
  try {
    const data = await api(`/api/images/prompts/${encodeURIComponent(id)}/favorite`, { method: 'POST', body: JSON.stringify({ on }) });
    if (Array.isArray(data.favorites)) libraryStore.set({ favorites: data.favorites, favoriteSet: new Set(data.favorites) });
  } catch (error) {
    libraryStore.set({ favorites: before, favoriteSet: new Set(before) });
    toast.error(explain(error));
  }
}

/** 删除自己添加的提示词 */
export async function removeCustomPrompt(id) {
  try {
    await api(`/api/images/prompts/${encodeURIComponent(id)}`, { method: 'DELETE' });
  } catch (error) {
    toast.error(explain(error));
    return false;
  }
  toast.success('已删除');
  await loadLibrary();
  return true;
}

/** 存进「我的」，存完重新取一遍库 */
export async function saveCustomPrompt({ title, prompt, negative, tags }) {
  await api('/api/images/prompts', { method: 'POST', body: JSON.stringify({ title, prompt, negative, tags }) });
  toast.success(`已存进「我的」：${title}`);
  await loadLibrary();
  setLibraryView({ source: 'custom', category: 'all', favoritesOnly: false });
}

/** 随机灵感：在案例与预设里挑一条（自己添加的不算）。挑中的在列表里亮一下 */
export function randomPrompt() {
  const pool = libraryStore.get().items.filter((item) => sourceOf(item) !== 'custom');
  const item = pool.length ? pool[Math.floor(Math.random() * pool.length)] : null;
  if (item) flashPrompt(item.id);
  return item;
}

let flashTimer = 0;

/** 让列表里的一条亮一下：随机灵感填入后能看出用的是哪一条 */
export function flashPrompt(id) {
  libraryStore.set({ flash: id });
  clearTimeout(flashTimer);
  flashTimer = setTimeout(() => libraryStore.set({ flash: '' }), 1800);
}

/* ---------- 详情：全文、相似提示词、写法指南 ---------- */

const detailCache = new Map();

/** 取一条的详情。同一次会话里看过的不重复请求 */
export async function promptDetail(id) {
  if (detailCache.has(id)) return detailCache.get(id);
  const data = await api(`/api/images/prompts/${encodeURIComponent(id)}`);
  data.thumb = data.image && !/^https?:/i.test(data.image) ? thumbURL(data) : data.image || '';
  detailCache.set(id, data);
  return data;
}

/* ---------- 原图 ---------- */

const originals = new Map();

/**
 * 一条提示词的原图（列表里的是缩略图）：第一次看时让网关去来源取回并缓存，之后直接用。
 * 这一条没有原图、或者取不回来时抛错，由调用方退回缩略图
 */
export async function originalURL(id) {
  if (originals.has(id)) return originals.get(id);
  const data = await api(`/api/images/prompts/${encodeURIComponent(id)}/original`, { method: 'POST', body: '{}' });
  if (!data || !data.url) throw new Error('这一条没有原图');
  originals.set(id, data.url);
  return data.url;
}

/* ---------- 更新提示词库 ---------- */

const takeUpdate = (status) =>
  libraryUpdateStore.set({
    running: !!status.running,
    step: status.step || '',
    percent: status.percent || 0,
    sources: status.sources || [],
    result: status.result || null,
    error: status.error || '',
    finishedAt: status.finishedAt || '',
  });

/** 网关在后台跑，这里每秒问一次进度，跑完重新取一遍库 */
async function followUpdate(status) {
  for (;;) {
    takeUpdate(status);
    if (!status.running) break;
    await new Promise((resolve) => setTimeout(resolve, 1000));
    status = await api('/api/images/prompts/update');
  }
  await loadLibrary();
  return libraryUpdateStore.get().result;
}

/**
 * 让网关重新从各个来源拉取、导入。哪个来源失败了不影响其余的，失败的记在结果里
 */
export async function updateLibrary() {
  libraryUpdateStore.set({ running: true, step: '正在连接各个来源…', percent: 0, sources: [], result: null, error: '', finishedAt: '' });
  try {
    return await followUpdate(await api('/api/images/prompts/update', { method: 'POST', body: '{}' }));
  } catch (error) {
    libraryUpdateStore.set({ running: false, error: explain(error) });
    throw error;
  }
}

/**
 * 页面打开时对一下进度：刷新了页面、或者上一次是在后台跑完的，弹层里照样显示进度或上次的结果；
 * 网关还在跑就接着跟
 */
export async function syncLibraryUpdate() {
  try {
    const status = await api('/api/images/prompts/update');
    if (status && status.running) await followUpdate(status);
    else takeUpdate(status || {});
  } catch {
    // 这个网关没有这个接口：弹层里只显示库的现状
  }
}

/** ISO 时间写成「2026-12-05 21:40」 */
export function formatTime(iso) {
  const date = new Date(iso);
  if (!iso || Number.isNaN(date.getTime())) return iso || '';
  const pad = (value) => String(value).padStart(2, '0');
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}`;
}
