// Coding Balance 生图工作台 · 入口
//
// 页面分三块：左边提示词库，中间操作区（提示词、参考图、结果、历史），右边生成参数；
// 点开一条提示词时右侧滑出详情面板，「AI 优化」也在右侧滑出，两者互斥。
// 各块的数据放在 store/ 里，组件只读 store、调 store 的函数，互相之间不持有
//
// 鉴权用 Coding Balance 自动提供的「本地工作台」专用 Key：网关返回这份文档时写在 <meta name="coding-balance-key"> 里，
// 页面直接读出来用，不需要用户填写，也不往浏览器里存任何东西。真实的上游凭据始终留在 Coding Balance 的钥匙串里。
// 所以脚本文件里不能出现 Key，也不能写死占位符：它只在那一份 HTML 文档里

import { useEffect } from 'react';
import { Banner } from '@douyinfe/semi-ui';
import { CLIENT_KEY, onKeyInvalid } from './lib/api.js';
import { createStore, useStore } from './lib/createStore.js';
import { loadModels } from './store/catalog.js';
import { loadLibrary, syncLibraryUpdate } from './store/library.js';
import { addFiles, refsStore } from './store/refs.js';
import { run as runRefine } from './store/refine.js';
import { checkGateway, generate, loadHistory, restoreDraft, studioStore } from './store/studio.js';
import { closeSheet, focusSearch, uiStore } from './store/ui.js';
import AddPromptModal from './components/AddPromptModal.jsx';
import ControlsPanel from './components/ControlsPanel.jsx';
import DetailSheet from './components/DetailSheet.jsx';
import DropOverlay from './components/DropOverlay.jsx';
import Header from './components/Header.jsx';
import LibraryPanel from './components/LibraryPanel.jsx';
import Lightbox from './components/Lightbox.jsx';
import RefineSheet from './components/RefineSheet.jsx';
import StagePanel from './components/StagePanel.jsx';

/** 工作台专用 Key 是否已被网关拒绝（401）：拒绝后哪个接口都进不去，页面顶部提示怎么恢复 */
const keyStore = createStore({ invalid: !CLIENT_KEY });

const KEY_HELP =
  '工作台专用的 Key 不存在或已被停用：请在 Coding Balance 的「接入」页确认「本地工作台」这把 Key 存在且已打开开关。删除了的话，关掉再打开网关会重新创建。';

function useInit() {
  useEffect(() => {
    let alive = true;
    const off = onKeyInvalid(() => keyStore.set({ invalid: true }));
    (async () => {
      await checkGateway();
      // 没有工作台专用 Key 时哪个接口都进不去：页面顶部已经提示了怎么恢复，不用再往下走
      if (!CLIENT_KEY) return;
      await Promise.all([loadModels(), loadLibrary(), loadHistory()]);
      // 模型列表到了之后再恢复草稿：默认参数要先按模型填好，草稿才盖得上去
      if (alive) restoreDraft();
      // 提示词库要是正在后台更新（刷新了页面），接着跟进度；不拖慢首屏
      syncLibraryUpdate();
    })();
    return () => {
      alive = false;
      off();
    };
  }, []);
}

const isTyping = (target) => target instanceof Element && !!target.closest('input, textarea, [contenteditable="true"]');

function useShortcuts() {
  const sheetType = useStore(uiStore, (state) => (state.sheet ? state.sheet.type : ''));
  const lightboxOpen = useStore(uiStore, (state) => !!state.lightbox);
  const modalOpen = useStore(uiStore, (state) => !!state.addPrompt);

  useEffect(() => {
    const onKeyDown = (event) => {
      const command = event.metaKey || event.ctrlKey;
      // ⌘K：在任何位置都跳到搜索
      if (command && event.key.toLowerCase() === 'k') {
        event.preventDefault();
        focusSearch();
        return;
      }
      // ⌘↩：生成。AI 优化面板开着时它盖住了提示词框，这时按键归面板（开始优化），不会在面板后面触发生成
      if (command && event.key === 'Enter') {
        event.preventDefault();
        if (sheetType === 'refine') runRefine();
        else if (!modalOpen) generate();
        return;
      }
      if (lightboxOpen || modalOpen) return;
      // 打开的下拉弹层先关：模拟一次点在页面空白上的 mousedown，交给 Semi 自己的外点关闭逻辑
      if (event.key === 'Escape' && document.querySelector('.semi-portal .semi-select-option-list')) {
        document.body.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
        return;
      }
      const typing = isTyping(event.target);
      // /：不在输入框里时跳到搜索
      if (event.key === '/' && !typing) {
        event.preventDefault();
        focusSearch();
        return;
      }
      // Esc：关掉右侧的面板。面板里的输入框按 Esc 不关（打字的人常按），库的搜索框自己处理
      if (event.key === 'Escape' && !typing && sheetType) {
        event.preventDefault();
        closeSheet();
      }
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  }, [sheetType, lightboxOpen, modalOpen]);
}

/** 整页都能把图拖进来；剪贴板里有图时 ⌘V 也是加参考图 */
function useDropAndPaste() {
  useEffect(() => {
    let depth = 0;
    const carriesFiles = (event) => !!event.dataTransfer && [...event.dataTransfer.types].includes('Files');
    const onDragEnter = (event) => {
      if (!carriesFiles(event)) return;
      event.preventDefault();
      depth++;
      refsStore.set({ dragging: true });
    };
    const onDragOver = (event) => {
      if (carriesFiles(event)) event.preventDefault();
    };
    const onDragLeave = () => {
      depth = Math.max(0, depth - 1);
      if (!depth) refsStore.set({ dragging: false });
    };
    const onDrop = (event) => {
      event.preventDefault();
      depth = 0;
      refsStore.set({ dragging: false });
      if (event.dataTransfer && event.dataTransfer.files.length) addFiles(event.dataTransfer.files, { show: true });
    };
    const onPaste = (event) => {
      const clipboard = event.clipboardData;
      if (!clipboard) return;
      const images = [...clipboard.files].filter((file) => file.type.startsWith('image/'));
      // 在输入框里粘贴「文字 + 图片」时，以文字为主
      const editingText = isTyping(event.target) && clipboard.getData('text/plain');
      if (!images.length || editingText) return;
      event.preventDefault();
      addFiles(images, { show: true });
    };
    window.addEventListener('dragenter', onDragEnter);
    window.addEventListener('dragover', onDragOver);
    window.addEventListener('dragleave', onDragLeave);
    window.addEventListener('drop', onDrop);
    document.addEventListener('paste', onPaste);
    return () => {
      window.removeEventListener('dragenter', onDragEnter);
      window.removeEventListener('dragover', onDragOver);
      window.removeEventListener('dragleave', onDragLeave);
      window.removeEventListener('drop', onDrop);
      document.removeEventListener('paste', onPaste);
    };
  }, []);
}

export default function App() {
  useInit();
  useShortcuts();
  useDropAndPaste();
  const keyInvalid = useStore(keyStore, (state) => state.invalid);
  const gatewayDown = useStore(studioStore, (state) => state.gateway === 'down');
  const dragging = useStore(refsStore, (state) => state.dragging);

  return (
    <div className="app">
      <Header />
      {keyInvalid && <Banner className="app-key-error" type="danger" closeIcon={null} description={KEY_HELP} />}
      {gatewayDown && (
        <Banner
          className="app-key-error"
          type="danger"
          closeIcon={null}
          description="连不上本地网关：请确认 Coding Balance 正在运行、网关已开启，然后刷新页面（⌘R）。"
        />
      )}
      <main className="workbench">
        <LibraryPanel />
        <StagePanel />
        <ControlsPanel />
      </main>
      <DetailSheet />
      <RefineSheet />
      <AddPromptModal />
      <Lightbox />
      {dragging && <DropOverlay />}
    </div>
  );
}
