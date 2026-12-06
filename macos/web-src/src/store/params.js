// 生成参数：尺寸、质量、步数、高级参数、种子、张数、格式。
// 哪些控件出现、取值范围多大，都跟着所选模型的能力描述走（见 catalog.js）；
// 带参考图时不生效的参数不送，免得看错了以为生效

import { toast } from '../lib/api.js';
import { createStore } from '../lib/createStore.js';

export const FORMATS = [
  { value: 'png', label: 'PNG（无损）' },
  { value: 'webp', label: 'WebP（体积小）' },
  { value: 'jpeg', label: 'JPEG（兼容好）' },
];

/** 带参考图时不生效的参数，在界面上的叫法 */
export const OMIT_LABEL = {
  seed: '随机种子',
  negative_prompt: '负面提示词',
  steps: '采样步数',
  cfg_scale: 'cfg_scale',
  style_preset: 'style_preset',
  hide_watermark: 'hide_watermark',
};

/** 尺寸怎么给：按档位（比例 + 分辨率）、只给比例、给定像素、还是不管 */
export const sizingMode = (model) => (model && model.sizing && model.sizing.mode) || 'freeform';

/** 带图时上游会忽略的参数。模型没声明、或者没带图，就是空 */
export const omittedParams = (model, hasReferences) => (hasReferences && model && model.references ? model.references.omits || [] : []);

/** 「高级参数」框收不收：这家明确了能透传哪些键就留着，明确不支持就收起 */
export const showsParams = (model) => !!model && (model.passthroughParams == null || model.passthroughParams.length > 0);

/** 宽高比下拉框里的选项。「跟随首图」只在带图、且承接的模型支持时才有 */
export function aspectOptions(model, hasReferences) {
  const sizing = (model && model.sizing) || {};
  const aspects = (sizing.aspects || []).map((value) => ({ value, label: value }));
  const canAuto = !!model && hasReferences && !!model.references && !!model.references.autoAspect;
  return canAuto ? [{ value: 'auto', label: '跟随首图（auto）' }, ...aspects] : aspects;
}

export const paramsStore = createStore({
  aspectRatio: '',
  resolution: '',
  width: 1024,
  height: 1024,
  sizeText: '',
  quality: '',
  steps: 20,
  params: '',
  seed: '',
  variants: 1,
  format: 'png',
});

/** 上一次预填进「高级参数」的默认参数原文，用来判断用户有没有改过 */
let lastDefaults = '';

/** 换了模型：控件跟着新模型的能力重新出现与取值。尺寸、质量、步数回到这个模型的默认值；
 *  高级参数用户没改过就换成新模型的默认参数；种子、张数、格式留着 */
export function applyModel(model) {
  const sizing = (model && model.sizing) || {};
  const mode = sizingMode(model);
  const before = paramsStore.get();
  const patch = {};
  if (mode === 'tiered' || mode === 'aspect') {
    const aspects = sizing.aspects || [];
    patch.aspectRatio = sizing.defaultAspect || aspects[0] || '';
  }
  if (mode === 'tiered') {
    const tiers = sizing.tiers || [];
    patch.resolution = sizing.defaultTier || tiers[0] || '';
  }
  if (mode === 'pixel') {
    patch.width = sizing.defaultWidth || 1024;
    patch.height = sizing.defaultHeight || 1024;
  }
  const qualities = (model && model.qualities) || [];
  if (qualities.length) patch.quality = qualities.includes('high') ? 'high' : qualities[qualities.length - 1];
  if (model && model.steps) patch.steps = model.steps.defaultSteps;
  const defaults = model && model.defaultParams && Object.keys(model.defaultParams).length ? JSON.stringify(model.defaultParams) : '';
  const current = before.params.trim();
  if (current === '' || current === '{}' || current === lastDefaults) patch.params = defaults;
  lastDefaults = defaults;
  if (model) patch.variants = Math.min(before.variants, model.maxVariants || 1);
  paramsStore.set(patch);
}

/** 把一条历史记录或草稿里的参数填回来。新模型没有的档位不填 */
export function applySaved(saved, model, hasReferences = false) {
  if (!saved || !model) return;
  const patch = {};
  if (saved.aspectRatio && aspectOptions(model, hasReferences).some((option) => option.value === saved.aspectRatio)) patch.aspectRatio = saved.aspectRatio;
  const sizing = model.sizing || {};
  if (saved.resolution && (sizing.tiers || []).includes(saved.resolution)) patch.resolution = saved.resolution;
  if (saved.width) patch.width = saved.width;
  if (saved.height) patch.height = saved.height;
  if (saved.quality && (model.qualities || []).includes(saved.quality)) patch.quality = saved.quality;
  if (saved.seed != null) patch.seed = String(saved.seed);
  if (saved.paramsJSON != null) patch.params = saved.paramsJSON;
  if (model.steps && saved.paramsJSON) {
    try {
      const steps = JSON.parse(saved.paramsJSON).steps;
      if (steps) patch.steps = steps;
    } catch {
      /* 历史里的参数不是 JSON 就不管步数 */
    }
  }
  paramsStore.set(patch);
}

/** 尺寸的说明文字 */
export function sizeHint(model) {
  const mode = sizingMode(model);
  const sizing = (model && model.sizing) || {};
  if (mode === 'pixel') return `边长 ${sizing.minSide}~${sizing.maxSide}，按 ${sizing.divisor} 对齐`;
  if (mode === 'freeform') return '这家不约束尺寸，交给上游判断';
  return '';
}

/** 记录或结果旁边标的尺寸 */
export function sizeText(item) {
  if (item.width && item.height) return `${item.width}×${item.height}`;
  return (item.aspectRatio === 'auto' ? '跟随首图' : item.aspectRatio || '') + (item.resolution ? ` ${item.resolution}` : '');
}

/**
 * 把参数收成网关统一请求里除 prompt、images、model 之外的部分。
 * 高级参数写错了当场提示并返回 null
 */
export function collect(model, { hasReferences = false, negative = '' } = {}) {
  const state = paramsStore.get();
  const body = { n: state.variants, format: state.format };
  const mode = sizingMode(model);
  if (mode === 'tiered') {
    body.aspect_ratio = state.aspectRatio;
    body.resolution = state.resolution;
  } else if (mode === 'aspect') {
    body.aspect_ratio = state.aspectRatio;
  } else if (mode === 'pixel') {
    body.width = Number(state.width);
    body.height = Number(state.height);
  } else {
    const match = state.sizeText.trim().toLowerCase().match(/^(\d+)\s*x\s*(\d+)$/);
    if (match) {
      body.width = Number(match[1]);
      body.height = Number(match[2]);
    }
  }
  // 这个模型没有的、带图时不生效的控件不送
  const omitted = omittedParams(model, hasReferences);
  const live = (key) => !omitted.includes(key);
  if ((model.qualities || []).length) body.quality = state.quality;
  if (model.supportsNegativePrompt && live('negative_prompt')) body.negative_prompt = String(negative || '').trim();
  if (model.supportsSeed && live('seed') && state.seed !== '') body.seed = Number(state.seed);
  if (showsParams(model)) {
    const text = state.params.trim();
    const showSteps = !!model.steps && live('steps');
    if (text && text !== '{}') {
      let params;
      try {
        params = JSON.parse(text);
      } catch {
        toast.error('高级参数不是合法的 JSON');
        return null;
      }
      if (!params || typeof params !== 'object' || Array.isArray(params)) {
        toast.error('高级参数要写成 JSON 对象');
        return null;
      }
      // 采样步数滑块的值以滑块为准
      if (showSteps) params.steps = Number(state.steps);
      body.params = params;
    } else if (showSteps) {
      body.params = { steps: Number(state.steps) };
    }
    // 带图时上游忽略的键不送
    if (hasReferences && body.params && model.references) {
      for (const key of model.references.omits || []) delete body.params[key];
      if (!Object.keys(body.params).length) delete body.params;
    }
  }
  return body;
}
