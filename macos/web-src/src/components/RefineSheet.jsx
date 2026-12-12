// 提示词的二次优化面板（文生文）：选一个方向与一个对话模型，让 AI 改写；结果留成版本，满意再填回提示词框。
// 数据与请求在 store/refine.js，这里只管画出来

import { useEffect, useRef, useState } from 'react';
import { Banner, Button, Collapse, Popconfirm, Select, SideSheet, Spin, Tabs, TextArea, Typography } from '@douyinfe/semi-ui';
import { IconCopy, IconDelete } from '@douyinfe/semi-icons';
import { copyText } from '../lib/api.js';
import { useStore } from '../lib/createStore.js';
import {
  EMBED,
  applyRefine,
  count,
  directionOf,
  dropVersion,
  editOutput,
  inputText,
  lengthNote,
  money,
  notePlaceholder,
  noteText,
  openRefine,
  priceText,
  refineStore,
  run,
  selectVersion,
  setDirection,
  setNote,
  setRefineModel,
  shortName,
  toggleMore,
  usePrompt,
} from '../store/refine.js';
import { studioStore } from '../store/studio.js';
import { closeSheet, uiStore } from '../store/ui.js';

/** 一个可选的方向：标题加一句说明。选中的高亮 */
function DirectionChip({ direction }) {
  const active = useStore(refineStore, (state) => state.direction === direction.id);
  const busy = useStore(refineStore, (state) => state.busy);
  // 名字里带逗号的（套用风格，嵌入指定内容）：前一半当标题，后一半并进说明
  const [title, ...rest] = String(direction.name).split('，');
  return (
    <button
      type="button"
      className={`rf-dir${direction.id === EMBED ? ' primary' : ''}${active ? ' active' : ''}`}
      aria-pressed={active}
      disabled={busy}
      title={direction.hint}
      onClick={() => setDirection(direction.id)}
    >
      <b>{title}</b>
      <small>{[...rest, direction.hint].filter(Boolean).join('：')}</small>
    </button>
  );
}

export default function RefineSheet() {
  const open = useStore(uiStore, (state) => !!state.sheet && state.sheet.type === 'refine');
  const state = useStore(refineStore);
  const prompt = useStore(studioStore, (state2) => state2.prompt);
  const noteRef = useRef(null);
  const errorRef = useRef(null);

  const { base, source, direction, directions, moreOpen, models, model, unavailable, versions, selected, busy, error, loadError, configOpen, focusNoteTick } = state;

  /* 两段式关闭（设计规范 §3.1）：正在优化时点空白不关，出一条提示；5 秒内再点一次才关。
     空闲时点空白直接关。Semi 没有单独的遮罩点击回调，自己在遮罩节点上接 */
  const [armed, setArmed] = useState(false);
  const armTimer = useRef(null);
  const disarm = () => {
    clearTimeout(armTimer.current);
    armTimer.current = null;
    setArmed(false);
  };
  useEffect(() => {
    if (!open || !armed) return undefined;
    const timer = setTimeout(disarm, 5000);
    return () => clearTimeout(timer);
  }, [open, armed]);
  // 优化结束（成了、败了）提示条就没了
  useEffect(() => {
    if (!busy && armed) disarm();
  }, [busy, armed]);
  useEffect(() => {
    if (!open) return undefined;
    // Semi 的结构：外层容器里，遮罩与面板互为兄弟节点，className 挂在面板上
    const panel = document.querySelector('.semi-sidesheet.refine');
    const mask = panel?.parentElement?.querySelector('.semi-sidesheet-mask') || panel?.closest('.semi-portal')?.querySelector('.semi-sidesheet-mask');
    if (!panel || !mask) return undefined;
    const onMaskClick = (event) => {
      event.stopPropagation();
      if (!busy) {
        disarm();
        closeSheet();
        return;
      }
      if (!armed) setArmed(true);
      else {
        disarm();
        closeSheet();
      }
    };
    mask.addEventListener('click', onMaskClick, true);
    return () => mask.removeEventListener('click', onMaskClick, true);
  }, [open, busy, armed]);
  // 面板关掉时提示条一并收起
  useEffect(() => {
    if (!open) disarm();
  }, [open]);

  // 面板盖住了提示词框：打开后先把焦点放到指定内容上，写完回车就能跑
  useEffect(() => {
    if (!open) return undefined;
    const timer = setTimeout(() => noteRef.current?.focus({ preventScroll: true }), 350);
    return () => clearTimeout(timer);
  }, [open]);
  // 缺指定内容跑不起来的时候：焦点回到输入框，但不跟着滚动，让报错留在眼前
  useEffect(() => {
    if (focusNoteTick) noteRef.current?.focus({ preventScroll: true });
  }, [focusNoteTick]);
  // 报错排在按钮下面：窗口矮时把它滚进来，不然在输入框里按了回车什么也看不到
  useEffect(() => {
    if (error) errorRef.current?.scrollIntoView({ block: 'nearest' });
  }, [error]);

  const current = versions.find((version) => version.id === selected) || null;
  const chosen = directionOf(direction);
  const note = noteText();
  const required = !!(chosen && chosen.noteRequired);
  const others = directions.filter((entry) => entry.id !== EMBED);
  const expanded = moreOpen || direction !== EMBED;
  const own = prompt.trim();
  const showRebase = !!own && own !== base;
  const showUsePrompt = direction === EMBED && !!own && own !== base && !busy;
  const picked = models.find((entry) => entry.ref === model) || models[0];
  const errorText = error || (!models.length ? unavailable || loadError : '');
  const brief = note.length > 24 ? `${note.slice(0, 24)}…` : note;
  const summary = `${shortName(chosen)}${note ? `（${brief}）` : ''} · ${picked ? picked.name : '没有可用的模型'}`;

  const modelInfo = !picked
    ? unavailable
    : [
        picked.providerName,
        picked.codingPlan ? '套餐内模型，占用套餐额度' : picked.priceIn != null ? `每百万 tokens 输入 ${money(picked.priceIn, picked.currency)} / 输出 ${money(picked.priceOut, picked.currency)}` : '',
        // 贵的模型改一条长提示词就要一毛多，提示语按单价分开说
        picked.priceOut >= 10 ? '改写一条提示词通常几分到一两毛' : '改写一条提示词通常只花几厘到几分',
      ]
        .filter(Boolean)
        .join(' · ');

  const length = lengthNote();
  const metaParts = [];
  if (current) {
    metaParts.push(`${length.length.toLocaleString()} 字${count(current.input) ? `，这一轮的起点 ${count(current.input).toLocaleString()} 字` : ''}`);
    metaParts.push(`${(current.ms / 1000).toFixed(1)} 秒`);
    if (current.usage.input || current.usage.output) metaParts.push(`输入 ${(current.usage.input || 0).toLocaleString()} / 输出 ${(current.usage.output || 0).toLocaleString()} tokens`);
    if (current.cost) metaParts.push(`花费约 ${money(current.cost.amount < 0.01 ? current.cost.amount.toFixed(5) : current.cost.amount.toFixed(3), current.cost.currency)}`);
  } else {
    metaParts.push(`这是优化前的原文，${length.length.toLocaleString()} 字`);
  }
  // 图片模型收不下的话提前说：填回去也不会全部生效
  if (length.over) metaParts.push(`超出当前图片模型的上限 ${length.limit.toLocaleString()} 字，多出的 ${(length.length - length.limit).toLocaleString()} 字不会发给模型。可以选「精简」再优化一轮`);

  const title = (
    <div className="sheet-head">
      <div>
        <Typography.Title heading={5} className="sheet-title">
          AI 优化提示词
          <span className="ptag">文生文</span>
        </Typography.Title>
        <div className="sheet-sub">
          <Typography.Text type="tertiary" size="small">
            {base ? `${source} · ${count(base).toLocaleString()} 字` : `${source}是空的`}
          </Typography.Text>
          {showRebase ? (
            <Popconfirm
              title={versions.length ? `换用提示词框里的最新内容，会丢掉这里的 ${versions.length} 个版本。继续？` : '换用提示词框里的最新内容？'}
              okText="换用"
              cancelText="取消"
              onConfirm={() => openRefine({ text: studioStore.get().prompt })}
            >
              <Button size="small" theme="borderless" type="primary">
                换用提示词框里的最新内容
              </Button>
            </Popconfirm>
          ) : null}
        </div>
      </div>
    </div>
  );

  return (
    <SideSheet
      className="sheet refine"
      title={title}
      visible={open}
      onCancel={closeSheet}
      width={660}
      placement="right"
      /* 遮罩点击由上面的两段式逻辑接管，Semi 默认的「点遮罩即关」要关掉 */
      maskClosable={false}
      closeOnEsc={false}
      keepDOM={false}
      headerStyle={{ paddingRight: 48 }}
    >
      {armed ? <div className="sheet-notice">正在优化，再点一次空白处关闭</div> : null}
      {/* 方向与模型收在一块：跑出结果后自动折叠成一行，把空间让给结果 */}
      <Collapse activeKey={configOpen ? ['config'] : []} onChange={(key) => refineStore.set({ configOpen: key.includes('config') })}>
        <Collapse.Panel
          header={
            <>
              优化设置 <Typography.Text type="tertiary" size="small">{summary}</Typography.Text>
            </>
          }
          itemKey="config"
        >
          <section className="rf-step">
            <div className="rf-label">1 · 选优化方向</div>
            <div className="rf-dirs">
              {directions
                .filter((entry) => entry.id === EMBED)
                .map((entry) => (
                  <DirectionChip key={entry.id} direction={entry} />
                ))}
              {others.length ? (
                <Button className="rf-more" theme="borderless" type="tertiary" size="small" aria-expanded={expanded} disabled={busy} onClick={toggleMore}>
                  {expanded ? '收起其他方向 ▴' : '换个方向打磨这条提示词 ▾'}
                </Button>
              ) : null}
              {expanded ? <div className="rf-dirs-more">{others.map((entry) => <DirectionChip key={entry.id} direction={entry} />)}</div> : null}
            </div>
            <div className="rf-note-head">
              {/* note 的叫法随方向变：指定内容、优化要求、补充要求 */}
              <div className="rf-label">
                {(chosen && chosen.noteLabel) || '补充要求'}
                <span className="rf-required">{required ? '必填' : '可选'}</span>
              </div>
              {showUsePrompt ? (
                <Button theme="borderless" type="primary" size="small" onClick={usePrompt} title="把提示词框里现在的内容当作指定内容，套进这条的风格">
                  用提示词框里的内容
                </Button>
              ) : null}
            </div>
            <TextArea
              ref={noteRef}
              value={note}
              onChange={(value) => setNote(value)}
              autosize={{ minRows: 3, maxRows: 8 }}
              placeholder={notePlaceholder()}
              maxLength={(chosen && chosen.noteLimit) || 500}
              spellCheck={false}
              aria-label={(chosen && chosen.noteLabel) || '补充要求'}
              onKeyDown={(event) => {
                // 面板里按回车直接开始优化（它盖住了提示词框，回车不该落到别处）
                if (event.key === 'Enter' && !event.metaKey && !event.ctrlKey && !event.shiftKey) {
                  event.preventDefault();
                  run();
                }
              }}
            />
          </section>

          <section className="rf-step">
            <div className="rf-label">2 · 用来改写的对话模型</div>
            <Select
              optionList={models.map((entry) => ({ value: entry.ref, label: `${entry.name}${priceText(entry)}` }))}
              value={model || undefined}
              onChange={(value) => setRefineModel(value)}
              disabled={busy || !models.length}
              placeholder="没有可用的对话模型"
              style={{ width: '100%' }}
              aria-label="用来改写的对话模型"
              getPopupContainer={() => document.body}
            />
            <div className="model-info">{modelInfo}</div>
          </section>
        </Collapse.Panel>
      </Collapse>

      <div className="rf-run">
        <Button theme="solid" type="primary" loading={busy} disabled={!base || !models.length} onClick={run}>
          开始优化
        </Button>
        {busy ? (
          <span className="rf-progress" role="status">
            <Spin size="small" />
            <span>正在用 {(models.find((entry) => entry.ref === model) || {}).name || '对话模型'} 改写，通常几秒到半分钟…</span>
          </span>
        ) : null}
      </div>
      {errorText ? <Banner ref={errorRef} type="danger" closeIcon={null} description={errorText} className="rf-error" /> : null}

      {versions.length ? (
        <section className="rf-step">
          <div className="rf-label">
            优化结果 <Typography.Text type="tertiary" size="small">可以直接在下面改；下一轮以选中的这一版为基础</Typography.Text>
          </div>
          <Tabs type="button" size="small" activeKey={selected} onChange={selectVersion} className="rf-versions" collapsible>
            <Tabs.TabPane tab={`原文 · ${count(base).toLocaleString()} 字`} itemKey="base" />
            {versions.map((version, index) => (
              <Tabs.TabPane key={version.id} tab={`第 ${index + 1} 版 · ${version.label}`} itemKey={version.id} />
            ))}
          </Tabs>
          <TextArea
            className="rf-output"
            value={current ? current.prompt : base}
            onChange={(value) => current && editOutput(value)}
            readOnly={!current}
            autosize={{ minRows: 8, maxRows: 24 }}
            spellCheck={false}
            aria-label="优化后的提示词"
          />
          {/* 结果很长、面板要滚动时，这一块贴在面板底部不走 */}
          <div className="rf-footer">
            <Typography.Text type={length.over ? 'warning' : 'tertiary'} size="small" className="rf-meta">
              {metaParts.join(' · ')}
            </Typography.Text>
            <div className="rf-actions">
              <Button theme="solid" type="primary" onClick={() => applyRefine('replace')} title="替换提示词框的内容">
                替换提示词框
              </Button>
              <Button theme="light" onClick={() => applyRefine('append')} title="接在提示词框现有内容的后面">
                追加到末尾
              </Button>
              <Button theme="light" icon={<IconCopy />} onClick={() => copyText(inputText(), '已复制这一版提示词')}>
                复制
              </Button>
              {current ? (
                <Popconfirm title="去掉这一版？" okText="删除" cancelText="取消" onConfirm={dropVersion}>
                  <Button theme="light" type="danger" icon={<IconDelete />}>
                    删除这一版
                  </Button>
                </Popconfirm>
              ) : null}
            </div>
          </div>
        </section>
      ) : (
        <Typography.Paragraph className="rf-intro">
          {!base
            ? '这里还没有内容。先在提示词框里写一条，或从左侧提示词库挑一条，再来优化。'
            : !models.length
              ? ''
              : '写下要画的内容，点「开始优化」：AI 按这条提示词的风格与结构写出一条新提示词。想打磨这条提示词本身，点「换个方向」再选。结果会留在这里，可以接着改，满意再填回提示词框；每一轮都会调用一次对话模型。'}
        </Typography.Paragraph>
      )}
    </SideSheet>
  );
}
