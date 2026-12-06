// 模型目录。
// 页面只认 /api/images/models 返回的统一能力描述：控件随能力出现与取值；
// 能不能带参考图、最多几张、带图时哪些参数不生效，也都是模型说的，这里不写死任何一家的情况

import { api, explain, store as saved } from '../lib/api.js';
import { createStore, useStore } from '../lib/createStore.js';
import { applyModel } from './params.js';

export const catalogStore = createStore({
  models: [],
  providers: [],
  /** 选中的模型的 ref */
  model: '',
  status: 'idle', // idle | loading | ready | error
  error: '',
});

export const currentModel = () => catalogStore.get().models.find((entry) => entry.ref === catalogStore.get().model) || null;

/** 组件里用的「当前模型」：选中的变了才重画 */
export function useCurrentModel() {
  const ref = useStore(catalogStore, (state) => state.model);
  return useStore(catalogStore, (state) => state.models.find((entry) => entry.ref === ref) || null);
}

export function providerName(id) {
  const entry = catalogStore.get().providers.find((provider) => provider.provider === id);
  return entry ? entry.displayName : id;
}

/** 模型声明的引用图能力；没声明是 null */
export const refCapability = (model = currentModel()) => (model && model.references) || null;

/** 模型明确说不支持才是 false；没声明的交给上游判断 */
export function supportsReferences(model) {
  const capability = model && model.references;
  return !capability || capability.limit > 0;
}

/** 最适合带图的那个模型：优先同一家的，其次推荐的 */
export function bestModelForReferences() {
  const { models, model } = catalogStore.get();
  const current = models.find((entry) => entry.ref === model) || null;
  const usable = models.filter((entry) => !entry.offline && entry.references && entry.references.limit > 0);
  const rank = (entry) =>
    (current && entry.provider === current.provider ? 2 : 0) + (entry.recommended ? 1 : 0) + Math.min(1, entry.references.limit / 10);
  return usable.sort((a, b) => rank(b) - rank(a))[0] || null;
}

/** 换一个模型；控件跟着变。模型不在可用列表里时返回 false，什么都不动 */
export function selectModel(ref) {
  if (!catalogStore.get().models.some((entry) => entry.ref === ref)) return false;
  catalogStore.set({ model: ref });
  saved.set('model', ref);
  applyModel(currentModel());
  return true;
}

export async function loadModels() {
  catalogStore.set({ status: 'loading' });
  try {
    const { models, providers } = await api('/api/images/models');
    const usable = (models || []).filter((entry) => !entry.offline);
    const last = saved.get('model', '');
    const remembered = typeof last === 'string' ? usable.find((entry) => entry.ref === last) : null;
    const picked = remembered || usable.find((entry) => entry.recommended) || usable[0] || null;
    catalogStore.set({ models: usable, providers: providers || [], model: picked ? picked.ref : '', status: 'ready', error: '' });
    if (picked) {
      saved.set('model', picked.ref);
      applyModel(picked);
    }
    return { models: usable, providers: providers || [] };
  } catch (error) {
    catalogStore.set({ status: 'error', error: explain(error) });
    return null;
  }
}

/** 模型下拉框的选项：按供应商分组 */
export function modelOptions() {
  const { models = [], providers = [] } = catalogStore.get();
  const groups = new Map();
  for (const model of models) {
    if (!groups.has(model.provider)) groups.set(model.provider, []);
    groups.get(model.provider).push(model);
  }
  return [...groups].map(([id, list]) => {
    const provider = providers.find((entry) => entry.provider === id);
    return {
      label: provider ? provider.displayName : id,
      children: list.map((model) => {
        const takesImages = model.references && model.references.limit > 0;
        return {
          value: model.ref,
          label: `${model.name || model.model}${model.recommended ? ' ★' : ''}${takesImages ? ' · 可带参考图' : ''}`,
        };
      }),
    };
  });
}

/** 模型的一句话说明 */
export function describe(model) {
  const info = [`${providerName(model.provider)} · ${model.model}`];
  if (model.traits && model.traits.length) info.push(`特性：${model.traits.join(' / ')}`);
  if (model.pricing) info.push(model.pricing);
  const capability = model.references;
  if (!capability) return info;
  if (capability.limit <= 0) return [...info, '参考图：不支持'];
  info.push(
    `参考图：最多 ${capability.limit} 张${capability.via ? `（由 ${capability.via} 承接）` : ''}${capability.autoAspect ? '，比例可跟随首图' : ''}${
      capability.strength ? '，可逐张调参考强度' : ''
    }`,
  );
  return info;
}
