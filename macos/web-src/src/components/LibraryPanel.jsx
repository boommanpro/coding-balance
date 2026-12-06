// 左栏：提示词库。整个库一次取回，搜索、筛选、排序都在浏览器里即时完成（见 lib/search.js）。
// 库里的文字都来自第三方，经 React 转义后才进页面；原帖链接只放行 http(s) 地址。
// 一次只画一页，滚到底再画下一页：上千张缩略图一次全画出来会卡

import { memo, useEffect, useMemo, useRef, useState } from 'react';
import { Banner, Button, Empty, Input, Popover, Progress, Radio, RadioGroup, Select, Skeleton, Tag, Typography } from '@douyinfe/semi-ui';
import { IconGridView, IconList, IconPlus, IconRefresh, IconSearch, IconStar } from '@douyinfe/semi-icons';
import { useStore } from '../lib/createStore.js';
import { searchPrompts } from '../lib/search.js';
import {
  formatTime,
  getCategoryName,
  libraryStore,
  libraryUpdateStore,
  loadLibrary,
  relevantCategories,
  setLibraryMode,
  setLibraryView,
  sourceOf,
  sourceTabName,
  thumbURL,
  toggleFavorite,
  updateLibrary,
} from '../store/library.js';
import { openAddPrompt, openDetail, uiStore } from '../store/ui.js';
import { Highlight, lengthLabel } from './common.jsx';

const PAGE = 60;
const popup = () => document.body;
/** 固定的三个页签排在前面，应用里后来导入的来源跟在后面 */
const FIRST_TABS = ['awesome', 'builtin', 'custom'];

const STATUS_TEXT = { waiting: '等待', running: '更新中', done: '完成', failed: '失败', skipped: '跳过' };
const STATUS_COLOR = { waiting: 'grey', running: 'blue', done: 'green', failed: 'red', skipped: 'grey' };

function useLibrarySearch() {
  const items = useStore(libraryStore, (state) => state.items);
  const favorites = useStore(libraryStore, (state) => state.favoriteSet);
  const query = useStore(libraryStore, (state) => state.query);
  const source = useStore(libraryStore, (state) => state.source);
  const category = useStore(libraryStore, (state) => state.category);
  const favoritesOnly = useStore(libraryStore, (state) => state.favoritesOnly);
  const categories = useStore(libraryStore, (state) => state.categories);
  return useMemo(
    () => searchPrompts({ items, categoryName: getCategoryName, favorites, query, source, category, favoritesOnly }),
    [items, favorites, query, source, category, favoritesOnly, categories],
  );
}

/** 各来源的页签：只列库里有内容的 */
function useSourceTabs() {
  const items = useStore(libraryStore, (state) => state.items);
  const sources = useStore(libraryStore, (state) => state.sources);
  return useMemo(() => {
    const present = new Set(items.map(sourceOf));
    const order = [...FIRST_TABS, ...sources.map((entry) => entry.id).filter((id) => !FIRST_TABS.includes(id)), ...present];
    const ids = ['all', ...new Set(order)].filter((id) => id === 'all' || present.has(id));
    return ids.map((id) => ({ id, name: id === 'all' ? '全部' : sourceTabName(id) }));
  }, [items, sources]);
}

/** 当前来源下用得上的分类。库里一条都没有的不列；搜了之后一条都没命中的也不列 */
function useCategoryOptions(search) {
  const source = useStore(libraryStore, (state) => state.source);
  const items = useStore(libraryStore, (state) => state.items);
  const query = search.tokens.length > 0;
  return useMemo(
    () =>
      relevantCategories(source)
        .filter((category) => items.some((item) => item.category === category.id))
        .filter((category) => !query || search.counts.has(category.id))
        .map((category) => ({ value: category.id, label: `${category.name}（${search.counts.get(category.id) || 0}）` })),
    [source, items, query, search],
  );
}

const PromptCard = memo(function PromptCard({ hit, tokens, image, favorite, active }) {
  const item = hit.item;
  const mine = sourceOf(item) === 'custom';
  return (
    <div
      className={`pcard${active ? ' active' : ''}`}
      data-id={item.id}
      role="button"
      tabIndex={0}
      aria-label={item.title}
      onClick={() => openDetail(item.id)}
      onKeyDown={(event) => {
        if (event.key !== 'Enter' && event.key !== ' ') return;
        event.preventDefault();
        openDetail(item.id);
      }}
    >
      <div className="pthumb">
        {image ? <img src={image} alt="" loading="lazy" decoding="async" /> : <span>{getCategoryName(item.category).slice(0, 1)}</span>}
      </div>
      <div className="pbody">
        <div className="ptitle">
          <span className="ptitle-text">
            <Highlight text={item.title} tokens={tokens} />
          </span>
          {item.featured ? (
            <Tag size="small" color="amber">
              精选
            </Tag>
          ) : null}
          {mine ? (
            <Tag size="small" color="cyan">
              我的
            </Tag>
          ) : null}
        </div>
        <div className="pmeta">
          <Tag size="small" color="blue" type="ghost" className="pcat">
            {getCategoryName(item.category)}
          </Tag>
          {item.prompt.length >= 400 ? (
            <span className="plen" title="提示词长度">
              {lengthLabel(item.prompt)}
            </span>
          ) : null}
          {item.credit ? (
            <span className="pcredit" title="作者">
              {item.credit}
            </span>
          ) : null}
        </div>
        <div className="psnip">
          <Highlight text={hit.snippet} tokens={tokens} />
        </div>
      </div>
      <Button
        className={`star${favorite ? ' on' : ''}`}
        theme="borderless"
        type="tertiary"
        size="small"
        icon={<IconStar style={{ color: favorite ? 'var(--semi-color-warning)' : 'var(--semi-color-text-2)' }} />}
        aria-label={favorite ? '取消收藏' : '收藏'}
        onClick={(event) => {
          event.stopPropagation();
          toggleFavorite(item.id);
        }}
      />
    </div>
  );
});

/** 「更新」按钮与它弹出的一块：上次导入时间、各来源的条数与状态、进度与结果 */
function LibraryUpdater() {
  const [open, setOpen] = useState(false);
  const status = useStore(libraryUpdateStore);
  const items = useStore(libraryStore, (state) => state.items);
  const sources = useStore(libraryStore, (state) => state.sources);
  const importedAt = useStore(libraryStore, (state) => state.importedAt);
  const counts = useMemo(() => {
    const map = new Map();
    for (const item of items) map.set(sourceOf(item), (map.get(sourceOf(item)) || 0) + 1);
    return map;
  }, [items]);

  // 失败的说明已经记在状态里，弹出的那一块会显示
  const start = () => updateLibrary().catch(() => {});

  const rows = status.sources.length
    ? status.sources.map((entry) => ({
        key: entry.id,
        name: entry.name,
        status: entry.status,
        text:
          entry.status === 'failed'
            ? entry.note || '失败'
            : [`${entry.count ?? 0} 条`, entry.added ? `新增 ${entry.added}` : '', entry.updated ? `更新 ${entry.updated}` : '', entry.duplicates ? `重复 ${entry.duplicates} 条不收` : '']
                .filter(Boolean)
                .join(' · '),
      }))
    : sources.map((entry) => ({ key: entry.id, name: entry.name, status: 'done', text: `${counts.get(entry.id) || 0} 条` }));
  const failed = (status.result && status.result.failedSources) || [];
  const missing = (status.result && status.result.missingThumbs) || 0;
  const unavailable = (status.result && status.result.unavailableThumbs) || 0;
  const missingNote = missing ? `；还有 ${missing} 张缩略图没下载到，下次更新时补上` : '';
  const unavailableNote = unavailable ? `；有 ${unavailable} 张预览图在来源处已经打不开（图被删了或者不是图片），不影响提示词的使用` : '';

  const content = (
    <div className="lib-update">
      <Typography.Title heading={6}>更新提示词库</Typography.Title>
      <Typography.Text type="tertiary" size="small">
        {importedAt ? `上次导入：${formatTime(importedAt)}` : '还没有在应用里更新过'} · 现在一共 {items.length.toLocaleString()} 条
      </Typography.Text>
      <div className="lib-update-sources">
        {rows.map((row) => (
          <div className="lib-update-source" key={row.key}>
            <Tag size="small" color={STATUS_COLOR[row.status] || 'grey'}>
              {STATUS_TEXT[row.status] || row.status}
            </Tag>
            <span className="lib-update-name" title={row.name}>
              {row.name}
            </span>
            <Typography.Text type="tertiary" size="small">
              {row.text}
            </Typography.Text>
          </div>
        ))}
      </div>
      {status.running ? (
        <div>
          <Progress percent={status.percent} showInfo={false} aria-label="更新进度" />
          <Typography.Text type="tertiary" size="small">
            {status.step}
          </Typography.Text>
        </div>
      ) : null}
      {status.error ? <Banner type="danger" closeIcon={null} description={status.error} /> : null}
      {status.result ? (
        <Banner
          type={failed.length ? 'warning' : 'success'}
          closeIcon={null}
          description={
            failed.length
              ? `更新完成，但有 ${failed.length} 个来源没拉到：${failed.join('、')}。这几家沿用上一次的内容，其余来源照常更新${missingNote}${unavailableNote}`
              : `更新完成：一共 ${status.result.total.toLocaleString()} 条，新增 ${status.result.added} 条，更新 ${status.result.updated} 条，用时 ${status.result.seconds} 秒${missingNote}${unavailableNote}`
          }
        />
      ) : null}
      <Typography.Paragraph type="tertiary" size="small">
        从各个开源仓库的最新版本重新导入案例与缩略图，收藏与自己添加的不受影响。需要能访问 GitHub。
        <br />
        第一次要把新来源的八百多张缩略图下载回来，差不多五百 MB，网速好时一两分钟、慢时十几分钟；之后只下载新来的，很快。
        <br />
        直连 GitHub 不稳时在应用的设置里填上网络代理。缩略图最多下载 20 分钟，到点没下载到的先不显示预览图，下次更新时补上。
        <br />
        个别案例的图在来源处已经被删了，这几条一直没有预览图。
      </Typography.Paragraph>
      <Button theme="solid" type="primary" loading={status.running} onClick={start}>
        {status.running ? '正在更新…' : '立即更新'}
      </Button>
    </div>
  );

  return (
    <Popover trigger="click" position="bottomLeft" showArrow visible={open} onVisibleChange={setOpen} content={content}>
      <Button theme="borderless" type="tertiary" size="small" icon={<IconRefresh spin={status.running} />}>
        更新
      </Button>
    </Popover>
  );
}

export default function LibraryPanel() {
  const status = useStore(libraryStore, (state) => state.status);
  const error = useStore(libraryStore, (state) => state.error);
  const favorites = useStore(libraryStore, (state) => state.favoriteSet);
  const query = useStore(libraryStore, (state) => state.query);
  const source = useStore(libraryStore, (state) => state.source);
  const category = useStore(libraryStore, (state) => state.category);
  const favoritesOnly = useStore(libraryStore, (state) => state.favoritesOnly);
  const flash = useStore(libraryStore, (state) => state.flash);
  const mode = useStore(libraryStore, (state) => state.mode);
  const activeID = useStore(uiStore, (state) => (state.sheet && state.sheet.type === 'detail' ? state.sheet.id : ''));
  const searchTick = useStore(uiStore, (state) => state.searchTick);

  const search = useLibrarySearch();
  const tabs = useSourceTabs();
  const categoryOptions = useCategoryOptions(search);

  const listRef = useRef(null);
  const sentinelRef = useRef(null);
  const [limit, setLimit] = useState(PAGE);

  // 换了条件回到第一页、滚回顶部
  useEffect(() => {
    setLimit(PAGE);
    if (listRef.current) listRef.current.scrollTop = 0;
  }, [search]);

  // 滚到底就多画一页
  useEffect(() => {
    const node = sentinelRef.current;
    if (!node) return undefined;
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) setLimit((count) => count + PAGE);
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [limit, search.results.length]);

  // 随机灵感选中的那一条：亮着的时候滚到眼前。它还没画出来（在后面的页里）就先多画几页
  useEffect(() => {
    if (!flash) return;
    const index = search.results.findIndex((hit) => hit.item.id === flash);
    if (index < 0) return;
    if (index >= limit) {
      setLimit(index + PAGE);
      return;
    }
    listRef.current?.querySelector(`.pcard[data-id=${JSON.stringify(flash)}]`)?.scrollIntoView({ block: 'nearest' });
  }, [flash, limit, search]);

  // ⌘K 或 / ：去搜索框
  useEffect(() => {
    if (!searchTick) return;
    // 只全选搜索框自己：面板里排在前面的 input 是排列方式的单选按钮，选它会把焦点抢走
    const field = document.getElementById('prompt-search');
    field?.focus();
    field?.select();
  }, [searchTick]);

  const shown = search.results.slice(0, limit);
  const more = limit < search.results.length;
  const total = search.results.length;
  const searching = search.tokens.length > 0;

  const onSource = (id) => {
    const patch = { source: id };
    if (category !== 'all' && !relevantCategories(id).some((entry) => entry.id === category)) patch.category = 'all';
    setLibraryView(patch);
  };

  const reset = () => {
    setLibraryView({ query: '', category: 'all', source: 'all', favoritesOnly: false });
  };

  let body;
  if (status === 'loading') {
    body = <Skeleton placeholder={<Skeleton.Paragraph rows={6} />} active />;
  } else if (status === 'error') {
    body = (
      <Empty title="提示词库加载失败" description={error} className="empty-list">
        <Button theme="solid" onClick={() => loadLibrary()}>
          重试
        </Button>
      </Empty>
    );
  } else if (!shown.length) {
    body = (
      <Empty
        title={favoritesOnly ? '收藏里还没有提示词' : '没有匹配的提示词'}
        description={searching ? '换个关键词，多个词之间用空格分开（都要命中）' : '这一类里还没有提示词'}
        className="empty-list"
      >
        <Button onClick={reset}>清空筛选条件</Button>
      </Empty>
    );
  } else {
    body = shown.map((hit) => (
      <PromptCard
        key={hit.item.id}
        hit={hit}
        tokens={search.tokens}
        image={thumbURL(hit.item)}
        favorite={favorites.has(hit.item.id)}
        active={hit.item.id === activeID || hit.item.id === flash}
      />
    ));
  }

  return (
    <aside className={`panel library${mode === 'grid' ? ' grid' : ''}`} id="library" aria-label="提示词库">
      <div className="panel-head">
        <Typography.Title heading={6} className="panel-title">
          提示词库
        </Typography.Title>
        <div className="panel-tools">
          <LibraryUpdater />
          <RadioGroup
            type="button"
            buttonSize="small"
            value={mode}
            onChange={(event) => setLibraryMode(event.target.value)}
            aria-label="排列方式"
          >
            <Radio value="list" title="列表" aria-label="列表">
              <IconList />
            </Radio>
            <Radio value="grid" title="图文" aria-label="图文">
              <IconGridView />
            </Radio>
          </RadioGroup>
        </div>
      </div>
      <Input
        id="prompt-search"
        value={query}
        onChange={(value) => setLibraryView({ query: value })}
        prefix={<IconSearch />}
        suffix={<kbd>⌘K</kbd>}
        placeholder="搜索标题、标签或提示词内容…"
        showClear
        autocomplete="off"
        aria-label="搜索提示词"
        onEnterPress={() => shown[0] && openDetail(shown[0].item.id)}
        onKeyDown={(event) => {
          if (event.key !== 'Escape') return;
          event.stopPropagation();
          if (query) setLibraryView({ query: '' });
          else document.getElementById('prompt-search')?.blur();
        }}
      />
      <div className="lib-filters">
        <Select
          aria-label="来源"
          value={source}
          onChange={(value) => onSource(value)}
          optionList={tabs.map((tab) => ({ value: tab.id, label: tab.name }))}
          getPopupContainer={popup}
        />
        <Select
          showClear={categoryOptions.length > 0}
          filter={categoryOptions.length > 6}
          disabled={!categoryOptions.length}
          placeholder={categoryOptions.length ? '全部分类' : '没有分类'}
          aria-label="分类"
          value={category === 'all' ? undefined : category}
          onChange={(value) => setLibraryView({ category: value || 'all' })}
          optionList={categoryOptions.length > 1 ? categoryOptions : categoryOptions.slice(0, 1)}
          getPopupContainer={popup}
        />
      </div>
      <div className="list-meta">
        <span>{searching ? `「${query.trim()}」匹配 ${total} 条` : `${total} 条`}</span>
        <span className="list-meta-ops">
          {searching ? '' : '点开一条，在它的基础上改'}
          <Button
            size="small"
            theme={favoritesOnly ? 'light' : 'borderless'}
            type={favoritesOnly ? 'warning' : 'tertiary'}
            icon={<IconStar style={{ color: favoritesOnly ? 'var(--semi-color-warning)' : 'var(--semi-color-text-2)' }} />}
            onClick={() => setLibraryView({ favoritesOnly: !favoritesOnly })}
            aria-pressed={favoritesOnly}
            title="只看收藏过的"
          >
            收藏
          </Button>
        </span>
      </div>
      <div className="prompt-list" id="prompt-list" role="list" ref={listRef}>
        {body}
        {more ? (
          <div className="list-more" ref={sentinelRef}>
            <Typography.Text type="tertiary" size="small">
              下拉加载更多…
            </Typography.Text>
          </div>
        ) : null}
      </div>
      <div className="library-foot">
        <Button theme="light" type="primary" block icon={<IconPlus />} onClick={() => openAddPrompt()}>
          添加我的提示词
        </Button>
      </div>
    </aside>
  );
}
