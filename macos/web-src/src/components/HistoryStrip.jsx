// 历史条：最近生成的记录。点图放大；点下面的说明回填提示词与参数；悬停还有「用作参考图」和删除

import { IconButton, Popconfirm, Spin, Tag, Typography } from '@douyinfe/semi-ui';
import { IconDelete, IconExpand, IconImage, IconRestart } from '@douyinfe/semi-icons';
import { useStore } from '../lib/createStore.js';
import { addFromURL } from '../store/refs.js';
import { sizeText } from '../store/params.js';
import { deleteHistory, refill, studioStore } from '../store/studio.js';
import { showLightbox } from '../store/ui.js';

const zoomOf = (item) => showLightbox((item.images || []).map((src, index) => ({ src, alt: `第 ${index + 1} 张` })));
const stop = (handler) => (event) => {
  event.stopPropagation();
  handler();
};

const HistoryItem = function HistoryItem({ item, current }) {
  const thumb = (item.images || [])[0];
  const size = sizeText(item);
  const used = (item.references || []).length;
  const running = item.status === 'running';
  const failed = item.status === 'failed';
  return (
    <div
      className={`h-item${current ? ' current' : ''}`}
      title={item.prompt.slice(0, 120)}
      tabIndex={0}
      role="button"
      aria-label={`历史记录：${item.prompt.slice(0, 40)}`}
      onClick={() => refill(item)}
      onKeyDown={(event) => {
        if (event.key !== 'Enter' && event.key !== ' ') return;
        event.preventDefault();
        refill(item);
      }}
    >
      {thumb ? (
        <img src={thumb} alt="" loading="lazy" decoding="async" onClick={stop(() => zoomOf(item))} />
      ) : (
        <div className={`noimage${running ? ' running' : ''}`} title={running ? '正在后台生成，好了自动显示' : '文件保存在其他目录'}>
          {running ? <Spin size="small" /> : item.files[0] || ''}
        </div>
      )}
      {running ? <div className="h-pending" title="正在后台生成，好了自动显示"><Spin size="small" /></div> : null}
      {item.count > 1 ? (
        <Tag className="h-badge" size="small" color="black" type="solid">
          ×{item.count}
        </Tag>
      ) : null}
      {failed ? (
        <Tag className="h-badge" size="small" color="red" type="solid" title={item.error || '生成失败'}>
          失败
        </Tag>
      ) : null}
      {used ? (
        <Tag className="h-badge h-badge-refs" size="small" color="cyan" type="solid" title={`带着 ${used} 张参考图生成的`}>
          参考 {used}
        </Tag>
      ) : null}
      <div className="h-ops">
        {thumb ? <IconButton size="small" theme="light" type="tertiary" icon={<IconExpand />} aria-label="放大" title="放大" onClick={stop(() => zoomOf(item))} /> : null}
        <IconButton size="small" theme="light" type="tertiary" icon={<IconRestart />} aria-label="回填" title="回填提示词与参数" onClick={stop(() => refill(item))} />
        {thumb ? (
          <IconButton
            size="small"
            theme="light"
            type="tertiary"
            icon={<IconImage />}
            aria-label="用作参考图"
            title="把这张图用作参考图"
            onClick={stop(() => addFromURL(thumb, { name: `history-${item.id}` }))}
          />
        ) : null}
        <Popconfirm
          title="删除这条记录？"
          content={running ? '这条还在生成中，删除后不再等待它的结果' : '连同默认目录里的图片一起删除'}
          okType="danger"
          okText="删除"
          cancelText="取消"
          onConfirm={() => deleteHistory(item.id)}
        >
          <IconButton size="small" theme="light" type="danger" icon={<IconDelete />} aria-label="删除" title="删除" onClick={(event) => event.stopPropagation()} />
        </Popconfirm>
      </div>
      <span className="cap">{item.model || '自动选模型'}{running ? ' · 生成中' : ''}{size ? ` · ${size}` : ''}</span>
    </div>
  );
};

export default function HistoryStrip() {
  const history = useStore(studioStore, (state) => state.history);
  const currentID = useStore(studioStore, (state) => (state.current ? state.current.id : ''));
  return (
    <div className="history-wrap">
      <div className="history-head">
        <Typography.Text strong>历史</Typography.Text>
        <Typography.Text type="tertiary" size="small">
          点图放大；点说明回填；悬停可「用作参考图」或删除
        </Typography.Text>
      </div>
      <div className="history" id="history">
        {history.length ? (
          history.map((item) => <HistoryItem key={item.id} item={item} current={item.id === currentID} />)
        ) : (
          <span className="history-empty">还没有生成记录</span>
        )}
      </div>
    </div>
  );
}
