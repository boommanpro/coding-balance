import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import semiTheming from '@douyinfe/semi-vite-plugin';

const gatewayPort = Number(process.env.CB_GATEWAY_PORT || 18790);
const gatewayOrigin = `http://127.0.0.1:${gatewayPort}`;

/**
 * 构建产物直接写进网关托管的工作台目录：index.html 与 assets/。
 * 同一目录下的 docs、prompts.json、thumbs 不归这里管，所以不清空目录（assets 由 build 脚本自己先删）。
 * 本地开发（npm run dev）时接口转发给网关；Key 占位符用环境变量 CB_DEV_KEY 临时替换，只发生在开发服务器里，
 * 构建出来的 index.html 仍然带着占位符，由网关在返回时换成工作台专用 Key
 *
 * Semi 主题：semiTheming 拦截 semi 各包 lib/ 下的 css 引入，现场用 semi-theme-paper
 * （src/theme/semi-theme-paper，本地 DSM 结构主题包）重新编译——全局令牌、组件级令牌都在编译期生效，
 * 运行时不再打 CSS 变量补丁
 */
export default defineConfig(() => ({
  plugins: [
    semiTheming({ theme: 'semi-theme-paper' }),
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
    // 网关端口跟应用设置走（默认 18790），用 CB_GATEWAY_PORT 覆盖
    proxy: {
      '/api': gatewayOrigin,
      '/mcp': gatewayOrigin,
      '/thumbs': gatewayOrigin,
      '/library': gatewayOrigin,
      '/images': gatewayOrigin,
      '/docs': gatewayOrigin,
    },
  },
}));
