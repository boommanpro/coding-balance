// 中间操作区的数据：提示词、生成、结果与历史。
// 一次生成 = 提示词 + 模型参数 + 参考图，异步发给网关的 /api/images/generate（body.async = true）：
// 网关先记一条「生成中」的记录马上返回，生成在后台继续，这边靠轮询 /api/images/history 刷新进度，
// 所以可以连着发好几单，不用等上一张跑完。界面上只存草稿（提示词、参数、选过的模型），刷新页面不丢，里面不含任何 Key

import { api, explain, store as saved, toast } from '../lib/api.js';
import { countChars } from '../lib/api.js';
import { createStore } from '../lib/createStore.js';
import { currentModel, selectModel } from './catalog.js';
import { libraryStore } from './library.js';
import { applySaved, collect, omittedParams, paramsStore } from './params.js';
import { refsCount, refsProblem, refsSerialize, restoreRefs } from './refs.js';

export const studioStore = createStore({
  prompt: '',
  negative: '',
  /** /api/config 的内容；到了才存草稿 */
  config: null,
  gateway: 'checking', // checking | ok | down
  /** 画布上正在显示的那条记录（与历史记录同一个形状） */
  current: null,
  history: [],
  /** 提交请求还在路上（POST 刚发出去）：只拦双击，不拦继续提交下一单 */
  submitting: false,
  /** 还有几条记录在后台生成中（驱动按钮旁的提示与历史条） */
  generating: false,
  /** 最老的一条挂起任务超过 15 秒了：提示语换成「仍在生成中」 */
  slow: false,
  error: '',
});

/* ---------- 草稿 ---------- */

let draftTimer = 0;

/** 只存界面上的草稿（提示词、负面提示词、高级参数），不含任何 Key。存不下就算了 */
function saveDraft() {
  if (!studioStore.get().config) return;
  saved.set('draft', { prompt: studioStore.get().prompt, negative: studioStore.get().negative, params: paramsStore.get().params });
}

export const saveDraftSoon = () => {
  clearTimeout(draftTimer);
  draftTimer = setTimeout(saveDraft, 400);
};

// 高级参数改了也存草稿
paramsStore.subscribe(saveDraftSoon);

/* ---------- 提示词 ---------- */

/** 现在带不带参考图：不少参数带图时不生效 */
export const hasReferences = () => refsCount() > 0;

/** 负面提示词现在发不发得出去：模型支持、且带图时不被忽略 */
export const negativeLive = () => {
  const model = currentModel();
  return !!model && !!model.supportsNegativePrompt && !omittedParams(model, hasReferences()).includes('negative_prompt');
};

/** 填入或追加提示词。negative 一并填上（发得出去时）；source 用在提示里 */
export function setPrompt(text, { mode = 'replace', negative, source = '' } = {}) {
  const body = String(text || '').trim();
  if (!body) return;
  const before = studioStore.get().prompt;
  const prompt = mode === 'append' && before.trim() ? `${before.trim()}\n${body}` : body;
  const patch = { prompt };
  if (negative != null && negativeLive()) patch.negative = negative || libraryStore.get().negativeCommon || '';
  studioStore.set(patch);
  saveDraftSoon();
  if (source) toast.success(`${mode === 'append' ? '已追加' : '已填入'}「${source}」`);
}

/**
 * 模型列表到了之后再恢复草稿：默认参数要先按模型填好，草稿才盖得上去。
 * 只恢复有内容的：空草稿不该盖掉模型的默认参数；
 * 模型列表回来之前用户可能已经写了提示词、点了提示词库：框里已经有内容的也不盖
 */
export function restoreDraft() {
  const draft = saved.get('draft', null);
  const before = studioStore.get();
  // 模型不支持负面提示词时不留
  if (!currentModel() || !currentModel().supportsNegativePrompt) {
    if (before.negative) studioStore.set({ negative: '' });
  }
  if (!draft || typeof draft !== 'object') return;
  const patch = {};
  if (typeof draft.prompt === 'string' && draft.prompt.trim() && !before.prompt.trim()) patch.prompt = draft.prompt;
  if (typeof draft.negative === 'string' && draft.negative.trim() && !before.negative.trim() && negativeLive()) patch.negative = draft.negative;
  if (typeof draft.params === 'string' && draft.params.trim() && draft.params !== '{}') paramsStore.set({ params: draft.params });
  if (patch.prompt || patch.negative) studioStore.set(patch);
}

/* ---------- 生成 ---------- */

function fail(message) {
  studioStore.set({ error: message });
}

/** 上一次提交的签名与时间：只用来拦「同一单连按两次」，不拦换了内容接着发 */
let lastSubmit = { signature: '', at: 0 };

export async function generate() {
  const state = studioStore.get();
  const model = currentModel();
  if (!model) {
    fail('还没有可用的模型：请先在 Coding Balance 里确认账户可用、调度已打开');
    return;
  }
  if (!state.prompt.trim()) {
    fail('请输入提示词：可以自己写，也可以从左侧提示词库挑一条');
    return;
  }
  const issue = refsProblem();
  if (issue) {
    fail(issue);
    return;
  }
  const withRefs = hasReferences();
  const body = collect(model, { hasReferences: withRefs, negative: state.negative });
  if (!body) return;
  body.model = model.ref;
  body.prompt = state.prompt.trim();
  if (withRefs) body.images = refsSerialize();
  // 异步提交：网关先记一条「生成中」的记录马上返回，生成在后台慢慢跑；
  // 这边接着改提示词、发下一单都不用等，进度靠下面的轮询刷新
  body.async = true;

  // 只拦「同一单连按两次」（双击、双按 ⌘↩ 会重复扣费）；换了提示词的下一单随时可以发
  const signature = JSON.stringify(body);
  if (signature === lastSubmit.signature && Date.now() - lastSubmit.at < 1500) return;

  studioStore.set({ submitting: true, error: '' });
  try {
    const item = await api('/api/images/generate', { method: 'POST', body: JSON.stringify(body) });
    lastSubmit = { signature, at: Date.now() };
    // 排到历史最前面，画布先显示这条挂起的记录
    studioStore.set((previous) => ({
      history: [item, ...previous.history.filter((row) => row.id !== item.id)],
      current: item,
    }));
    syncDerived();
    schedulePoll(0);
  } catch (error) {
    fail(`生成失败：${explain(error)}`);
  } finally {
    studioStore.set({ submitting: false });
  }
}

/* ---------- 后台任务的进度 ---------- */

const POLL_MS = 2000;
let pollTimer = 0;

const isRunning = (item) => item.status === 'running';

/** 同步 generating / slow 这两个派生值；值没变就不触发重画 */
function syncDerived() {
  const state = studioStore.get();
  const running = state.history.filter(isRunning);
  const patch = {};
  const generating = running.length > 0;
  if (state.generating !== generating) patch.generating = generating;
  const oldest = running.reduce((min, item) => Math.min(min, Date.now() - new Date(item.time).getTime()), Infinity);
  const slow = generating && oldest > 15000;
  if (state.slow !== slow) patch.slow = slow;
  if (Object.keys(patch).length) studioStore.set(patch);
}

/** 没有挂起任务就不再轮询；有就过 delay 毫秒后查一遍历史 */
function schedulePoll(delay = POLL_MS) {
  clearTimeout(pollTimer);
  if (!studioStore.get().history.some(isRunning)) return;
  pollTimer = setTimeout(pollHistory, delay);
}

async function pollHistory() {
  const data = await api('/api/images/history').catch(() => null);
  if (!data) {
    // 网关暂时连不上（比如正在重启）：继续等，别把挂起任务丢了
    schedulePoll();
    return;
  }
  const items = data.items || [];
  const previous = new Map(studioStore.get().history.map((item) => [item.id, item]));
  for (const item of items) {
    const before = previous.get(item.id);
    if (!before || !isRunning(before) || isRunning(item)) continue;
    if (item.status === 'failed') toast.error(`生成失败：${item.error || '上游没有说明原因'}`);
    else toast.success('图片生成好了');
  }
  const patch = { history: items };
  // 画布上显示的这条有新进展才换上：内容没变的轮次不动它，免得多图时把用户翻到的第几张重置回去
  const current = studioStore.get().current;
  if (current) {
    const fresh = items.find((item) => item.id === current.id);
    const changed = fresh && (fresh.status !== current.status
      || (fresh.images || []).length !== (current.images || []).length
      || (fresh.error || '') !== (current.error || ''));
    if (changed) patch.current = fresh;
  }
  studioStore.set(patch);
  syncDerived();
  schedulePoll();
}

/** 在画布上显示一条记录（刚生成的，或历史里的） */
export function showResult(item) {
  studioStore.set({ current: item });
}

/* ---------- 历史 ---------- */

export async function loadHistory() {
  const data = await api('/api/images/history').catch(() => null);
  if (!data) return;
  studioStore.set({ history: data.items || [] });
  // 页面刷新前后台还有任务在跑：接上轮询，好了继续报
  syncDerived();
  schedulePoll(0);
}

/** 用一条历史记录回填界面：提示词、参数、参考图 */
export async function refill(item) {
  if (!item) return;
  studioStore.set({ prompt: item.prompt });
  // 模型先换好，再放引用图：宽高比的「跟随首图」要等图回来了才有得选
  if (!selectModel(item.model)) toast.warning('这条记录用的模型现在不在可用列表里，参数按当前模型填');
  await restoreRefs(item.references);
  applySaved(item, currentModel(), hasReferences());
  if (item.negativePrompt != null) studioStore.set({ negative: item.negativePrompt });
  saveDraftSoon();
  showResult(item);
}

export async function deleteHistory(id) {
  try {
    await api(`/api/images/history/${encodeURIComponent(id)}`, { method: 'DELETE' });
  } catch (error) {
    toast.error(explain(error));
  }
  if (studioStore.get().current && studioStore.get().current.id === id) studioStore.set({ current: null });
  await loadHistory();
}

/* ---------- 启动 ---------- */

/** 网关状态与工作台 Key：页面一打开就先看这两样 */
export async function checkGateway() {
  try {
    const config = await api('/api/config');
    studioStore.set({ config, gateway: 'ok' });
  } catch {
    studioStore.set({ gateway: 'down' });
    toast.warning('无法连接网关。请先在 Coding Balance 里打开网关');
  }
}

/** 提示词字数与上限：超出图片模型的上限时提醒 */
export function promptLength() {
  const length = countChars(studioStore.get().prompt);
  const limit = (currentModel() || {}).promptLimit || 0;
  return { length, limit, over: limit > 0 && length > limit };
}
