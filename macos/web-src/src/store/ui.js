// 界面上「开着什么」：右侧面板、灯箱、弹窗，以及「去搜索框」的信号。
// 两个右侧面板占同一个位置，同时只开一个

import { openRefine } from './refine.js';
import { createStore } from '../lib/createStore.js';

export const uiStore = createStore({
  /** null | { type: 'detail', id } | { type: 'refine' } */
  sheet: null,
  /** null | { images: [{ src, alt }], index } */
  lightbox: null,
  /** null | { title, prompt, negative } */
  addPrompt: null,
  /** ⌘K / / 按下的次数：变了就去聚焦搜索框 */
  searchTick: 0,
});

export function openDetail(id) {
  uiStore.set({ sheet: { type: 'detail', id } });
}

/** 打开 AI 优化面板；payload 是 { text, source } */
export function showRefine(payload) {
  uiStore.set({ sheet: { type: 'refine' } });
  return openRefine(typeof payload === 'object' && payload ? payload : {});
}

export const closeSheet = () => uiStore.set({ sheet: null });

/** 放大看图。images 是 [{ src, alt }]，index 是先看第几张 */
export function showLightbox(images, index = 0) {
  if (!images || !images.length) return;
  uiStore.set({ lightbox: { images, index } });
}

export function setLightboxIndex(index) {
  const current = uiStore.get().lightbox;
  if (current) uiStore.set({ lightbox: { ...current, index } });
}

export const closeLightbox = () => uiStore.set({ lightbox: null });

export function openAddPrompt(draft = {}) {
  uiStore.set({ addPrompt: { title: '', prompt: '', negative: '', ...draft } });
}

export const closeAddPrompt = () => uiStore.set({ addPrompt: null });

export function focusSearch() {
  uiStore.set((state) => ({ searchTick: state.searchTick + 1 }));
}
