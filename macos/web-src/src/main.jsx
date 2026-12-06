import React from 'react';
import { createRoot } from 'react-dom/client';
import '@douyinfe/semi-ui/dist/css/semi.min.css';
import './app.css';
import App from './App.jsx';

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
