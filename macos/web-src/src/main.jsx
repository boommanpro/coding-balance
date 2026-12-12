import React from 'react';
import { createRoot } from 'react-dom/client';
// Semi 样式不直引 dist 的预编译 css：import semi-ui 时组件各自带的 lib/**.css
// 会被 vite 的 semiTheming 插件拦下，用 semi-theme-paper 现场编译出纸感主题。
// app.css 放在 App 之后引入，保证同权重规则里版面样式排在组件样式后面
import App from './App.jsx';
import './app.css';

/** 界面出错时不留一片空白：把错误写出来，方便反馈 */
class Boundary extends React.Component {
  constructor(props) {
    super(props);
    this.state = { error: null };
  }

  static getDerivedStateFromError(error) {
    return { error };
  }

  render() {
    const { error } = this.state;
    if (!error) return this.props.children;
    return (
      <div role="alert" style={{ margin: 24, whiteSpace: 'pre-wrap', fontFamily: 'ui-monospace, Menlo, monospace', fontSize: 12, lineHeight: 1.6 }}>
        工作台界面出错了。刷新页面（⌘R）通常能恢复；还不行就把下面这段发给开发者：
        {'\n\n'}
        {String((error && (error.stack || error.message)) || error)}
      </div>
    );
  }
}

createRoot(document.getElementById('root')).render(
  <Boundary>
    <App />
  </Boundary>,
);
