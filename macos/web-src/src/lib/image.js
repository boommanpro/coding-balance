// 参考图在浏览器里的整理：格式网关认、尺寸不大、体积不大的原样发送；
// 其余的（HEIC、GIF、TIFF、4K 大图…）缩到长边不超过 maxEdge，再存成 PNG（原来是 PNG，保留透明）或 JPEG。
// 全部在本地完成，图片不会经过别的地方

/** 网关认的引用图格式 */
const IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/webp']);
/** 这个大小以内、尺寸不用缩的图原样发送，不重新编码 */
const SEND_AS_IS = 1.5 * 1024 * 1024;

function blobToDataURL(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(new Error('读不出图片内容'));
    reader.readAsDataURL(blob);
  });
}

/** 返回 { dataURL, bytes, width, height, name } */
export async function readImage(file, maxEdge = 2048) {
  const looksLikeImage = file.type.startsWith('image/') || /\.(png|jpe?g|webp|gif|heic|heif|tiff?|bmp|avif)$/i.test(file.name || '');
  if (!looksLikeImage) throw new Error(`不是图片文件：${file.name || '剪贴板内容'}`);
  const bitmap = await createImageBitmap(file).catch(() => null);
  if (!bitmap) throw new Error(file.name ? `读不出这张图：${file.name}` : '读不出剪贴板里的这张图');
  try {
    const width = bitmap.width;
    const height = bitmap.height;
    const asIs = IMAGE_TYPES.has(file.type) && Math.max(width, height) <= maxEdge && file.size <= SEND_AS_IS;
    if (asIs) {
      return { dataURL: await blobToDataURL(file), bytes: file.size, width, height, name: file.name || '' };
    }
    const scale = Math.min(1, maxEdge / Math.max(width, height));
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(width * scale));
    canvas.height = Math.max(1, Math.round(height * scale));
    const context = canvas.getContext('2d');
    if (!context) throw new Error('浏览器画不出这张图');
    context.imageSmoothingQuality = 'high';
    context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    const toPNG = file.type === 'image/png';
    let blob = await new Promise((resolve) => canvas.toBlob(resolve, toPNG ? 'image/png' : 'image/jpeg', 0.92));
    // 带透明的图存成 PNG 可能很大，超过 6MB 就退一步存成 JPEG
    if (toPNG && blob && blob.size > 6 * 1024 * 1024) {
      blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/jpeg', 0.92));
    }
    if (!blob) throw new Error('图片压缩失败');
    return { dataURL: await blobToDataURL(blob), bytes: blob.size, width: canvas.width, height: canvas.height, name: file.name || '' };
  } finally {
    bitmap.close();
  }
}
