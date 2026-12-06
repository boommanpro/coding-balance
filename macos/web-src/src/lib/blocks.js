// 把一条提示词拆成能单独修改、删除、调顺序的段落，改完再原样拼回去。
// 这里只做确定的文本处理，不调用任何模型：
//   行结构明显的（逐行写要求、JSON 结构）一行一段；成段的文章按句子分，过长的句子再按逗号拆成短语
//   {argument name="…" default="…"} 是案例作者留的变量，填入时换成用户写的值
//   [中文] / [English] 分段的双语提示词可以只留一种语言

/** 句末标点 */
const SENTENCE_END = '.!?;。；！？';
/** 这些标点后面不空开也是句子的结束（中文不加空格） */
const ALWAYS_CUT = ';。；！？';
/** 成对的引号与括号：里面的逗号、句号不算分隔 */
const CLOSERS = { '"': '"', '“': '”', '「': '」', '『': '』', '【': '】' };
/** 后面的点号不是句末的缩写 */
const ABBREVIATIONS = new Set(['dr', 'mr', 'mrs', 'ms', 'prof', 'sr', 'jr', 'st', 'vs', 'etc', 'e.g', 'i.e', 'eg', 'ie', 'fig', 'no', 'approx']);

/**
 * 拆成 { blocks, seps }：blocks[i] 是第 i 段的文字，seps[i] 是它后面原来的分隔（空格、换行、缩进…）。
 * 没改过的 blocks 与 seps 拼回去和原文一致（只去掉首尾空白）
 */
export function splitPrompt(text) {
  const normalized = String(text ?? '').replace(/\r\n?/g, '\n').trim();
  if (!normalized) return { blocks: [], seps: [] };
  const rows = normalized.split('\n');
  if (rows.filter((row) => row.trim()).length >= 3) return fromRows(rows);
  return fromProse(normalized);
}

/** 一行一段。空行、缩进都记在两段之间的分隔里，拼回去还是原来的样子 */
function fromRows(rows) {
  const blocks = [];
  const seps = [];
  // 上一行末尾的空白 + 中间的换行（含空行）+ 下一行开头的缩进
  let trailing = '';
  let gap = '';
  for (const row of rows) {
    const body = row.trim();
    if (!body) {
      gap += '\n';
      continue;
    }
    if (blocks.length) seps[blocks.length - 1] = trailing + gap + row.slice(0, row.length - row.trimStart().length);
    blocks.push(body);
    seps.push('');
    trailing = row.slice(row.trimEnd().length);
    gap = '\n';
  }
  return { blocks, seps };
}

/** 成段的文章：空行分段，段内按句；太长的句子按逗号拆成短语，再并成一两行一段 */
function fromProse(text) {
  const blocks = [];
  const seps = [];
  // 偶数位是段落，奇数位是段落之间实际的换行
  const parts = text.split(/(\n+)/);
  for (let index = 0; index < parts.length; index += 2) {
    const tail = parts[index + 1] || '';
    const pieces = [];
    for (const sentence of cutSentences(parts[index].trim())) {
      if (sentence.text.length <= 240) {
        pieces.push(sentence);
        continue;
      }
      const clauses = mergeClauses(cutClauses(sentence.text), 160);
      // 句子自己的结尾空白（换段、或者没有）跟着它的最后一段走
      clauses[clauses.length - 1].sep = sentence.sep;
      pieces.push(...clauses);
    }
    pieces.forEach((piece, position) => {
      blocks.push(piece.text);
      seps.push(position < pieces.length - 1 ? piece.sep : tail);
    });
  }
  const merged = mergeShort(blocks, seps);
  // 整条只有一两句、靠逗号堆关键词的（"…, golden hour light, soft mist over water, ultra detailed, 8k"）：按关键词拆开才有的改
  if (merged.blocks.length <= 2 && !text.includes('\n') && (text.match(/,/g) || []).length >= 4) return keywordStyle(text);
  return merged;
}

function keywordStyle(text) {
  const blocks = [];
  const seps = [];
  for (const sentence of cutSentences(text.trim())) {
    for (const piece of mergeClauses(cutClauses(sentence.text), 60)) {
      blocks.push(piece.text);
      seps.push(piece.sep);
    }
    seps[seps.length - 1] = sentence.sep;
  }
  if (seps.length) seps[seps.length - 1] = '';
  return { blocks, seps };
}

/** 太短的段落（"8k"、"}"、收尾的引号）并进上一段，免得列表里满是碎屑 */
function mergeShort(blocks, seps, minimum = 6) {
  const result = [];
  const resultSeps = [];
  blocks.forEach((text, index) => {
    const last = result.length - 1;
    if (last >= 0 && text.trim().length < minimum) {
      result[last] = `${result[last]}${resultSeps[last]}${text}`;
      // 并进来的那段后面的分隔，成了合并后这一段后面的分隔
      resultSeps[last] = seps[index];
    } else {
      result.push(text);
      resultSeps.push(seps[index]);
    }
  });
  return { blocks: result, seps: resultSeps };
}

/** 相邻的短语并成不超过 limit 字的小段：正好是一两行，改起来顺手 */
function mergeClauses(pieces, limit) {
  const merged = [];
  for (const piece of pieces) {
    const last = merged[merged.length - 1];
    if (last && last.text.length + piece.text.length <= limit) last.text += `${last.sep}${piece.text}`;
    else merged.push({ ...piece });
    merged[merged.length - 1].sep = piece.sep;
  }
  return merged;
}

/**
 * 按句末标点切开。返回 [{ text, sep }]，sep 是标点后面原文里的空白（中文句号后面常常没有）
 * 引号与括号里的标点不算；3.5、e.g. 这种后面不空开的点号不算；Dr. Smith 这种缩写不算
 */
function cutSentences(text) {
  return cut(text, (ch, at) => {
    if (!SENTENCE_END.includes(ch)) return false;
    const next = text[at + 1];
    if (next !== undefined && !/\s/.test(next) && !ALWAYS_CUT.includes(ch)) return false;
    if ('.!?'.includes(ch) && next !== undefined && /\s/.test(next)) {
      const after = text.slice(at + 1).match(/^\s*(\S)/);
      const before = text.slice(0, at).match(/([A-Za-z]+(?:\.[A-Za-z]+)*)\.?$/);
      // 下一个词小写开头，或者前面是缩写后面跟着人名：都不是句子的结尾
      if (after && (after[1] === after[1].toLowerCase() || (ABBREVIATIONS.has(before && before[1].toLowerCase()) && /^[A-Z]/.test(after[1])))) return false;
    }
    return true;
  });
}

/** 按逗号切开，逗号后面空开的才算（1,000 这种不算）。返回 [{ text, sep }]，逗号留在前一段的末尾 */
function cutClauses(text) {
  return cut(text, (ch, at) => (ch === ',' || ch === '，') && (at + 1 === text.length || /\s/.test(text[at + 1]) || ch === '，'));
}

/** 从头到尾走一遍，在 shouldCut 说可以的地方切开。引号、括号里的内容不切 */
function cut(text, shouldCut) {
  const pieces = [];
  let start = 0;
  let quote = '';
  let depth = 0;
  const flush = (end) => {
    const body = text.slice(start, end).trim();
    const sep = text.slice(end).match(/^\s*/)[0];
    if (body) pieces.push({ text: body, sep });
    start = end + sep.length;
  };
  for (let at = 0; at < text.length; at++) {
    const ch = text[at];
    if (ch === '\\') {
      at++;
    } else if (quote) {
      if (ch === quote) quote = '';
    } else if (CLOSERS[ch]) {
      quote = CLOSERS[ch];
    } else if (ch === '{' || ch === '[') {
      depth++;
    } else if (ch === '}' || ch === ']') {
      depth = Math.max(0, depth - 1);
    } else if (depth === 0 && shouldCut(ch, at)) {
      flush(at + 1);
    }
  }
  flush(text.length);
  // 最后一段不以逗号结尾
  if (pieces.length) pieces[pieces.length - 1].text = pieces[pieces.length - 1].text.replace(/[,，]$/, '');
  return pieces;
}

/** 新加的段落之间用什么隔开：原文以换行为主就用换行，否则用空格 */
export function dominantSep(seps) {
  const breaks = seps.filter((sep) => sep.includes('\n')).length;
  return breaks > seps.length / 2 ? '\n' : ' ';
}

/** 拼回完整提示词 */
export function joinPrompt(blocks, seps) {
  const fallback = dominantSep(seps);
  return blocks
    .map((text, index) => `${text.trim()}${index < blocks.length - 1 ? seps[index] ?? fallback : ''}`)
    .join('')
    .replace(/[\s,，]+$/, '');
}

/* ---------- 变量 ---------- */

// {argument name="主角类型" default="女骑士"}。案例里嵌在 JSON 字符串里时引号是转义的：name=\"主角\"
const SLOT = /\{argument\s+name=\\?"((?:[^"\\{}]|\\["\\])*)\\?"\s+default=\\?"((?:[^"\\{}]|\\["\\])*)\\?"\s*\}/g;
const unescapeQuotes = (text) => text.replace(/\\"/g, '"').replace(/\\\\/g, '\\');

/** 提示词里的变量：名字与作者给的默认值。同名的不重复列 */
export function findSlots(text) {
  const slots = [];
  for (const match of String(text || '').matchAll(SLOT)) {
    const name = unescapeQuotes(match[1]);
    if (name && !slots.some((slot) => slot.name === name)) slots.push({ name, fallback: unescapeQuotes(match[2]) });
  }
  return slots;
}

/** 把变量换成填的值。没填的用作者的默认值；结果里不再留花括号的写法，模型直接读到的就是文字 */
export function fillSlots(text, values) {
  return String(text || '').replace(SLOT, (whole, name, fallback) => {
    const value = values[unescapeQuotes(name)] ?? unescapeQuotes(fallback);
    // 原来写在 JSON 字符串里的，值里的引号也要转义
    return whole.includes('\\"') ? value.replace(/\\/g, '\\\\').replace(/"/g, '\\"') : value;
  });
}

/* ---------- 双语分段 ---------- */

const SECTION = /^\s*[[【]\s*(中文|汉语|英文|英语|Chinese|English)\s*[\]】]\s*[:：]?\s*$/i;
const languageOf = (label) => (/中|汉|chinese/i.test(label) ? 'zh' : 'en');

function findSections(blocks) {
  const sections = [];
  blocks.forEach((text, index) => {
    const match = text.match(SECTION);
    if (match) sections.push({ index, lang: languageOf(match[1]) });
  });
  return sections;
}

/** 是不是 [中文] / [English] 这样分成两种语言的 */
export function hasLanguages(blocks) {
  return new Set(findSections(blocks).map((section) => section.lang)).size >= 2;
}

/**
 * 只留一种语言时要留下的段落序号。第一个分段标记之前的内容（总说明之类）也留，标记行自己不留；
 * 本来就只有这种语言时返回 null
 */
export function languageKeep(blocks, lang) {
  const sections = findSections(blocks);
  if (sections.length < 2) return null;
  const keep = new Set();
  for (let index = 0; index < sections[0].index; index++) keep.add(index);
  sections.forEach((section, position) => {
    if (section.lang !== lang) return;
    const end = position + 1 < sections.length ? sections[position + 1].index : blocks.length;
    for (let index = section.index + 1; index < end; index++) keep.add(index);
  });
  return keep.size === blocks.length ? null : keep;
}

/** 只留一种语言（直接给出筛好的段落，给不需要记序号的地方用） */
export function onlyLanguage(blocks, seps, lang) {
  const keep = languageKeep(blocks, lang);
  if (!keep) return null;
  return { blocks: blocks.filter((_, index) => keep.has(index)), seps: seps.filter((_, index) => keep.has(index)) };
}

/* ---------- 常用补充 ----------
   改提示词时随手可以加的通用写法，按画面要素分组。都是英文：案例库的提示词以英文为主 */

export const QUICK_PHRASES = [
  {
    group: '镜头',
    items: [
      'shot on 35mm film, shallow depth of field',
      'wide-angle lens, deep focus',
      'macro lens, extreme close-up detail',
      'low-angle shot, dramatic perspective',
      'aerial top-down view',
      'over-the-shoulder view',
    ],
  },
  {
    group: '光线',
    items: [
      'golden hour lighting, warm rim light',
      'soft diffused overcast light, gentle shadows',
      'dramatic chiaroscuro lighting, deep shadows',
      'neon glow, cyberpunk night lighting',
      'volumetric light rays through haze',
      'studio lighting with softbox, clean highlights',
    ],
  },
  {
    group: '质感',
    items: [
      'ultra detailed, intricate textures',
      'photorealistic, 8k resolution',
      'matte painting, hand-painted texture',
      'clean vector illustration, flat colors',
      'clay render, soft 3d shapes',
      'isometric 3d render, octane render',
    ],
  },
  {
    group: '构图',
    items: [
      'rule of thirds composition',
      'centered symmetrical composition',
      'negative space on the left for text',
      'dynamic diagonal composition',
      'leading lines toward the subject',
    ],
  },
  {
    group: '色彩',
    items: [
      'muted pastel color palette',
      'high-contrast complementary colors',
      'monochrome with a single accent color',
      'warm earth tones',
      'cool teal and orange cinematic grade',
    ],
  },
  {
    group: '文字',
    items: [
      'legible typography, correct spelling',
      'large bold headline text',
      'minimal text, only the title',
      'hand-lettered title in brush script',
    ],
  },
];
