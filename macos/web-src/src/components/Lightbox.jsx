// 放大看图：结果、历史、参考图、提示词库的图都走这里。滚轮缩放、拖动、旋转、适应窗口、下载

import { ImagePreview } from '@douyinfe/semi-ui';
import { useStore } from '../lib/createStore.js';
import { closeLightbox, setLightboxIndex, uiStore } from '../store/ui.js';

const NONE = [];

export default function Lightbox() {
  const lightbox = useStore(uiStore, (state) => state.lightbox);
  const images = lightbox ? lightbox.images : NONE;
  const index = lightbox ? lightbox.index : 0;

  return (
    <ImagePreview
      src={images.map((image) => image.src)}
      visible={!!lightbox}
      onVisibleChange={(visible) => {
        if (!visible) closeLightbox();
      }}
      currentIndex={index}
      onChange={(next) => setLightboxIndex(next)}
      infinite={false}
      maxZoom={10}
      showTooltip
      prevTip="上一张"
      nextTip="下一张"
      zoomInTip="放大"
      zoomOutTip="缩小"
      rotateTip="旋转"
      downloadTip="下载"
      adaptiveTip="适应窗口"
      originTip="原始尺寸"
      setDownloadName={(src) => {
        const name = decodeURIComponent(String(src).split('/').pop() || 'image').split('?')[0];
        return name.includes('.') ? name : `${name}.jpg`;
      }}
    />
  );
}
