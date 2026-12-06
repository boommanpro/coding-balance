// 参考图条：选文件、拖进窗口、直接粘贴、从当前结果或历史记录里取。
// 张数与能不能带由所选模型的能力决定（见 store/refs.js）；第一张是底图，能带多张时可以调顺序，模型支持时还能逐张调参考强度

import { useEffect, useRef } from 'react';
import { Banner, Button, IconButton, Tag, Typography } from '@douyinfe/semi-ui';
import { IconArrowLeft, IconArrowRight, IconClose, IconPlus } from '@douyinfe/semi-icons';
import { formatBytes } from '../lib/api.js';
import { useStore } from '../lib/createStore.js';
import { useCurrentModel } from '../store/catalog.js';
import { addFiles, clearRefs, keepFirstRefs, moveRef, refsProblem, refsRoom, refsStore, removeRef, setStrength, switchToSupported } from '../store/refs.js';
import { sizingMode } from '../store/params.js';
import { showLightbox } from '../store/ui.js';

const refCapability = (model) => (model && model.references) || null;
const supportsReferences = (model) => {
  const capability = model && model.references;
  return !capability || capability.limit > 0;
};

export default function RefsStrip() {
  const items = useStore(refsStore, (state) => state.items);
  const model = useCurrentModel();
  const fileRef = useRef(null);
  const rootRef = useRef(null);
  const reveal = useStore(refsStore, (state) => state.reveal);

  // 从结果、历史里加图，或者拖进窗口、粘贴进来：参考图条滚到眼前，看得到加进去了
  useEffect(() => {
    if (reveal) rootRef.current?.scrollIntoView({ block: 'nearest' });
  }, [reveal]);

  const capability = refCapability(model);
  const supported = supportsReferences(model);
  const limit = capability ? capability.limit : 0;
  const free = refsRoom();
  const issue = refsProblem();
  const strengthSupported = !!capability && !!capability.strength;
  const count = items.length;
  const mode = sizingMode(model);

  const caption = !supported ? '当前模型不支持' : limit ? `${count} / ${limit} 张` : `${count} 张`;
  const hint =
    !count || !capability
      ? ''
      : `第一张是底图${capability.autoAspect && (mode === 'tiered' || mode === 'aspect') ? '，比例可跟随首图' : ''}${capability.strength ? '，可逐张调参考强度' : ''}`;

  const openPicker = () => fileRef.current?.click();

  let note = null;
  if (issue) {
    note = (
      <Banner
        type="warning"
        closeIcon={null}
        fullMode={false}
        description={
          <span>
            {issue}{' '}
            {!supported ? (
              <Button size="small" onClick={switchToSupported}>
                换一个支持的模型
              </Button>
            ) : (
              <Button size="small" onClick={() => keepFirstRefs(limit)}>
                只留前 {limit} 张
              </Button>
            )}
          </span>
        }
      />
    );
  } else if (!count && !supported) {
    note = (
      <Banner
        type="info"
        closeIcon={null}
        fullMode={false}
        description={
          <span>
            当前模型不能带参考图。{' '}
            <Button size="small" onClick={switchToSupported}>
              换一个支持的模型
            </Button>
          </span>
        }
      />
    );
  } else if (count && capability && capability.via) {
    note = <Typography.Text type="tertiary" size="small">带参考图的请求由 {capability.via} 承接</Typography.Text>;
  }

  return (
    <div
      className="refs"
      id="refs"
      ref={rootRef}
      onDoubleClick={(event) => {
        if (!event.target.closest('.ref') && refsRoom() > 0) openPicker();
      }}
    >
      <div className="field-head">
        <Typography.Text strong>参考图</Typography.Text>
        <Typography.Text type="tertiary" size="small">
          {caption}
        </Typography.Text>
        {hint ? (
          <Typography.Text type="tertiary" size="small">
            {hint}
          </Typography.Text>
        ) : null}
        {count ? (
          <Button size="small" theme="borderless" type="tertiary" className="field-ops" onClick={clearRefs}>
            清空
          </Button>
        ) : null}
      </div>
      <div className={`refs-strip${supported ? '' : ' unsupported'}`} id="refs-strip">
        {items.map((item, index) => {
          const strength = item.strength == null ? 0.5 : item.strength;
          return (
            <div
              className={`ref${index === 0 ? ' first' : ''}`}
              key={item.id}
              title={`${item.name || '参考图'} ${item.width}×${item.height} · ${formatBytes(item.bytes)}`}
            >
              <img
                src={item.dataURL}
                alt={`参考图 ${index + 1}`}
                onClick={() => showLightbox([{ src: item.dataURL, alt: item.name || `参考图 ${index + 1}` }])}
              />
              {index === 0 ? (
                <Tag className="ref-flag" size="small" color="blue" type="light">
                  底图
                </Tag>
              ) : null}
              <IconButton className="ref-del" size="small" theme="light" icon={<IconClose />} aria-label="移除" onClick={() => removeRef(item.id)} />
              <div className="ref-move">
                {index > 0 ? (
                  <Button size="small" theme="borderless" type="tertiary" icon={<IconArrowLeft />} aria-label="前移" onClick={() => moveRef(item.id, -1)} />
                ) : (
                  <span />
                )}
                {index < items.length - 1 ? (
                  <Button size="small" theme="borderless" type="tertiary" icon={<IconArrowRight />} aria-label="后移" onClick={() => moveRef(item.id, 1)} />
                ) : null}
              </div>
              {strengthSupported ? (
                <label className="ref-strength" title="这张图对画面的影响程度；不动就是上游的默认值">
                  强度{' '}
                  <input
                    type="range"
                    min="0"
                    max="1"
                    step="0.05"
                    value={strength}
                    onChange={(event) => setStrength(item.id, Number(event.target.value))}
                  />
                  <b>{item.strength == null ? '默认' : item.strength.toFixed(2)}</b>
                </label>
              ) : null}
            </div>
          );
        })}
        {supported && free > 0 ? (
          <button type="button" className="ref-add" onClick={openPicker} aria-label="添加参考图">
            <b>
              <IconPlus size="extra-large" />
            </b>
            <small>添加 · 拖入 · 粘贴</small>
          </button>
        ) : null}
      </div>
      {note}
      <input
        type="file"
        ref={fileRef}
        accept="image/*"
        multiple
        hidden
        onChange={(event) => {
          addFiles(event.target.files);
          event.target.value = '';
        }}
      />
    </div>
  );
}
