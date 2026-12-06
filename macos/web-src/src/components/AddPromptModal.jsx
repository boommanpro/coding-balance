// 把当前提示词存进「我的」

import { useRef, useState } from 'react';
import { Form, Modal } from '@douyinfe/semi-ui';
import { explain, toast } from '../lib/api.js';
import { useStore } from '../lib/createStore.js';
import { saveCustomPrompt } from '../store/library.js';
import { closeAddPrompt, uiStore } from '../store/ui.js';

const plainTag = (tag) => (typeof tag === 'string' ? tag : tag && tag.value);

export default function AddPromptModal() {
  const draft = useStore(uiStore, (state) => state.addPrompt);
  const formApi = useRef(null);
  const [saving, setSaving] = useState(false);
  const open = !!draft;

  const submit = async () => {
    if (!formApi.current || saving) return;
    let values;
    try {
      values = await formApi.current.validate();
    } catch {
      return; // 哪一栏没填，表单里已经标出来了
    }
    setSaving(true);
    try {
      await saveCustomPrompt({
        title: String(values.title || '').trim(),
        prompt: String(values.prompt || '').trim(),
        negative: String(values.negative || '').trim(),
        tags: (values.tags || []).map(plainTag).map((tag) => tag.trim()).filter(Boolean),
      });
      closeAddPrompt();
    } catch (error) {
      toast.error(explain(error));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Modal
      title="添加我的提示词"
      visible={open}
      onOk={submit}
      okText="保存"
      cancelText="取消"
      onCancel={closeAddPrompt}
      confirmLoading={saving}
      maskClosable={false}
      closeOnEsc={false}
      keepDOM={false}
      width={560}
    >
      <Form
        getFormApi={(api) => {
          formApi.current = api;
        }}
        initValues={{ title: (draft && draft.title) || '', prompt: (draft && draft.prompt) || '', negative: (draft && draft.negative) || '', tags: [] }}
        labelPosition="top"
      >
        <Form.Input field="title" label="标题" placeholder="如：夜景城市航拍" maxLength={80} autoFocus rules={[{ required: true, message: '请填写标题' }]} />
        <Form.TextArea
          field="prompt"
          label="正向提示词"
          placeholder="English prompt works best"
          autosize={{ minRows: 5, maxRows: 14 }}
          rules={[{ required: true, message: '请填写提示词' }]}
        />
        <Form.TextArea field="negative" label="负面提示词（可选）" autosize={{ minRows: 2, maxRows: 6 }} />
        <Form.TagInput field="tags" label="标签（逗号分开，方便搜索）" placeholder="夜景, 航拍, 城市" />
      </Form>
    </Modal>
  );
}
