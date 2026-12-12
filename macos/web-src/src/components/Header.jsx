import { Button, Typography } from '@douyinfe/semi-ui';
import { IconBookOpenStroked } from '@douyinfe/semi-icons';

/** 页头：刊头 + 文档入口。运行状态不在这里占常驻位——出了事由 App 顶部的提示条说话 */
export default function Header() {
  return (
    <header className="app-header">
      <span className="seal" aria-hidden="true" />
      <Typography.Title heading={5} className="app-title">
        生图工作台
      </Typography.Title>
      <Button
        className="app-docs"
        icon={<IconBookOpenStroked />}
        theme="borderless"
        type="tertiary"
        onClick={() => window.location.assign('/docs/')}
      >
        文档
      </Button>
    </header>
  );
}
