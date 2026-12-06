// 结果区：画布上正在显示的那条记录（刚提交的、生成中的、失败的历史里的）。点图放大；多张时下面有小图可以切换

import { useEffect, useState } from 'react';
import { Button, Spin, Typography } from '@douyinfe/semi-ui';
import { IconDownload, IconExpand, IconImage, IconRefresh, IconRestart } from '@douyinfe/semi-icons';
import { useStore } from '../lib/createStore.js';
import { sizeText } from '../store/params.js';
import { addFromURL } from '../store/refs.js';
import { generate, refill, studioStore } from '../store/studio.js';
import { showLightbox } from '../store/ui.js';

const extOf = (format) => (format === 'jpeg' ? 'jpg' : format);

export default function ResultView() {
  const current = useStore(studioStore, (state) => state.current);
  const [picked, setPicked] = useState(0);

  // 换了一条记录就先看第一张
  useEffect(() => {
    setPicked(0);
  }, [current]);

  if (!current) {
    return (
      <div className="canvas-inner empty-state">
        <Typography.Title heading={6} style={{ marginBottom: 4 }}>
          还没有生成结果
        </Typography.Title>
        <Typography.Text type="tertiary" size="small">
          写一条提示词，或从左侧提示词库挑一条，带上一张参考图也行
        </Typography.Text>
      </div>
    );
  }

  // 还在后台生成：先把提示词摆出来，图好了会自动换上
  if (current.status === 'running') {
    return (
      <div className="canvas-inner empty-state" data-testid="result-running">
        <Spin size="middle" />
        <Typography.Title heading={6} style={{ margin: '12px 0 4px' }}>
          正在生成…
        </Typography.Title>
        <Typography.Text type="tertiary" size="small" className="pending-prompt">
          {current.prompt.slice(0, 120)}
        </Typography.Text>
      </div>
    );
  }

  // 生成失败：把原因摆出来，可以按原参数重来一次
  if (current.status === 'failed') {
    const retry = async () => {
      await refill(current);
      generate();
    };
    return (
      <div className="canvas-inner empty-state" data-testid="result-failed">
        <Typography.Title heading={6} type="danger" style={{ marginBottom: 4 }}>
          生成失败
        </Typography.Title>
        <Typography.Text type="tertiary" size="small" className="pending-prompt">
          {current.error || '上游没有说明原因'}
        </Typography.Text>
        <div className="result-actions">
          <Button theme="light" icon={<IconRefresh />} onClick={retry} title="把这条的提示词与参数填回界面，重新提交一次">
            重新生成
          </Button>
        </div>
      </div>
    );
  }

  const images = current.images || [];
  const first = images[picked] || images[0];
  const used = current.references || [];
  const size = sizeText(current);
  const parts = [current.model];
  if (size) parts.push(size);
  if (current.quality) parts.push(current.quality);
  if (current.count > 1) parts.push(`${current.count} 张`);
  if (current.inferenceMs) parts.push(`耗时 ${(current.inferenceMs / 1000).toFixed(1)}s`);
  // 文件存到了别的目录：站内没有预览，只告诉存在哪
  const meta = first ? parts.join(' · ') : `已生成 ${current.files.length} 张，保存在：${current.files[0] || ''}`;

  const zoom = () => showLightbox(images.map((src, index) => ({ src, alt: `第 ${index + 1} 张` })), images.indexOf(first));

  return (
    <div className="canvas-inner result">
      <div className="result-frame">
        {first ? <img src={first} alt={current.prompt.slice(0, 80)} onClick={zoom} /> : null}
      </div>
      {images.length > 1 ? (
        <div className="thumbs">
          {images.map((url, index) => (
            <button type="button" key={url} className={url === first ? 'active' : ''} onClick={() => setPicked(index)} aria-label={`第 ${index + 1} 张`} title={`第 ${index + 1} 张`}>
              <img src={url} alt="" loading="lazy" />
            </button>
          ))}
        </div>
      ) : null}
      {used.length ? (
        <div className="result-used">
          <Typography.Text type="tertiary" size="small">
            参考图 {used.length} 张
          </Typography.Text>
          {used.map((record) => (
            <img key={record.image} src={record.image} alt="参考图" loading="lazy" title="这次生成用的参考图" />
          ))}
        </div>
      ) : null}
      <Typography.Text type="tertiary" size="small" className="result-meta">
        {meta}
      </Typography.Text>
      <div className="result-actions">
        {first ? (
          <>
            <Button theme="light" icon={<IconExpand />} onClick={zoom}>
              放大
            </Button>
            <a href={first} download={`image-${current.id}.${extOf(current.format)}`} className="result-download">
              <Button theme="light" icon={<IconDownload />}>下载</Button>
            </a>
            <Button
              theme="light"
              icon={<IconImage />}
              title="把这张图当作参考图再生成一张"
              onClick={() => addFromURL(first, { name: `result-${current.id}.png` })}
            >
              用作参考图
            </Button>
          </>
        ) : null}
        <Button theme="light" icon={<IconRestart />} title="把这次用过的参数和参考图填回界面" onClick={() => refill(current)}>
          填回参数
        </Button>
      </div>
    </div>
  );
}
