// 很小的状态容器：模块之间共享状态用。组件用 useStore 按需读取，取的值变了才重画

import { useSyncExternalStore } from 'react';

export function createStore(initial) {
  let state = initial;
  const listeners = new Set();
  return {
    get: () => state,
    /**
     * 传对象是合并；传函数是按旧状态算出要改的那几项，同样合并进旧状态。
     * 两种写法都只写要改的字段，别的字段原样留着；函数原样返回旧状态表示这次不改
     */
    set(patch) {
      const partial = typeof patch === 'function' ? patch(state) : patch;
      if (partial === state) return;
      state = { ...state, ...partial };
      listeners.forEach((listener) => listener());
    },
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}

/**
 * selector 每次渲染都会被调用，返回的必须是状态里现成的引用（基本类型、或状态里存着的那个对象）；
 * 现算出来的新数组、新对象会让 React 以为一直在变
 */
export function useStore(store, selector = (value) => value) {
  return useSyncExternalStore(store.subscribe, () => selector(store.get()), () => selector(store.get()));
}
