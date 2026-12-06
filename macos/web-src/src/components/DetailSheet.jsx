// 一条提示词的详情与扩展。
// 这里的「扩展」是确定的文本工作，不调用模型：分段修改、借鉴相似提示词里的句子、填变量、只留一种语言、对照这一类的写法指南。
// 要让 AI 来改写的话点「AI 优化」：按你选的方向交给对话模型，见 RefineSheet.jsx

import { memo, useCallback, useEffect, useReducer, useRef, useState } from 'react';
import { Button, Card, Collapse, IconButton, Input, Popconfirm, RadioGroup, SideSheet, Switch, Tabs, Tag, TextArea, Typography } from '@douyinfe/semi-ui';
import { IconAIWandLevel2, IconArrowDown, IconArrowUp, IconClose, IconCopy, IconDelete, IconExpand, IconStar, IconStarStroked, IconTick } from '@douyinfe/semi-icons';
import { copyText, countChars, explain, httpURL, toast } from '../lib/api.js';
import { QUICK_PHRASES, dominantSep, fillSlots, findSlots, hasLanguages, joinPrompt, languageKeep, splitPrompt } from '../lib/blocks.js';
import { useStore } from '../lib/createStore.js';
import { useCurrentModel } from '../store/catalog.js';
import { getCategoryName, libraryStore, originalURL, promptDetail, removeCustomPrompt, sourceOf, thumbURL, toggleFavorite } from '../store/library.js';
import { setPrompt } from '../store/studio.js';
import { closeSheet, openDetail, showLightbox, showRefine, uiStore } from '../store/ui.js';

/** 很长的提示词（逐行写要求的能有两百多段）先画这么多，点一下再全部展开 */
const EDITOR_PAGE = 40;
const LANGUAGE_OPTIONS = [{ label: '两种都留', value: 'both' }, { label: '只留中文', value: 'zh' }, { label: '只留英文', value: 'en' }];

/** 正在看的这一条与对它的修改 */
function createSession(item) {
  const { blocks, seps } = splitPrompt(item.prompt);
  return {
    id: item.id,
    item,
    /** 全文、相似提示词、写法指南（走详情接口取一次） */
    detail: null,
    lines: blocks.map((text, index) => ({ id: `b${index + 1}`, text, from: '' })),
    sequence: blocks.length,
    seps: [...seps],
    /** 藏起来的段落（只留一种语言时）：只是不拼进去，没有删 */
    hidden: new Set(),
    lang: 'both',
    slots: findSlots(item.prompt).map((slot) => ({ ...slot, value: '' })),
    /** 填入时保留 {argument …} 的原写法（默认换成填的值） */
    keepSlots: false,
    bilingual: hasLanguages(blocks),
    shown: EDITOR_PAGE,
    /** 相似提示词里展开了句子的，以及取回来的它的分段 */
    expanded: new Set(),
    borrowed: new Map(),
    taken: new Set(),
  };
}

/** 看过的每一条的修改各留一份：关掉面板再打开同一条时，修改还在 */
const sessions = new Map();

function sessionFor(item) {
  let session = sessions.get(item.id);
  if (!session || session.item.prompt !== item.prompt) {
    // 库重新载入（更新、存了新的、删了旧的）后，这一条可能与列表里的对不上：以列表为准重建，修改不保留
    session = createSession(item);
    sessions.set(item.id, session);
    while (sessions.size > 20) sessions.delete(sessions.keys().next().value);
  }
  session.item = item;
  return session;
}

const activeOf = (s) => s.lines.map((line, index) => ({ line, index })).filter(({ line }) => !s.hidden.has(line.id));

function slotValues(s) {
  const values = {};
  for (const slot of s.slots) {
    const value = slot.value.trim();
    if (value && value !== slot.fallback) values[slot.name] = value;
  }
  return values;
}

/** 改出来的完整提示词：分段拼起来，再把变量换成填的值 */
function previewText(s) {
  const active = activeOf(s);
  const joined = joinPrompt(
    active.map(({ line }) => line.text),
    active.map(({ index }) => s.seps[index]),
  );
  return s.keepSlots ? joined : fillSlots(joined, slotValues(s));
}

/** 没改动时的样子：原文本身，变量换成作者的默认值。和它比才知道用户改没改 */
function baseline(s) {
  const original = s.item.prompt.trim().replace(/[\s,，]+$/, '');
  return s.keepSlots ? original : fillSlots(original, {});
}

const dirty = (s) => previewText(s) !== baseline(s);

/** 在末尾加一段。from 是来路（借自哪一条），显示在段落旁边 */
function appendLine(s, text, from = '') {
  if (s.lines.length) s.seps[s.seps.length - 1] = s.seps[s.seps.length - 1] || dominantSep(s.seps);
  s.sequence += 1;
  s.lines.push({ id: `b${s.sequence}`, text: text.trim(), from });
  s.seps.push('');
}

/** 一段：左边是上移、下移、删掉，右边是这一段的文字。只有这一段改了才重画 */
const BlockRow = memo(function BlockRow({ line, position, total, onText, onOp }) {
  return (
    <div className={`brow${line.from ? ' borrowed' : ''}`}>
      <div className="bops">
        <IconButton size="small" theme="borderless" type="tertiary" icon={<IconArrowUp />} disabled={position === 0} title="上移" aria-label="上移" onClick={() => onOp(line.id, 'up')} />
        <IconButton
          size="small"
          theme="borderless"
          type="tertiary"
          icon={<IconArrowDown />}
          disabled={position === total - 1}
          title="下移"
          aria-label="下移"
          onClick={() => onOp(line.id, 'down')}
        />
        <IconButton size="small" theme="borderless" type="tertiary" icon={<IconClose />} title="删掉这一段" aria-label="删掉这一段" onClick={() => onOp(line.id, 'del')} />
      </div>
      <TextArea className="btext" value={line.text} autosize onChange={(value) => onText(line.id, value)} spellCheck={false} aria-label={`第 ${position + 1} 段`} />
      {line.from ? (
        <Tag className="bfrom" size="small" color="cyan" type="ghost">
          {line.from}
        </Tag>
      ) : null}
    </div>
  );
});

export default function DetailSheet() {
  const id = useStore(uiStore, (state) => (state.sheet && state.sheet.type === 'detail' ? state.sheet.id : ''));
  const item = useStore(libraryStore, (state) => (id ? state.byID.get(id) || null : null));
  const favorite = useStore(libraryStore, (state) => !!id && state.favoriteSet.has(id));
  const sources = useStore(libraryStore, (state) => state.sources);
  const model = useCurrentModel();
  const [tab, setTab] = useState('edit');
  const [detail, setDetail] = useState(null);
  const [loadingOriginal, setLoadingOriginal] = useState(false);
  // 修改都记在 session 对象里，改完让界面重画一次
  const [, repaint] = useReducer((count) => count + 1, 0);
  const sessionRef = useRef(null);

  const open = !!id;
  const session = item ? sessionFor(item) : null;
  sessionRef.current = session;

  // 这一条没了（比如从「我的」里删掉了）：面板关掉。换了一条：回到「改一改」
  useEffect(() => {
    if (open && !item) closeSheet();
  }, [open, item]);
  useEffect(() => {
    setTab('edit');
  }, [id]);

  useEffect(() => {
    if (!id) return undefined;
    let alive = true;
    setDetail(sessions.has(id) ? sessions.get(id).detail : null);
    promptDetail(id)
      .then((data) => {
        if (!alive) return;
        setDetail(data);
        if (sessions.has(id)) sessions.get(id).detail = data;
      })
      .catch((error) => toast.warning(`相似提示词与写法指南没取到：${explain(error)}`));
    return () => {
      alive = false;
    };
  }, [id]);

  /* ---------- 对这一条的修改 ---------- */

  const editLine = useCallback((lineID, op, value) => {
    const s = sessionRef.current;
    if (!s) return;
    const index = s.lines.findIndex((line) => line.id === lineID);
    if (index < 0) return;
    if (op === 'text') {
      s.lines[index] = { ...s.lines[index], text: value };
    } else if (op === 'del') {
      s.lines.splice(index, 1);
      s.seps.splice(index, 1);
    } else if (op === 'up' && index > 0) {
      [s.lines[index - 1], s.lines[index]] = [s.lines[index], s.lines[index - 1]];
    } else if (op === 'down' && index < s.lines.length - 1) {
      [s.lines[index + 1], s.lines[index]] = [s.lines[index], s.lines[index + 1]];
    }
    repaint();
  }, []);
  const onText = useCallback((lineID, value) => editLine(lineID, 'text', value), [editLine]);
  const onOp = useCallback((lineID, op) => editLine(lineID, op), [editLine]);

  const setLanguage = (lang) => {
    const s = sessionRef.current;
    if (!s) return;
    if (lang === 'both') {
      s.hidden.clear();
    } else {
      const keep = languageKeep(
        s.lines.map((line) => line.text),
        lang,
      );
      // 删改过分段标记之后可能分不出语言了：那就什么都不做
      if (!keep) {
        toast.warning('已经找不到 [中文] / [English] 的分段标记了');
        return;
      }
      s.hidden = new Set(s.lines.filter((_, index) => !keep.has(index)).map((line) => line.id));
    }
    s.lang = lang;
    s.shown = EDITOR_PAGE;
    repaint();
  };

  const reset = () => {
    const s = sessionRef.current;
    if (!s) return;
    const detailBefore = s.detail;
    sessions.set(s.id, { ...createSession(s.item), detail: detailBefore });
    repaint();
  };

  const addPhrase = (phrase) => {
    const s = sessionRef.current;
    if (!s) return;
    appendLine(s, phrase);
    s.shown = Infinity;
    repaint();
    // 焦点落到新加的那一段上
    requestAnimationFrame(() => {
      const rows = document.querySelectorAll('.sheet-main .brow');
      const last = rows[rows.length - 1];
      if (last) {
        last.scrollIntoView({ block: 'center', behavior: 'smooth' });
        last.querySelector('textarea')?.focus();
      }
    });
  };

  /** 展开一条相似提示词的句子。全文要走详情接口取一次 */
  const toggleSimilar = async (hitID) => {
    const s = sessionRef.current;
    if (!s) return;
    if (s.expanded.has(hitID)) {
      s.expanded.delete(hitID);
      repaint();
      return;
    }
    s.expanded.add(hitID);
    repaint();
    if (s.borrowed.has(hitID)) return;
    try {
      const data = await promptDetail(hitID);
      if (sessionRef.current !== s) return;
      s.borrowed.set(hitID, splitPrompt(data.prompt).blocks);
    } catch (error) {
      s.expanded.delete(hitID);
      toast.warning(`没取到这条的全文：${explain(error)}`);
    }
    if (sessionRef.current === s) repaint();
  };

  const borrow = (hitID, index) => {
    const s = sessionRef.current;
    if (!s) return;
    const block = (s.borrowed.get(hitID) || [])[index];
    if (!block || s.taken.has(`${hitID}:${index}`)) return;
    const source = ((s.detail && s.detail.similar) || []).find((hit) => hit.id === hitID);
    s.taken.add(`${hitID}:${index}`);
    appendLine(s, block, `借自「${(source && source.title) || hitID}」`);
    repaint();
    toast.success('已加到你这份修改的末尾，到「改一改」里可以挪位置');
  };

  /* ---------- 填入、优化、原图 ---------- */

  const apply = (mode) => {
    if (!session) return;
    setPrompt(previewText(session), { mode, negative: session.item.negative, source: session.item.title });
    if (mode === 'replace') closeSheet();
  };

  const refine = () => {
    // 以这里改好的版本为起点（没改过就是原文）；优化面板会顶掉这个面板
    if (!session) return;
    showRefine({ text: previewText(session), source: `「${session.item.title}」${dirty(session) ? '里改好的内容' : '的原文'}` });
  };

  const viewOriginal = async () => {
    if (!item || loadingOriginal) return;
    setLoadingOriginal(true);
    try {
      showLightbox([{ src: await originalURL(item.id), alt: item.title }]);
    } catch (error) {
      // 取不到原图（离线、这一条本来就没有）：先看缩略图
      toast.warning(`原图没取到（需要能访问 GitHub）：${explain(error)}。先看缩略图`);
      showLightbox([{ src: thumbURL(item), alt: item.title }]);
    } finally {
      setLoadingOriginal(false);
    }
  };

  if (!session) return null;

  const s = session;
  const current = item;
  const mine = sourceOf(current) === 'custom';
  const changed = dirty(s);
  const preview = previewText(s);
  const active = activeOf(s);
  const shown = active.slice(0, s.shown);
  const similar = (detail && detail.similar) || [];
  const templates = (detail && detail.templates) || [];
  const limit = (model && model.promptLimit) || 0;
  const source = sources.find((entry) => entry.id === sourceOf(current));
  const link = httpURL(current.sourceURL);
  const picture = thumbURL(current);

  const title = (
    <div className="sheet-head">
      <div>
        <Typography.Title heading={5} className="sheet-title">
          {current.title}
          {current.featured ? (
            <Tag size="small" color="amber">
              精选
            </Tag>
          ) : null}
          {mine ? (
            <Tag size="small" color="cyan">
              我的
            </Tag>
          ) : null}
        </Typography.Title>
        <div className="sheet-sub">
          <Tag size="small" color="blue" type="ghost">
            {getCategoryName(current.category)}
          </Tag>
          {source ? <Typography.Text type="tertiary" size="small">{source.name}</Typography.Text> : null}
          {current.credit ? (
            <Typography.Text type="tertiary" size="small" title="案例作者">
              {current.credit}
            </Typography.Text>
          ) : null}
          {link ? (
            <Typography.Text size="small" link href={link} target="_blank" rel="noopener noreferrer">
              原帖 ↗
            </Typography.Text>
          ) : null}
          <Typography.Text type="tertiary" size="small">
            {countChars(current.prompt).toLocaleString()} 字
          </Typography.Text>
        </div>
      </div>
    </div>
  );

  const toolbar = (
    <div className="sheet-toolbar">
      <Button
        theme="borderless"
        type={favorite ? 'warning' : 'tertiary'}
        icon={favorite ? <IconStar style={{ color: 'var(--semi-color-warning)' }} /> : <IconStarStroked />}
        onClick={() => toggleFavorite(current.id)}
        aria-label={favorite ? '取消收藏' : '收藏'}
        title={favorite ? '取消收藏' : '收藏'}
      />
      <Button theme="light" icon={<IconCopy />} onClick={() => copyText(preview, '已复制这条提示词')}>
        复制
      </Button>
      {mine ? (
        <Popconfirm
          title={`从「我的」里删除「${current.title}」？`}
          okType="danger"
          okText="删除"
          cancelText="取消"
          onConfirm={async () => {
            if (await removeCustomPrompt(current.id)) closeSheet();
          }}
        >
          <Button theme="light" type="danger" icon={<IconDelete />}>
            删除
          </Button>
        </Popconfirm>
      ) : null}
      <Button theme="light" onClick={() => apply('append')} title="接在提示词框现有内容的后面">
        追加
      </Button>
      <Button
        theme="light"
        type="primary"
        icon={<IconAIWandLevel2 />}
        onClick={refine}
        title={`让 AI 套用这条的风格与结构，嵌入你指定的内容写出一条新提示词${changed ? '（以你改过的版本为模板）' : ''}；也可以按其他方向改写。会调用一次对话模型`}
      >
        AI 优化
      </Button>
      <Button theme="solid" type="primary" onClick={() => apply('replace')} title={`替换提示词框的内容${changed ? '（用你改过的版本）' : ''}`}>
        {changed ? '填入修改版' : '填入'}
      </Button>
    </div>
  );

  const editTab = (
    <>
      {s.slots.length ? (
        <div className="slots">
          <div className="slots-head">
            <Typography.Text strong size="small">
              变量 {s.slots.length} 处
            </Typography.Text>
            <Typography.Text type="tertiary" size="small">
              案例作者留的可替换部分。填入时换成你写的值，不改就是默认值
            </Typography.Text>
            <Switch
              checked={s.keepSlots}
              onChange={(value) => {
                s.keepSlots = value;
                repaint();
              }}
              size="small"
              aria-label="保留变量的原写法"
            />
            <Typography.Text type="tertiary" size="small">
              保留 {'{argument …}'} 的原写法
            </Typography.Text>
          </div>
          <div className="slots-grid">
            {s.slots.map((slot, index) => (
              <label className="slot" key={`${slot.name}-${index}`}>
                <span>{slot.name}</span>
                <Input
                  value={slot.value || slot.fallback}
                  placeholder={slot.fallback}
                  spellCheck={false}
                  onChange={(value) => {
                    s.slots[index] = { ...slot, value };
                    repaint();
                  }}
                />
              </label>
            ))}
          </div>
        </div>
      ) : null}

      {s.bilingual ? (
        <div className="langs">
          <Typography.Text type="tertiary" size="small">
            这条分了 [中文] / [English] 两段，一般只发一种语言就够了：
          </Typography.Text>
          <RadioGroup type="button" buttonSize="small" value={s.lang} options={LANGUAGE_OPTIONS} onChange={(event) => setLanguage(event.target.value)} aria-label="保留的语言" />
        </div>
      ) : null}

      <div className="editor-head">
        <Typography.Text type="tertiary" size="small">
          {active.length} 段 · <Typography.Text strong>{countChars(preview).toLocaleString()}</Typography.Text> 字
        </Typography.Text>
        <Typography.Text type="tertiary" size="small">
          每一段都能改、删、调顺序；改完点上方「填入」
        </Typography.Text>
      </div>
      <div className="blocks">
        {shown.length ? (
          shown.map(({ line }, position) => (
            <BlockRow key={line.id} line={line} position={position} total={active.length} onText={onText} onOp={onOp} />
          ))
        ) : (
          <Typography.Text type="tertiary">已经没有段落了</Typography.Text>
        )}
      </div>
      {active.length > s.shown ? (
        <Button
          theme="light"
          block
          style={{ marginTop: 8 }}
          onClick={() => {
            s.shown = Infinity;
            repaint();
          }}
        >
          显示全部 {active.length} 段
        </Button>
      ) : null}

      <Collapse style={{ marginTop: 12 }}>
        <Collapse.Panel header="常用补充（镜头、光线、质感……点一下加到末尾，再挪到想要的位置）" itemKey="quick">
          <div className="quick-groups">
            {QUICK_PHRASES.map((group) => (
              <div className="quick-group" key={group.group}>
                <b>{group.group}</b>
                {group.items.map((phrase) => (
                  <Button key={phrase} theme="light" type="tertiary" size="small" onClick={() => addPhrase(phrase)}>
                    {phrase}
                  </Button>
                ))}
              </div>
            ))}
          </div>
        </Collapse.Panel>
      </Collapse>

      <Collapse style={{ marginTop: 8 }} defaultActiveKey={active.length > 12 ? [] : ['preview']}>
        <Collapse.Panel
          header={
            <>
              拼起来的样子
              {limit && countChars(preview) > limit ? (
                <span className="warn" style={{ marginLeft: 8 }}>
                  超出模型上限 {limit.toLocaleString()} 字，发出去会被截断
                </span>
              ) : null}
            </>
          }
          itemKey="preview"
        >
          <pre className="preview">{preview}</pre>
        </Collapse.Panel>
      </Collapse>

      {changed ? (
        <Button theme="borderless" type="primary" style={{ marginTop: 8 }} onClick={reset}>
          撤销全部修改，回到原文
        </Button>
      ) : null}
    </>
  );

  const similarTab = !detail ? (
    <Typography.Text type="tertiary">正在找相似的提示词…</Typography.Text>
  ) : !similar.length ? (
    <Typography.Text type="tertiary">库里没有找到与它相近的提示词</Typography.Text>
  ) : (
    <>
      <Typography.Paragraph type="tertiary" size="small">
        同一类画面、用词相近的排在前面。「看句子」把它的分段展开，点一句就借到你这份修改里
      </Typography.Paragraph>
      {similar.map((hit) => {
        const expanded = s.expanded.has(hit.id);
        const blocks = s.borrowed.get(hit.id);
        const thumb = thumbURL(hit);
        return (
          <div className="sim" key={hit.id}>
            <div className="sim-row">
              <div className="pthumb">
                {thumb ? (
                  <img src={thumb} alt="" loading="lazy" decoding="async" onClick={() => showLightbox([{ src: thumb, alt: hit.title }])} style={{ cursor: 'zoom-in' }} />
                ) : (
                  <span>P</span>
                )}
              </div>
              <div className="sim-body">
                <Typography.Text strong>{hit.title}</Typography.Text>
                <div className="pmeta">
                  <Tag size="small" color="blue" type="ghost">
                    {hit.categoryName || getCategoryName(hit.category)}
                  </Tag>
                  {hit.length ? <span className="plen">{hit.length.toLocaleString()} 字</span> : null}
                </div>
                <Typography.Paragraph type="tertiary" size="small" style={{ margin: '4px 0 0' }}>
                  {hit.snippet || ''}
                </Typography.Paragraph>
              </div>
              <div className="sim-ops">
                <Button size="small" theme="borderless" type="primary" onClick={() => openDetail(hit.id)}>
                  打开
                </Button>
                <Button size="small" theme="borderless" type="primary" onClick={() => toggleSimilar(hit.id)}>
                  {expanded ? '收起' : '看句子'}
                </Button>
              </div>
            </div>
            {expanded ? (
              <div className="sim-blocks">
                {blocks ? (
                  blocks.map((block, index) => (
                    <Button
                      key={index}
                      theme="light"
                      type={s.taken.has(`${hit.id}:${index}`) ? 'primary' : 'tertiary'}
                      size="small"
                      icon={s.taken.has(`${hit.id}:${index}`) ? <IconTick /> : null}
                      onClick={() => borrow(hit.id, index)}
                    >
                      {s.taken.has(`${hit.id}:${index}`) ? '已借 ' : '+ '}
                      {block.length > 220 ? `${block.slice(0, 220)}…` : block}
                    </Button>
                  ))
                ) : (
                  <Typography.Text type="tertiary" size="small">
                    正在取它的全文…
                  </Typography.Text>
                )}
              </div>
            ) : null}
          </div>
        );
      })}
    </>
  );

  const guideTab = !detail ? (
    <Typography.Text type="tertiary">正在取这一类的写法指南…</Typography.Text>
  ) : !templates.length ? (
    <Typography.Text type="tertiary">这一类还没有整理写法指南。可以看看「相似提示词」里别人是怎么写的</Typography.Text>
  ) : (
    templates.map((template) => {
      const examples = (template.exampleCases || []).map((exampleID) => libraryStore.get().byID.get(exampleID)).filter(Boolean);
      return (
        <Card className="guide" key={template.id} title={template.title} headerLine={false}>
          <Typography.Paragraph type="tertiary" size="small">
            {template.description}
          </Typography.Paragraph>
          {template.useWhen ? (
            <div className="guide-line">
              <b>什么时候用</b>
              <span>{template.useWhen}</span>
            </div>
          ) : null}
          {template.guidance && template.guidance.length ? (
            <div className="guide-line">
              <b>要点</b>
              <ul>
                {template.guidance.map((line) => (
                  <li key={line}>{line}</li>
                ))}
              </ul>
            </div>
          ) : null}
          {template.pitfalls && template.pitfalls.length ? (
            <div className="guide-line pit">
              <b>常见的坑</b>
              <ul>
                {template.pitfalls.map((line) => (
                  <li key={line}>{line}</li>
                ))}
              </ul>
            </div>
          ) : null}
          {examples.length ? (
            <div className="guide-examples">
              <Typography.Text type="tertiary" size="small">
                范例案例：
              </Typography.Text>
              {examples.map((example) => (
                <Button key={example.id} size="small" theme="borderless" type="primary" onClick={() => openDetail(example.id)}>
                  {example.title}
                </Button>
              ))}
            </div>
          ) : null}
        </Card>
      );
    })
  );

  return (
    <SideSheet
      className="sheet"
      title={title}
      visible={open}
      onCancel={closeSheet}
      width={640}
      placement="right"
      maskClosable={false}
      closeOnEsc={false}
      keepDOM={false}
      headerStyle={{ paddingRight: 48 }}
      bodyStyle={{ display: 'flex', flexDirection: 'column', padding: 0, overflow: 'hidden' }}
    >
      {toolbar}
      {picture ? (
        <div className="sheet-picture">
          <img src={picture} alt={current.title} onClick={viewOriginal} />
          <div className="sheet-picture-ops">
            <Button size="small" theme="solid" icon={<IconExpand />} loading={loadingOriginal} onClick={viewOriginal}>
              查看原图
            </Button>
          </div>
        </div>
      ) : null}
      {/* 换页签时整块重画，滚动回到顶部 */}
      <div className="sheet-main" key={tab}>
        <Tabs activeKey={tab} onChange={setTab} type="line" keepDOM={false}>
          <Tabs.TabPane
            tab={
              <>
                改一改{s.taken.size ? <span className="muted small"> · 借了 {s.taken.size} 句</span> : null}
              </>
            }
            itemKey="edit"
          >
            {editTab}
          </Tabs.TabPane>
          <Tabs.TabPane tab={`相似提示词${detail ? ` · ${similar.length}` : ''}`} itemKey="similar">
            {similarTab}
          </Tabs.TabPane>
          <Tabs.TabPane tab="写法指南" itemKey="guide">
            {guideTab}
          </Tabs.TabPane>
        </Tabs>
      </div>
    </SideSheet>
  );
}
