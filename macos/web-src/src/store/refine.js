// 提示词的二次优化（文生文）：把一条提示词交给对话模型，按用户选的方向产出一条新提示词，不涉及图片。
// 最常用的方向是「套用风格，嵌入指定内容」：把提示词库里的一条案例当作风格与结构的模板，画面内容换成自己指定的。
// 方向、指定内容、用哪个模型都由用户挑；每一轮的结果留成一个版本，可以接着改、也可以手改，满意再填回提示词框。
// 请求发给网关自己的对话通道（/api/images/refine）：只支持指定的两个对话模型，走同一套调度与记账，每优化一次计费一次

import { api, explain, store as saved, toast } from '../lib/api.js';
import { createStore } from '../lib/createStore.js';
import { currentModel } from './catalog.js';
import { setPrompt, studioStore } from './studio.js';

/** 套用风格：面板默认的方向 */
export const EMBED = 'embed';

/** 各方向给输入框的示例：只给最需要解释的两个方向，其余用通用的一句话 */
const NOTE_EXAMPLES = {
  embed: '要画的是什么？比如：深海生物图鉴，主角是大王乌贼，标题写「大王乌贼」',
  custom: '写上你的优化要求，比如：改成雨夜的街道，霓虹灯在湿地面上的反光',
};

export const refineStore = createStore({
  /** 这一轮优化的起点：提示词框里的内容，或提示词详情里的一条案例 */
  base: '',
  source: '提示词框里的内容',
  direction: EMBED,
  directions: [],
  /** 其余方向是否展开。选中的不是套用风格时始终展开，不然看不到选中的那个 */
  moreOpen: false,
  /** 每个方向自己的备注：套用风格写的指定内容，不该变成另一个方向的补充要求 */
  notes: {},
  models: [],
  defaultModel: '',
  model: '',
  /** 两个模型都不在账户目录里时，网关给出的说明 */
  unavailable: '',
  /** 每一轮的结果，按先后排 */
  versions: [],
  /** 选中的版本 id；'base' 表示在看原文 */
  selected: 'base',
  busy: false,
  error: '',
  loadError: '',
  /** 「优化设置」折叠块开没开：跑出结果后自动折叠，把空间让给结果 */
  configOpen: true,
  /** 每次打开换一个：打开后迟到的结果不属于这一轮，丢弃 */
  session: 0,
  /** 数字变了就把焦点放回备注输入框（缺内容跑不起来的时候） */
  focusNoteTick: 0,
});

let sequence = 0;

/** 可选项（方向与模型）的缓存 */
let options = null;
let loadedAt = 0;

const SYMBOL = { usd: '$', cny: '¥' };
export const count = (text) => [...String(text || '')].length;
/** 价格写在模型名后面：没有登记的用 — */
export const money = (value, currency) => (value == null ? '—' : `${SYMBOL[currency] || ''}${Number(value)}`);
export const selectedVersion = () => refineStore.get().versions.find((version) => version.id === refineStore.get().selected) || null;
export const directionOf = (id) => refineStore.get().directions.find((direction) => direction.id === id) || null;
/** 「套用风格，嵌入指定内容」在界面上叫「套用风格」：名字取逗号前的一半 */
export const shortName = (direction) => (direction ? String(direction.name).split('，')[0] : '') || '';
/** 当前方向下备注输入框里的文字 */
export const noteText = () => refineStore.get().notes[refineStore.get().direction] || '';
export const notePlaceholder = () => {
  const direction = directionOf(refineStore.get().direction);
  return (direction && NOTE_EXAMPLES[direction.id]) || '比如：保留画面里的文字、不要出现人物';
};

export function priceText(model) {
  if (model.codingPlan) return ' · 套餐内';
  return model.priceIn != null ? ` · ${money(model.priceIn, model.currency)}/${money(model.priceOut, model.currency)}` : '';
}

/** 打开面板。text 是这次优化的起点，source 用在标题下说明它从哪来。
 *  每次打开都从「套用风格」开始：它是最常用的；备注也重新写 */
export async function openRefine({ text = '', source = '提示词框里的内容' } = {}) {
  const state = refineStore.get();
  refineStore.set({
    session: state.session + 1,
    base: String(text || '').trim(),
    source,
    versions: [],
    selected: 'base',
    busy: false,
    error: '',
    direction: EMBED,
    moreOpen: false,
    notes: {},
    configOpen: true,
  });
  // 可选项没取过、放了超过 5 分钟或上次没取到：现在取。取到之前先用上次的清单画出来
  if (!options || !state.models.length || Date.now() - loadedAt > 5 * 60_000) await loadOptions();
  if (refineStore.get().source !== source || refineStore.get().session !== state.session + 1) return;
  syncModel();
}

/** 取可选的方向与模型。取失败时留着上次的清单，只记下说明 */
async function loadOptions() {
  try {
    options = await api('/api/images/refine/options');
    loadedAt = Date.now();
    const patch = {
      loadError: '',
      directions: options.directions || [],
      models: options.models || [],
      defaultModel: options.default || '',
      unavailable: options.unavailable || '',
    };
    if (!patch.directions.some((direction) => direction.id === refineStore.get().direction)) {
      patch.direction = (patch.directions[0] || {}).id || EMBED;
    }
    refineStore.set(patch);
  } catch (error) {
    const patch = { loadError: explain(error) };
    if (!refineStore.get().directions.length) patch.directions = (options && options.directions) || [];
    refineStore.set(patch);
  }
}

/** 选中的模型：记住的选择还在清单里就沿用，不然用网关默认的，再不行用排在前面的 */
function syncModel() {
  const state = refineStore.get();
  const remembered = saved.get('refineModel', '');
  const refs = state.models.map((model) => model.ref);
  const model = refs.includes(remembered) ? remembered : refs.includes(state.defaultModel) ? state.defaultModel : refs[0] || '';
  refineStore.set({ model });
}

/** 这一轮的起点：选中的那一版（包括手改过的内容），看的是原文就用原文 */
export function inputText() {
  const current = selectedVersion();
  return current ? current.prompt.trim() : refineStore.get().base;
}

/** 换一个方向。备注跟着方向走：每个方向的备注各记各的，输入框里换成新方向自己的 */
export function setDirection(id) {
  const state = refineStore.get();
  if (state.busy || id === state.direction) return;
  refineStore.set({ direction: id, error: '' });
}

export function toggleMore() {
  if (refineStore.get().busy) return;
  refineStore.set((state) => ({ moreOpen: !state.moreOpen }));
}

/** 往输入框里填备注，同时记到当前方向名下 */
export function setNote(text) {
  const state = refineStore.get();
  refineStore.set({ notes: { ...state.notes, [state.direction]: text }, ...(state.error ? { error: '' } : {}) });
}

/** 把提示词框里现在的内容当作指定内容，套进这条的风格 */
export function usePrompt() {
  setNote(studioStore.get().prompt.trim());
  refineStore.set((state) => ({ focusNoteTick: state.focusNoteTick + 1 }));
}

export function setRefineModel(ref) {
  saved.set('refineModel', ref);
  refineStore.set({ model: ref });
}

/** 开始一轮优化。入口把 ⌘↩ 也交给这里：面板开着时它盖住了提示词框 */
export async function run() {
  const state = refineStore.get();
  if (state.busy) return;
  const input = inputText();
  if (!input) {
    refineStore.set({ error: '没有可优化的内容' });
    return;
  }
  const direction = directionOf(state.direction);
  const note = noteText().trim();
  if (direction && direction.noteRequired && !note) {
    // 把设置展开、报错露出来，焦点回到输入框（由面板完成）
    refineStore.set((before) => ({ error: `「${shortName(direction)}」需要先写${direction.noteLabel || '内容'}`, configOpen: true, focusNoteTick: before.focusNoteTick + 1 }));
    return;
  }
  const token = state.session;
  refineStore.set({ busy: true, error: '' });
  const started = Date.now();
  try {
    const data = await api('/api/images/refine', {
      method: 'POST',
      body: JSON.stringify({ prompt: input, direction: state.direction, note: note || undefined, model: state.model || undefined }),
    });
    // 等结果的时候面板被重新打开了：这个结果不属于新一轮，不留
    if (token !== refineStore.get().session) return;
    if (!data || typeof data.prompt !== 'string' || !data.prompt.trim()) throw new Error('模型没有返回新提示词，请换一个模型再试');
    sequence += 1;
    const id = `v${sequence}`;
    refineStore.set({
      busy: false,
      versions: [
        ...refineStore.get().versions,
        {
          id,
          label: shortName(direction) || state.direction,
          direction: state.direction,
          note,
          model: data.model || '',
          prompt: data.prompt,
          input,
          usage: data.usage || {},
          cost: data.cost || null,
          ms: data.ms || Date.now() - started,
        },
      ],
      selected: id,
      // 结果出来了就把设置折叠起来，整块面板留给结果；要换方向再点开
      configOpen: false,
    });
  } catch (error) {
    if (token === refineStore.get().session) refineStore.set({ busy: false, error: explain(error) });
  }
}

export function selectVersion(id) {
  if (refineStore.get().busy) return;
  refineStore.set({ selected: id });
}

/** 手改也算进这一版：下一轮以改过的内容为基础 */
export function editOutput(text) {
  const { selected } = refineStore.get();
  refineStore.set((state) => ({ versions: state.versions.map((version) => (version.id === selected ? { ...version, prompt: text } : version)) }));
}

export function applyRefine(mode) {
  const text = inputText();
  if (!text) {
    toast.warning('这一版是空的，没什么可填');
    return;
  }
  const current = selectedVersion();
  setPrompt(text, { mode, source: current ? `AI 优化（${current.label}）` : refineStore.get().source });
}

export function dropVersion() {
  const current = selectedVersion();
  if (!current) return;
  refineStore.set((state) => {
    const versions = state.versions.filter((version) => version.id !== current.id);
    const index = state.versions.indexOf(current);
    return { versions, selected: (versions[index - 1] || {}).id || 'base' };
  });
}

/** 现在这一版的字数，与当前图片模型的字数上限比 */
export function lengthNote() {
  const current = selectedVersion();
  const text = current ? current.prompt : refineStore.get().base;
  const length = count(text);
  const limit = (currentModel() || {}).promptLimit || 0;
  return { length, limit, over: limit > 0 && length > limit };
}
