import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

/**
 * 构建产物直接写进网关托管的工作台目录：index.html 与 assets/。
 * 同一目录下的 docs、prompts.json、thumbs 不归这里管，所以不清空目录（assets 由 build 脚本自己先删）。
 * 本地开发（npm run dev）时接口转发给网关；Key 占位符用环境变量 CB_DEV_KEY 临时替换，只发生在开发服务器里，
 * 构建出来的 index.html 仍然带着占位符，由网关在返回时换成工作台专用 Key
 */
export default defineConfig(() => ({
  plugins: [
    react(),
    {
      name: 'coding-balance-dev-key',
      apply: 'serve',
      transformIndexHtml(html) {
        return html.replace('__CB_CLIENT_KEY__', process.env.CB_DEV_KEY ?? '');
      },
    },
  ],
  build: {
    outDir: '../Resources/web',
    emptyOutDir: false,
    target: 'es2022',
  },
  server: {
    port: 5173,
    strictPort: true,
    proxy: {
      '/api': 'http://127.0.0.1:8765',
      '/mcp': 'http://127.0.0.1:8765',
      '/thumbs': 'http://127.0.0.1:8765',
      '/library': 'http://127.0.0.1:8765',
      '/images': 'http://127.0.0.1:8765',
      '/docs': 'http://127.0.0.1:8765',
    },
  },
}));
