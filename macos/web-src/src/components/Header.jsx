import { Button, Tag, Typography } from '@douyinfe/semi-ui';
import { IconBookOpenStroked } from '@douyinfe/semi-icons';
import { useStore } from '../lib/createStore.js';
import { CLIENT_KEY } from '../lib/api.js';
import { catalogStore } from '../store/catalog.js';
import { studioStore } from '../store/studio.js';

export default function Header({ keyInvalid }) {
  const gateway = useStore(studioStore, (state) => state.gateway);
  const port = useStore(studioStore, (state) => (state.config && state.config.port) || '');
  const modelCount = useStore(catalogStore, (state) => state.models.length);
  const catalogStatus = useStore(catalogStore, (state) => state.status);

  const gatewayTag =
    gateway === 'ok' ? { color: 'green', text: `网关 :${port}` } : gateway === 'down' ? { color: 'red', text: '网关 未连接' } : { color: 'grey', text: '网关 检测中' };
  const keyTag = !CLIENT_KEY
    ? { color: 'amber', text: 'Key 未就绪' }
    : keyInvalid
      ? { color: 'red', text: 'Key 已失效' }
      : { color: 'green', text: 'Key 工作台专用' };
  const modelTag =
    catalogStatus === 'ready'
      ? { color: modelCount ? 'green' : 'amber', text: `模型 ${modelCount}` }
      : catalogStatus === 'error'
        ? { color: 'red', text: '模型 加载失败' }
        : { color: 'grey', text: '模型 —' };

  return (
    <header className="app-header">
      <Typography.Title heading={5} className="app-title">
        生图工作台
      </Typography.Title>
      <Typography.Text type="tertiary" size="small">
        由 Coding Balance 网关提供
      </Typography.Text>
      <div className="app-status">
        <Tag size="small" color={gatewayTag.color}>
          {gatewayTag.text}
        </Tag>
        <Tag size="small" color={keyTag.color}>
          {keyTag.text}
        </Tag>
        <Tag size="small" color={modelTag.color}>
          {modelTag.text}
        </Tag>
      </div>
      <Button icon={<IconBookOpenStroked />} theme="borderless" type="tertiary" onClick={() => window.location.assign('/docs/')}>
        文档
      </Button>
    </header>
  );
}
