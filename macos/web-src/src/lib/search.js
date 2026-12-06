// 提示词库的检索：关键词的每个词都要命中；标题最重，其次标签与分类名，正文越靠前越相关。
// 打分规则与网关 /api/images/prompts/search 是同一套，所以 MCP 里搜出来的顺序和这里一致

const tokenize = (text) => text.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);

const collapse = (text) => text.split(/\s+/).join(' ').trim();

/** 命中位置附近的一段：前后各留一点上下文，不把词截成两半 */
function around(text, at, length) {
  const start = Math.max(0, at - 50);
  let end = Math.min(text.length, at + length + 150);
  while (end > at + length && end < text.length && /\p{L}/u.test(text[end])) end--;
  return `${start ? '…' : ''}${collapse(text.slice(start, end))}${end < text.length ? '…' : ''}`;
}

function lead(text) {
  let end = Math.min(text.length, 160);
  while (end < text.length && /\p{L}/u.test(text[end])) end--;
  return `${collapse(text.slice(0, end))}${end < text.length ? '…' : ''}`;
}

/** 检索用的小写副本。条目数组没换就不重算 */
let indexed = null;
let index = [];

function buildIndex(items, categoryName) {
  if (indexed === items) return index;
  indexed = items;
  index = items.map((item) => ({
    item,
    title: item.title.toLowerCase(),
    tags: (item.tags || []).join(' ').toLowerCase(),
    cat: categoryName(item.category).toLowerCase(),
    credit: (item.credit || '').toLowerCase(),
    prompt: item.prompt.toLowerCase(),
  }));
  return index;
}

/**
 * 在库里找。返回 { results, counts, tokens }：results 是 { item, score, snippet, at }，
 * counts 是各分类命中的条数（按关键词筛过、按分类筛之前）
 */
export function searchPrompts({ items, categoryName, favorites, query, source, category, favoritesOnly }) {
  const tokens = tokenize(query.trim());
  const matched = [];
  const counts = new Map();
  for (const entry of buildIndex(items, categoryName)) {
    const item = entry.item;
    if (source !== 'all' && (item.source || 'builtin') !== source) continue;
    if (favoritesOnly && !favorites.has(item.id)) continue;
    let score = 0;
    let at = -1;
    let missed = false;
    for (const token of tokens) {
      if (entry.title.includes(token)) score += 10;
      else if (entry.tags.includes(token) || entry.cat.includes(token)) score += 6;
      else if (entry.credit.includes(token)) score += 4;
      else {
        const position = entry.prompt.indexOf(token);
        if (position < 0) {
          missed = true;
          break;
        }
        score += Math.max(1, 4 - position / 300);
        if (at < 0) at = position;
      }
    }
    if (missed) continue;
    if (tokens.length && item.featured) score += 0.5;
    matched.push({
      item,
      score,
      at,
      snippet: at < 0 ? lead(item.prompt) : around(item.prompt, at, tokens[0].length),
    });
    counts.set(item.category, (counts.get(item.category) || 0) + 1);
  }
  // 稳定排序：同分的保持库里的顺序
  if (tokens.length) matched.sort((a, b) => b.score - a.score);
  const results = category === 'all' ? matched : matched.filter((hit) => hit.item.category === category);
  return { results, counts, tokens };
}

/** 把命中的词标出来：在原文上找范围，返回一段段 { text, hit }，交给组件逐段渲染 */
export function highlight(text, tokens) {
  if (!tokens.length || !text) return [{ text, hit: false }];
  const lower = text.toLowerCase();
  if (lower.length !== text.length) return [{ text, hit: false }];
  const ranges = [];
  for (const token of tokens) {
    let from = 0;
    let at;
    while ((at = lower.indexOf(token, from)) >= 0) {
      ranges.push([at, at + token.length]);
      from = at + token.length;
    }
  }
  ranges.sort((a, b) => a[0] - b[0]);
  const merged = [];
  for (const range of ranges) {
    const last = merged[merged.length - 1];
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]);
    else merged.push([...range]);
  }
  const parts = [];
  let cursor = 0;
  for (const [start, end] of merged) {
    if (cursor < start) parts.push({ text: text.slice(cursor, start), hit: false });
    parts.push({ text: text.slice(start, end), hit: true });
    cursor = end;
  }
  if (cursor < text.length) parts.push({ text: text.slice(cursor), hit: false });
  return parts;
}
