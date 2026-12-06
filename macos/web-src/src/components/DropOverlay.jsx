// 拖着图片文件进窗口时盖在整页上的提示

export default function DropOverlay() {
  return (
    <div className="drop-overlay" aria-hidden="true">
      <div>松手，加为参考图</div>
    </div>
  );
}
