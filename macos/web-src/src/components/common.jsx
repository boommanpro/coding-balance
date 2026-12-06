// 几个到处要用的小块

import { Fragment } from 'react';
import { highlight } from '../lib/search.js';

/** 把检索命中的词标出来（见 lib/search.js 的 highlight） */
export function Highlight({ text, tokens }) {
  const value = String(text ?? '');
  if (!tokens || !tokens.length || !value) return value;
  return highlight(value, tokens).map((part, index) =>
    part.hit ? <mark key={index}>{part.text}</mark> : <Fragment key={index}>{part.text}</Fragment>,
  );
}

/** 提示词有多长：列表里用的短写法 */
export function lengthLabel(prompt) {
  const length = [...String(prompt || '')].length;
  return length >= 1000 ? `${(length / 1000).toFixed(1)}k 字` : `${length} 字`;
}
