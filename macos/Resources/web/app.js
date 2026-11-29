// Coding Balance 生图工作台
//
// 页面只认网关返回的统一模型（/api/images/models），不出现任何一家供应商的字段：
// 控件随模型的「能力描述」出现，供应商特有的参数放进「高级参数」原样交给网关。
// 鉴权用 Coding Balance 自动提供的「本地工作台」专用 Key：网关返回这份文档时写在 <meta name="coding-balance-key"> 里，
// 页面直接读出来用，不需要用户填写，也不往浏览器里存任何东西。真实的上游凭据始终留在 Coding Balance 的钥匙串里。

const $ = (sel) => document.querySelector(sel);
const $$ = (sel) => [...document.querySelectorAll(sel)];

const STORAGE = { model: 'cb_image_model' };

/** 网关注入的工作台专用 Key；专用 Key 被停用或删除时为空串 */
const CLIENT_KEY = (document.querySelector('meta[name="coding-balance-key"]') || {}).content || '';

const state = {
  config: null,
  models: [],
  providers: [],
  prompts: [],
  categories: [],
  category: 'all',
  negativeCommon: '',
  apiKey: CLIENT_KEY.trim(),
  current: { images: [], format: 'png', id: '' },
  /** 上一次预填进「高级参数」的默认参数原文，用来判断用户有没有改过 */
  lastDefaults: '',
};

/* ---------- 工具 ---------- */

function toast(msg, ms = 2600) {
  const el = $('#toast');
  el.textContent = msg;
  el.classList.remove('hidden');
  clearTimeout(el._t);
  el._t = setTimeout(() => el.classList.add('hidden'), ms);
}

function escapeHTML(value) {
  return String(value ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

function show(sel, visible) {
  $(sel).classList.toggle('hidden', !visible);
}

function setBadge(id, text, kind) {
  const el = $(id);
  el.textContent = text;
  el.className = 'badge ' + kind;
}

/** 调网关的接口。401 说明工作台专用 Key 被停用或删除了，在页面顶部提示怎么恢复 */
async function api(path, options = {}) {
  const headers = { 'Content-Type': 'application/json', ...(options.headers || {}) };
  if (state.apiKey) headers['Authorization'] = `Bearer ${state.apiKey}`;
  const res = await fetch(path, { ...options, headers });
  const data = await res.json().catch(() => ({}));
  if (res.status === 401) {
    showKeyError();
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

function currentModel() {
  return state.models.find((m) => m.ref === $('#model').value) || null;
}

function providerName(id) {
  const entry = state.providers.find((p) => p.provider === id);
  return entry ? entry.displayName : id;
}

function extOf(format) {
  return format === 'jpeg' ? 'jpg' : format;
}

/** 请求失败时给用户的提示：把网关的状态码翻成人话 */
function explain(error) {
  const message = error.message || String(error);
  if (error.status === 402) return `${message} —— 上游账户余额不足`;
  if (error.status === 503) return `${message} —— 请在 Coding Balance 里确认账户可用、调度已打开`;
  if (error.status === 429) return `${message} —— 上游限流，稍后再试`;
  return message;
}

/* ---------- 初始化 ---------- */

async function init() {
  bindEvents();
  setBadge('#badge-key', 'Key:' + (state.apiKey ? '工作台专用' : '未就绪'), state.apiKey ? 'ok' : 'warn');
  try {
    state.config = await api('/api/config');
    setBadge('#badge-gateway', `网关 :${state.config.port}`, 'ok');
  } catch {
    setBadge('#badge-gateway', '网关:未连接', 'warn');
    toast('无法连接网关。请先在 Coding Balance 里打开网关');
  }
  if (!state.apiKey) {
    showKeyError();
    $('#model').innerHTML = '<option value="">工作台专用 Key 未就绪</option>';
    return;
  }
  await Promise.all([loadModels(), loadPrompts(), loadHistory()]);
}

function showKeyError() {
  const box = $('#key-error');
  box.textContent = '工作台专用的 Key 不存在或已被停用：请在 Coding Balance 的「接入」页确认「本地工作台」这把 Key 存在且已打开开关。'
    + '删除了的话，关掉再打开网关会重新创建。';
  box.classList.remove('hidden');
  setBadge('#badge-key', 'Key:未就绪', 'warn');
}

/* ---------- 模型 ---------- */

async function loadModels() {
  const sel = $('#model');
  sel.innerHTML = '<option value="">加载中…</option>';
  try {
    const { models, providers } = await api('/api/images/models');
    state.models = models || [];
    state.providers = providers || [];
    const usable = state.models.filter((m) => !m.offline);
    // 按供应商分组；离线的模型不列出
    const groups = new Map();
    for (const m of usable) {
      if (!groups.has(m.provider)) groups.set(m.provider, []);
      groups.get(m.provider).push(m);
    }
    sel.innerHTML =
      [...groups]
        .map(
          ([id, list]) =>
            `<optgroup label="${escapeHTML(providerName(id))}">` +
            list
              .map((m) => `<option value="${escapeHTML(m.ref)}">${escapeHTML(m.name || m.model)}${m.recommended ? ' ★' : ''}</option>`)
              .join('') +
            '</optgroup>',
        )
        .join('') || '<option value="">无可用模型</option>';

    const last = localStorage.getItem(STORAGE.model);
    if (last && usable.some((m) => m.ref === last)) {
      sel.value = last;
    } else if (usable.some((m) => m.recommended)) {
      sel.value = usable.find((m) => m.recommended).ref; // 没用过的话默认选推荐的模型
    }
    setBadge('#badge-models', `模型:${usable.length}`, usable.length ? 'ok' : 'warn');
    onModelChange();
  } catch (e) {
    sel.innerHTML = '<option value="">加载失败</option>';
    setBadge('#badge-models', '模型:失败', 'warn');
    showError(`模型列表加载失败：${explain(e)}`);
  }
}

function options(values, selected) {
  return values
    .map((v) => `<option value="${escapeHTML(v)}" ${v === selected ? 'selected' : ''}>${escapeHTML(v)}</option>`)
    .join('');
}

/** 控件随模型的能力描述出现与取值 */
function onModelChange() {
  const m = currentModel();
  if (!m) return;
  localStorage.setItem(STORAGE.model, m.ref);
  const sizing = m.sizing || {};
  const mode = sizing.mode || 'freeform';

  show('#size-aspect', mode === 'tiered' || mode === 'aspect');
  show('#resolution-wrap', mode === 'tiered');
  show('#size-pixel', mode === 'pixel');
  show('#size-freeform', mode === 'freeform');
  if (mode === 'tiered' || mode === 'aspect') {
    const aspects = sizing.aspects || [];
    $('#aspect-ratio').innerHTML = options(aspects, sizing.defaultAspect || aspects[0]);
  }
  if (mode === 'tiered') {
    const tiers = sizing.tiers || [];
    $('#resolution').innerHTML = options(tiers, sizing.defaultTier || tiers[0]);
  }
  if (mode === 'pixel') {
    $('#width').value = sizing.defaultWidth || 1024;
    $('#height').value = sizing.defaultHeight || 1024;
    $('#width').min = $('#height').min = sizing.minSide || 1;
    $('#width').max = $('#height').max = sizing.maxSide || 8192;
  }
  $('#size-hint').innerHTML =
    mode === 'pixel'
      ? `边长 ${sizing.minSide}~${sizing.maxSide}，按 ${sizing.divisor} 对齐`
      : mode === 'freeform'
        ? '这家不约束尺寸，交给上游判断'
        : '';
  show('#size-hint', mode === 'pixel' || mode === 'freeform');

  const qualities = m.qualities || [];
  show('#quality-wrap', qualities.length > 0);
  if (qualities.length) $('#quality').innerHTML = options(qualities, qualities.includes('high') ? 'high' : qualities[qualities.length - 1]);

  show('#steps-wrap', !!m.steps);
  if (m.steps) {
    $('#steps').max = m.steps.max;
    $('#steps').value = m.steps.defaultSteps;
    $('#steps-val').textContent = m.steps.defaultSteps;
  }

  // 高级参数：这家明确了能透传哪些键就提示出来；明确不支持就收起
  const passthrough = m.passthroughParams;
  show('#params-wrap', passthrough == null || passthrough.length > 0);
  $('#params-hint').textContent = passthrough == null ? '这家不限制参数，原样交给上游' : `可用的键：${passthrough.join(', ')}`;
  // 适配器建议的默认参数预填进来（用户看得到、改得了）；用户已经自己写过内容就不动
  const defaults = m.defaultParams && Object.keys(m.defaultParams).length ? JSON.stringify(m.defaultParams) : '';
  const current = $('#params').value.trim();
  if (current === '' || current === '{}' || current === state.lastDefaults) {
    $('#params').value = defaults;
  }
  state.lastDefaults = defaults;

  show('#seed-wrap', !!m.supportsSeed);
  show('#neg-row', !!m.supportsNegativePrompt);
  $('#variants').innerHTML = Array.from({ length: m.maxVariants || 1 }, (_, i) => i + 1)
    .map((n) => `<option value="${n}">${n} 张</option>`)
    .join('');

  const info = [`${providerName(m.provider)} · ${m.model}`];
  if (m.traits && m.traits.length) info.push(`特性：${m.traits.join(' / ')}`);
  if (m.pricing) info.push(m.pricing);
  $('#model-info').innerHTML = info.map((s) => `· ${escapeHTML(s)}`).join('<br>');
}

/* ---------- 提示词库 ---------- */

async function loadPrompts() {
  const data = await api('/api/images/prompts').catch(() => ({ categories: [], items: [] }));
  state.prompts = data.items || [];
  state.categories = data.categories || [];
  if (data.negativeCommon) state.negativeCommon = data.negativeCommon;
  renderCats();
  renderPrompts();
}

function renderCats() {
  const cats = [{ id: 'all', name: '全部' }, ...state.categories];
  $('#cats').innerHTML = cats
    .map((c) => `<span class="cat ${state.category === c.id ? 'active' : ''}" data-cat="${escapeHTML(c.id)}">${escapeHTML(c.name)}</span>`)
    .join('');
  $$('.cat').forEach((el) =>
    el.addEventListener('click', () => {
      state.category = el.dataset.cat;
      renderCats();
      renderPrompts();
    }),
  );
}

function renderPrompts() {
  const q = $('#prompt-search').value.trim().toLowerCase();
  const catName = (id) => (state.categories.find((c) => c.id === id) || {}).name || id;
  const list = state.prompts.filter((p) => {
    if (state.category !== 'all' && p.category !== state.category) return false;
    if (!q) return true;
    return (
      p.title.toLowerCase().includes(q) ||
      p.prompt.toLowerCase().includes(q) ||
      (p.tags || []).some((t) => t.toLowerCase().includes(q))
    );
  });

  $('#prompt-list').innerHTML =
    list
      .map(
        (p) => `
    <div class="prompt-card">
      <div class="t">
        <span class="title">${escapeHTML(p.title)}</span>
        <span class="muted">${escapeHTML(catName(p.category))}</span>
      </div>
      <div class="p">${escapeHTML(p.prompt)}</div>
      <div class="ops">
        <button class="btn link" data-use="${escapeHTML(p.id)}">使用</button>
        <button class="btn link" data-append="${escapeHTML(p.id)}">追加</button>
        <button class="btn link" data-copy="${escapeHTML(p.id)}">复制</button>
        ${p.category === 'custom' ? `<button class="btn link" data-del="${escapeHTML(p.id)}" style="color:var(--danger)">删除</button>` : ''}
      </div>
    </div>`,
      )
      .join('') || '<div class="muted" style="padding:12px 4px">没有匹配的提示词</div>';

  const find = (attr) => (el) => state.prompts.find((x) => x.id === el.dataset[attr]);
  $$('#prompt-list [data-use]').forEach((b) =>
    b.addEventListener('click', () => {
      const p = find('use')(b);
      $('#prompt').value = p.prompt;
      if (!$('#neg-row').classList.contains('hidden')) $('#negative').value = p.negative || state.negativeCommon;
      toast(`已填入「${p.title}」`);
    }),
  );
  $$('#prompt-list [data-append]').forEach((b) =>
    b.addEventListener('click', () => {
      const p = find('append')(b);
      const cur = $('#prompt').value.trim();
      $('#prompt').value = cur ? `${cur}, ${p.prompt}` : p.prompt;
      toast('已追加到提示词末尾');
    }),
  );
  $$('#prompt-list [data-copy]').forEach((b) =>
    b.addEventListener('click', () => {
      navigator.clipboard.writeText(find('copy')(b).prompt).then(() => toast('已复制到剪贴板'));
    }),
  );
  $$('#prompt-list [data-del]').forEach((b) =>
    b.addEventListener('click', async () => {
      await api(`/api/images/prompts/${encodeURIComponent(b.dataset.del)}`, { method: 'DELETE' }).catch((e) => toast(explain(e)));
      loadPrompts();
    }),
  );
}

/* ---------- 生成 ---------- */

let generating = false;

/** 把界面上的参数收成网关的统一请求 */
function collectRequest() {
  const m = currentModel();
  const prompt = $('#prompt').value.trim();
  if (!m) {
    toast('请先选择模型（或检查客户端 Key）');
    return null;
  }
  if (!prompt) {
    toast('请输入提示词');
    return null;
  }
  const body = { model: m.ref, prompt, n: Number($('#variants').value), format: $('#format').value };
  const mode = (m.sizing || {}).mode || 'freeform';
  if (mode === 'tiered') {
    body.aspect_ratio = $('#aspect-ratio').value;
    body.resolution = $('#resolution').value;
  } else if (mode === 'aspect') {
    body.aspect_ratio = $('#aspect-ratio').value;
  } else if (mode === 'pixel') {
    body.width = Number($('#width').value);
    body.height = Number($('#height').value);
  } else {
    const match = $('#size-text').value.trim().toLowerCase().match(/^(\d+)\s*x\s*(\d+)$/);
    if (match) {
      body.width = Number(match[1]);
      body.height = Number(match[2]);
    }
  }
  if (!$('#quality-wrap').classList.contains('hidden')) body.quality = $('#quality').value;
  if (!$('#neg-row').classList.contains('hidden')) body.negative_prompt = $('#negative').value.trim();
  if (!$('#seed-wrap').classList.contains('hidden') && $('#seed').value !== '') body.seed = Number($('#seed').value);
  if (!$('#params-wrap').classList.contains('hidden')) {
    const text = $('#params').value.trim();
    if (text && text !== '{}') {
      let params;
      try {
        params = JSON.parse(text);
      } catch {
        toast('高级参数不是合法的 JSON');
        return null;
      }
      if (!params || typeof params !== 'object' || Array.isArray(params)) {
        toast('高级参数要写成 JSON 对象');
        return null;
      }
      // 采样步数滑块的值以滑块为准
      if (!$('#steps-wrap').classList.contains('hidden')) params.steps = Number($('#steps').value);
      body.params = params;
    } else if (!$('#steps-wrap').classList.contains('hidden')) {
      body.params = { steps: Number($('#steps').value) };
    }
  }
  return body;
}

async function generate() {
  if (generating) return;
  const body = collectRequest();
  if (!body) return;
  hideError();

  generating = true;
  $('#btn-generate').disabled = true;
  $('#loading').classList.remove('hidden');
  $('#result').classList.add('hidden');
  const timer = setTimeout(() => ($('#loading-text').textContent = '仍在生成中，4K / 多张 / 高峰期会更久，请稍候…'), 15000);

  try {
    const item = await api('/api/images/generate', { method: 'POST', body: JSON.stringify(body) });
    state.current = { images: item.images, format: item.format, id: item.id };
    showResult(item);
    await loadHistory();
  } catch (e) {
    showError(`生成失败：${explain(e)}`);
  } finally {
    generating = false;
    $('#btn-generate').disabled = false;
    $('#loading').classList.add('hidden');
    $('#loading-text').textContent = '正在生成，通常需要 5~30 秒…';
    clearTimeout(timer);
  }
}

function sizeText(item) {
  if (item.width && item.height) return `${item.width}×${item.height}`;
  return (item.aspectRatio || '') + (item.resolution ? ` ${item.resolution}` : '');
}

function showResult(item) {
  const first = item.images && item.images[0];
  if (!first) {
    $('#result-meta').textContent = `已生成 ${item.files.length} 张，保存在：${item.files[0]}`;
    $('#result-img').removeAttribute('src');
    $('#btn-download').removeAttribute('href');
  } else {
    $('#result-img').src = first;
    $('#btn-download').href = first;
    $('#btn-download').download = `image-${item.id}.${extOf(item.format)}`;
  }

  const parts = [item.model];
  const size = sizeText(item);
  if (size) parts.push(size);
  if (item.quality) parts.push(item.quality);
  if (item.count > 1) parts.push(`${item.count} 张`);
  if (item.inferenceMs) parts.push(`耗时 ${(item.inferenceMs / 1000).toFixed(1)}s`);
  $('#result-meta').textContent = parts.join(' · ');

  const thumbs = $('#result-thumbs');
  if (item.images && item.images.length > 1) {
    thumbs.classList.remove('hidden');
    thumbs.innerHTML = item.images
      .map((u, i) => `<img src="${escapeHTML(u)}" data-i="${i}" class="${i === 0 ? 'active' : ''}" alt="第${i + 1}张" loading="lazy" />`)
      .join('');
    $$('#result-thumbs img').forEach((img) =>
      img.addEventListener('click', () => {
        $$('#result-thumbs img').forEach((x) => x.classList.remove('active'));
        img.classList.add('active');
        $('#result-img').src = img.src;
        $('#btn-download').href = img.src;
      }),
    );
  } else {
    thumbs.classList.add('hidden');
  }
  $('#result').classList.remove('hidden');
}

function showError(message) {
  const box = $('#error');
  box.textContent = message;
  box.classList.remove('hidden');
}

function hideError() {
  $('#error').classList.add('hidden');
}

/* ---------- 历史 ---------- */

async function loadHistory() {
  const { items } = await api('/api/images/history').catch(() => ({ items: [] }));
  $('#history').innerHTML =
    (items || [])
      .map((it) => {
        const thumb = it.images && it.images[0];
        const image = thumb
          ? `<img src="${escapeHTML(thumb)}" loading="lazy" alt="" title="${escapeHTML(it.prompt.slice(0, 80))}" />`
          : `<div class="noimage" title="文件保存在其他目录">${escapeHTML(it.files[0] || '')}</div>`;
        return `
    <div class="h-item" data-id="${escapeHTML(it.id)}" title="${escapeHTML(it.prompt.slice(0, 120))}">
      ${image}
      ${it.count > 1 ? `<span class="multi">×${it.count}</span>` : ''}
      <button class="del" data-del="${escapeHTML(it.id)}" title="删除">✕</button>
      <div class="cap">${escapeHTML(it.model)}${sizeText(it) ? ' · ' + escapeHTML(sizeText(it)) : ''}</div>
    </div>`;
      })
      .join('') || '<div class="muted">暂无历史记录</div>';

  $$('#history .h-item').forEach((el) =>
    el.addEventListener('click', async (e) => {
      if (e.target.dataset.del) return;
      const { items } = await api('/api/images/history').catch(() => ({ items: [] }));
      refill((items || []).find((x) => x.id === el.dataset.id));
    }),
  );
  $$('#history .del').forEach((b) =>
    b.addEventListener('click', async (e) => {
      e.stopPropagation();
      await api(`/api/images/history/${encodeURIComponent(b.dataset.del)}`, { method: 'DELETE' }).catch(() => {});
      loadHistory();
    }),
  );
}

/** 用一条历史记录回填界面参数 */
function refill(it) {
  if (!it) return;
  $('#prompt').value = it.prompt;
  $('#negative').value = it.negativePrompt || '';
  if (state.models.some((m) => m.ref === it.model)) $('#model').value = it.model;
  onModelChange();
  if (it.aspectRatio) $('#aspect-ratio').value = it.aspectRatio;
  if (it.resolution) $('#resolution').value = it.resolution;
  if (it.width) $('#width').value = it.width;
  if (it.height) $('#height').value = it.height;
  if (it.quality) $('#quality').value = it.quality;
  $('#seed').value = it.seed == null ? '' : it.seed;
  $('#params').value = it.paramsJSON || '';
  const m = currentModel();
  if (m && m.steps && it.paramsJSON) {
    try {
      const steps = JSON.parse(it.paramsJSON).steps;
      if (steps) {
        $('#steps').value = steps;
        $('#steps-val').textContent = steps;
      }
    } catch {}
  }
  showResult(it);
  window.scrollTo({ top: 0, behavior: 'smooth' });
}

/* ---------- 事件 ---------- */

function bindEvents() {
  $('#btn-generate').addEventListener('click', generate);
  $('#btn-random').addEventListener('click', () => {
    const pool = state.prompts.filter((p) => p.category !== 'custom');
    const p = pool[Math.floor(Math.random() * pool.length)];
    if (p) {
      $('#prompt').value = p.prompt;
      toast(`随机灵感：「${p.title}」`);
    }
  });

  $('#model').addEventListener('change', onModelChange);
  $('#steps').addEventListener('input', (e) => ($('#steps-val').textContent = e.target.value));
  $('#btn-seed-random').addEventListener('click', () => ($('#seed').value = ''));
  $('#prompt-search').addEventListener('input', renderPrompts);

  $('#btn-add-prompt').addEventListener('click', () => $('#dlg-add-prompt').showModal());
  $('#btn-save-prompt').addEventListener('click', async () => {
    const title = $('#np-title').value.trim();
    const prompt = $('#np-prompt').value.trim();
    if (!title || !prompt) {
      toast('标题与提示词必填');
      return;
    }
    await api('/api/images/prompts', {
      method: 'POST',
      body: JSON.stringify({ title, prompt, negative: $('#np-negative').value.trim() }),
    }).catch((e) => toast(explain(e)));
    $('#np-title').value = $('#np-prompt').value = $('#np-negative').value = '';
    state.category = 'custom';
    loadPrompts();
  });

  $('#btn-copy-prompt').addEventListener('click', () => {
    navigator.clipboard.writeText($('#prompt').value).then(() => toast('已复制当前提示词'));
  });
}

init();
