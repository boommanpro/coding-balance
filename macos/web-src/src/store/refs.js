// 参考图：选文件、拖进窗口、直接粘贴、从当前结果或历史记录里取。
// 图先在浏览器里整理好（见 lib/image.js）再交给网关：张数与能力由网关按模型校验，带图的请求由网关切到能带图的接口。
// 界面这边的判断只是为了把话说在前面——模型不支持、张数超了都先拦住并给出路，不会悄悄把图丢掉再去花钱生成

import { httpURL, toast } from '../lib/api.js';
import { createStore } from '../lib/createStore.js';
import { readImage } from '../lib/image.js';
import { bestModelForReferences, currentModel, refCapability, selectModel, supportsReferences } from './catalog.js';
import { paramsStore, sizingMode } from './params.js';

/** items 里每一项：{ id, name, dataURL, bytes, width, height, strength }。strength 为 null 表示没调过，交给上游的默认值 */
export const refsStore = createStore({ items: [], dragging: false, reveal: 0 });

let sequence = 0;
/** 上一次的参考图张数：从 0 变成有，是「刚带上第一张图」 */
let previousCount = 0;
/** 让参考图条滚到眼前：参考图条在一个会滚动的区域里，从结果、历史里加图时它可能在视野外 */
const reveal = () => refsStore.set((state) => ({ reveal: state.reveal + 1 }));

export const refsCount = () => refsStore.get().items.length;

/** 现在带着这些图去生成行不行。行就返回空串，不行返回原因 */
export function refsProblem() {
  const items = refsStore.get().items;
  if (!items.length) return '';
  const model = currentModel();
  const capability = refCapability(model);
  if (capability && capability.limit <= 0) return `当前模型「${model.name || model.model}」不支持参考图。换一个支持的模型，或者删掉参考图再生成。`;
  if (capability && items.length > capability.limit) return `这个模型最多带 ${capability.limit} 张参考图，现在有 ${items.length} 张。`;
  return '';
}

/** 还能再放几张；模型没声明上限时是 Infinity */
export function refsRoom() {
  const capability = refCapability();
  if (!capability) return Infinity;
  return capability.limit <= 0 ? 0 : capability.limit - refsStore.get().items.length;
}

/** 加一张图（内部用，不检查上限）。读不出来的那张单独提示，不影响其余的 */
async function push(file, strength = null) {
  try {
    const image = await readImage(file);
    refsStore.set((state) => ({ items: [...state.items, { id: `r${++sequence}`, ...image, strength }] }));
    return true;
  } catch (error) {
    toast.error(error.message);
    return false;
  }
}

function changed() {
  const count = refsStore.get().items.length;
  const capability = refCapability();
  const mode = sizingMode(currentModel());
  // 刚带上第一张图、而承接的模型支持时，比例默认跟着首图走：改图大多数时候不想变形。之后用户改了比例就不再动
  if (previousCount === 0 && count > 0 && capability && capability.autoAspect && (mode === 'tiered' || mode === 'aspect')) {
    paramsStore.set({ aspectRatio: 'auto' });
  }
  previousCount = count;
}

/** show：加完让参考图条滚到眼前（拖进窗口、粘贴进来时用；在参考图条上自己选的文件不用） */
export async function addFiles(fileList, { show = false } = {}) {
  const files = [...fileList].filter(Boolean);
  if (!files.length) return 0;
  if (!supportsReferences(currentModel())) {
    toast.warning('当前模型不支持参考图，先换一个支持的模型');
    return 0;
  }
  const allowed = refsRoom();
  if (files.length > allowed) {
    toast.warning(`这个模型最多带 ${refCapability().limit} 张参考图，还能再加 ${allowed} 张`);
  }
  let added = 0;
  for (const file of files.slice(0, allowed)) {
    if (await push(file)) added++;
  }
  if (added || files.length > allowed) changed();
  if (added && show) reveal();
  return added;
}

/**
 * 从地址取图：当前结果、历史记录里的引用图（站内的 /images/…）。
 * 历史里的引用图也可能是当初用网址传进来的外部地址，那就照样去取，取不取得到由浏览器的同源规则决定
 */
export async function addFromURL(url, { name = '', strength = null } = {}) {
  const target = typeof url === 'string' && (url.startsWith('/images/') || httpURL(url)) ? url : '';
  if (!target) return false;
  if (!supportsReferences(currentModel()) || refsRoom() <= 0) {
    toast.warning(`这个模型最多带 ${refCapability().limit} 张参考图`);
    return false;
  }
  try {
    const response = await fetch(target);
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const blob = await response.blob();
    // 有的服务器不报图片类型（只说 application/octet-stream）：按地址的后缀认，认不出来再用服务器报的
    const path = decodeURIComponent(target.split('?')[0]);
    const ext = (path.match(/\.(png|jpe?g|webp|gif|bmp)$/i) || [])[1];
    const type = blob.type.startsWith('image/') ? blob.type : ext ? `image/${ext.toLowerCase().replace(/^jpg$/, 'jpeg')}` : blob.type;
    const fileName = name || path.split('/').pop() || 'image';
    const file = new File([blob], /\.[a-z0-9]{2,5}$/i.test(fileName) ? fileName : `${fileName}.${ext || 'img'}`, { type });
    const ok = await push(file, strength);
    changed();
    if (ok) {
      reveal();
      const limit = (refCapability() || {}).limit;
      toast.success(`已用作参考图${limit ? `（${refsCount()} / ${limit}）` : ''}`);
    }
    return ok;
  } catch (error) {
    toast.error(`取不到这张图：${error.message}`);
    return false;
  }
}

/** 用一条历史记录里的引用图替换现在的 */
export async function restoreRefs(records) {
  refsStore.set({ items: [] });
  for (const record of records || []) {
    if (record && record.image) await addFromURL(record.image, { strength: record.strength ?? null });
  }
  changed();
}

export function removeRef(id) {
  refsStore.set((state) => ({ items: state.items.filter((item) => item.id !== id) }));
  changed();
}

export function clearRefs() {
  refsStore.set({ items: [] });
  changed();
}

/** 超出上限时的一键修正：只留最前面的几张（第一张是底图，优先保留） */
export function keepFirstRefs(limit) {
  refsStore.set((state) => ({ items: state.items.slice(0, limit) }));
  changed();
}

export function moveRef(id, offset) {
  refsStore.set((state) => {
    const index = state.items.findIndex((item) => item.id === id);
    const target = index + offset;
    if (index < 0 || target < 0 || target >= state.items.length) return state;
    const items = [...state.items];
    [items[index], items[target]] = [items[target], items[index]];
    return { ...state, items };
  });
}

/** 逐张的参考强度。只有模型声明支持时才有 */
export function setStrength(id, value) {
  refsStore.set((state) => ({ items: state.items.map((item) => (item.id === id ? { ...item, strength: value } : item)) }));
}

/** 给请求体用的写法：与 HTTP 接口、MCP 的 images 参数一致 */
export const refsSerialize = () =>
  refsStore.get().items.map((item) => ({ image: item.dataURL, ...(item.strength == null ? {} : { strength: item.strength }) }));

/** 换成最适合带图的模型 */
export function switchToSupported() {
  const best = bestModelForReferences();
  if (!best) {
    toast.warning('现在没有能带参考图的模型：请确认账户可用、调度已打开');
    return;
  }
  selectModel(best.ref);
  toast.success(`已切换到 ${best.name || best.model}`);
}
