// 中间操作区：提示词、参考图、生成按钮、结果与历史。
// 提示词与参考图这一块在窗口矮、提示词长或参考图多时自己滚动，生成按钮、结果区与历史条始终留在视野里

import { Banner, Button, Spin, TextArea, Typography } from '@douyinfe/semi-ui';
import { IconAIWandLevel2, IconBulb, IconClear, IconCopy, IconSave } from '@douyinfe/semi-icons';
import { countChars, copyText, toast } from '../lib/api.js';
import { useStore } from '../lib/createStore.js';
import { useCurrentModel } from '../store/catalog.js';
import { libraryStore, randomPrompt } from '../store/library.js';
import { refsStore } from '../store/refs.js';
import { generate, negativeLive, saveDraftSoon, setPrompt, studioStore } from '../store/studio.js';
import { openAddPrompt, showRefine } from '../store/ui.js';
import HistoryStrip from './HistoryStrip.jsx';
import RefsStrip from './RefsStrip.jsx';
import ResultView from './ResultView.jsx';

const FieldButton = ({ icon, children, ...rest }) => (
  <Button theme="borderless" type="tertiary" size="small" icon={icon} {...rest}>
    {children}
  </Button>
);

export default function StagePanel() {
  const prompt = useStore(studioStore, (state) => state.prompt);
  const negative = useStore(studioStore, (state) => state.negative);
  const current = useStore(studioStore, (state) => state.current);
  const submitting = useStore(studioStore, (state) => state.submitting);
  const generating = useStore(studioStore, (state) => state.generating);
  const slow = useStore(studioStore, (state) => state.slow);
  const pending = useStore(studioStore, (state) => state.history.filter((item) => item.status === 'running').length);
  const error = useStore(studioStore, (state) => state.error);
  const refCount = useStore(refsStore, (state) => state.items.length);
  const model = useCurrentModel();

  const limit = (model && model.promptLimit) || 0;
  const length = countChars(prompt);
  const over = limit > 0 && length > limit;
  const supportsNegative = !!model && !!model.supportsNegativePrompt;
  const negativeOn = negativeLive();

  const random = () => {
    const item = randomPrompt();
    if (item) setPrompt(item.prompt, { negative: item.negative || libraryStore.get().negativeCommon, source: item.title });
  };

  const save = () => {
    const body = prompt.trim();
    if (!body) {
      toast.warning('提示词框是空的，没什么可存');
      return;
    }
    const line = body.split('\n').find((row) => row.trim()) || body;
    openAddPrompt({ title: line.replace(/^[#\-*\s["{]+/, '').slice(0, 24), prompt: body, negative: negative.trim() });
  };

  const clear = () => {
    studioStore.set({ prompt: '', negative: '' });
    saveDraftSoon();
    toast.success('已清空提示词');
  };

  return (
    <section className={`panel stage${current ? ' has-result' : ''}`} id="stage" aria-label="操作区">
      <div className="stage-top">
        <div className="editor">
          <div className="field-head">
            <Typography.Text strong>提示词</Typography.Text>
            <Typography.Text type={over ? 'danger' : 'tertiary'} size="small">
              {limit ? `${length.toLocaleString()} / ${limit.toLocaleString()} 字` : `${length.toLocaleString()} 字`}
            </Typography.Text>
            <div className="field-ops">
              <FieldButton icon={<IconAIWandLevel2 />} type="primary" onClick={() => showRefine({ text: prompt })} title="文生文：让 AI 按这条提示词的风格与结构，嵌入你指定的内容写出一条新提示词；也可以按其他方向改写">
                AI 优化
              </FieldButton>
              <FieldButton icon={<IconSave />} onClick={save} title="把当前提示词存进「我的」">
                存入库
              </FieldButton>
              <FieldButton icon={<IconCopy />} onClick={() => copyText(prompt, '已复制当前提示词')} title="复制当前提示词">
                复制
              </FieldButton>
              <FieldButton icon={<IconClear />} onClick={clear} title="清空提示词">
                清空
              </FieldButton>
            </div>
          </div>
          <TextArea
            value={prompt}
            onChange={(value) => {
              studioStore.set({ prompt: value });
              saveDraftSoon();
            }}
            autosize={{ minRows: 4, maxRows: 14 }}
            placeholder="描述你想生成的画面。可以从左侧提示词库挑一条，点开后在它的基础上改…"
            aria-label="提示词"
            id="prompt"
          />
          {over ? (
            <Banner
              type="warning"
              closeIcon={null}
              fullMode={false}
              description={`超出这个模型的上限 ${limit.toLocaleString()} 字，多出的 ${(length - limit).toLocaleString()} 字不会发给模型。可以在左侧点开这条提示词，删掉几段或只留一种语言。`}
            />
          ) : null}
          {supportsNegative ? (
            <div className={negativeOn ? '' : 'inactive'}>
              <Typography.Text type="tertiary" size="small">
                负面提示词 <Typography.Text type="tertiary" size="small">（模型支持时生效）</Typography.Text>
              </Typography.Text>
              <TextArea
                value={negative}
                onChange={(value) => {
                  studioStore.set({ negative: value });
                  saveDraftSoon();
                }}
                autosize={{ minRows: 2, maxRows: 6 }}
                aria-label="负面提示词"
                id="negative"
              />
            </div>
          ) : null}
        </div>
        <RefsStrip />
      </div>

      <div className="actions">
        <Button theme="solid" type="primary" size="large" icon={<IconAIWandLevel2 />} loading={submitting} onClick={generate} title={refCount ? `带着 ${refCount} 张参考图生成` : '提交后马上排进后台，可以接着发下一单'}>
          生成图像<kbd>⌘↩</kbd>
        </Button>
        <Button theme="light" icon={<IconBulb />} onClick={random} title="随机挑一条提示词填入">
          随机灵感
        </Button>
        {generating ? (
          <span className="loading-text" role="status">
            <Spin size="small" />
            <span>
              后台 {pending} 个任务生成中，可以继续提交；
              {slow ? '带参考图、4K、多张或高峰期会更久，请稍候…' : '好了会自动显示'}
            </span>
          </span>
        ) : null}
      </div>
      {error ? (
        <Banner type="danger" description={error} onClose={() => studioStore.set({ error: '' })} fullMode={false} className="stage-error" />
      ) : null}

      <div className="canvas" id="canvas">
        <ResultView />
      </div>

      <HistoryStrip />
    </section>
  );
}
