// 右栏：生成参数。控件随所选模型的能力出现与取值（见 store/params.js）；
// 带参考图时不生效的参数收暗、点不动，也不会送出去

import { useMemo } from 'react';
import { Banner, Button, Input, InputNumber, Select, Slider, TextArea, Typography } from '@douyinfe/semi-ui';
import { IconRestart } from '@douyinfe/semi-icons';
import { useStore } from '../lib/createStore.js';
import { catalogStore, describe, modelOptions, selectModel, useCurrentModel } from '../store/catalog.js';
import { FORMATS, OMIT_LABEL, omittedParams, paramsStore, showsParams, sizeHint, sizingMode } from '../store/params.js';
import { aspectOptions } from '../store/params.js';
import { refsStore } from '../store/refs.js';

const wide = { width: '100%' };
const mono = { fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace' };
const popup = () => document.body;

/** 一组控件：上面的说明、下面的控件。off 表示带参考图时不生效：收暗、点不动 */
function Field({ label, note, off = false, children }) {
  return (
    <div className={`field${off ? ' inactive' : ''}`}>
      <div className="field-label">
        {label}
        {note ? <em>{note}</em> : null}
      </div>
      {children}
    </div>
  );
}

/** 高级参数不是 JSON 对象时说一声；写对了不啰嗦 */
function paramsIssue(text) {
  const body = String(text || '').trim();
  if (!body || body === '{}') return '';
  try {
    const value = JSON.parse(body);
    if (!value || typeof value !== 'object' || Array.isArray(value)) return '高级参数要写成 JSON 对象，生成时会被拦下';
    return '';
  } catch {
    return '现在不是合法的 JSON，生成时会被拦下';
  }
}

export default function ControlsPanel() {
  const model = useCurrentModel();
  const models = useStore(catalogStore, (state) => state.models);
  const providers = useStore(catalogStore, (state) => state.providers);
  const params = useStore(paramsStore);
  const refCount = useStore(refsStore, (state) => state.items.length);

  const withRefs = refCount > 0;
  const omitted = omittedParams(model, withRefs);
  const off = (key) => omitted.includes(key);
  const mode = sizingMode(model);
  const sizing = (model && model.sizing) || {};
  const qualities = (model && model.qualities) || [];
  const capabilities = model && model.references;

  const list = useMemo(() => modelOptions(), [models, providers]);
  const set = (patch) => paramsStore.set(patch);
  const issue = paramsIssue(params.params);

  return (
    <aside className="panel controls" aria-label="生成参数">
      <Typography.Title heading={6} className="panel-title">
        生成参数
      </Typography.Title>

      <Field label="模型">
        {/* Semi 的 optionList 只认扁平数组，分组得用 OptGroup 子元素：给树形结构它会把每个分组当成一个选项 */}
        <Select
          value={(model && model.ref) || undefined}
          onChange={(value) => selectModel(value)}
          filter
          placeholder={models.length ? '选一个模型' : '加载中…'}
          style={wide}
          aria-label="模型"
          getPopupContainer={popup}
        >
          {list.map((group) => (
            <Select.OptGroup key={group.label} label={group.label}>
              {group.children.map((option) => (
                <Select.Option key={option.value} value={option.value}>
                  {option.label}
                </Select.Option>
              ))}
            </Select.OptGroup>
          ))}
        </Select>
      </Field>
      {model ? (
        <div className="model-info">
          {describe(model).map((line) => (
            <div key={line}>· {line}</div>
          ))}
        </div>
      ) : null}
      {omitted.length && withRefs ? (
        <Banner
          type="info"
          closeIcon={null}
          fullMode={false}
          className="refs-params-note"
          description={
            <>
              带参考图时不生效：{omitted.map((key) => OMIT_LABEL[key] || key).join('、')}
              {capabilities && capabilities.via ? (
                <>
                  <br />
                  带参考图的请求由 <b>{capabilities.via}</b> 承接
                </>
              ) : null}
            </>
          }
        />
      ) : null}

      {mode === 'tiered' || mode === 'aspect' ? (
        <Field label="宽高比">
          <Select
            optionList={aspectOptions(model, withRefs)}
            value={params.aspectRatio}
            onChange={(value) => set({ aspectRatio: value })}
            style={wide}
            aria-label="宽高比"
            getPopupContainer={popup}
          />
        </Field>
      ) : null}
      {mode === 'tiered' ? (
        <Field label="分辨率">
          <Select
            optionList={(sizing.tiers || []).map((value) => ({ value, label: value }))}
            value={params.resolution}
            onChange={(value) => set({ resolution: value })}
            style={wide}
            aria-label="分辨率"
            getPopupContainer={popup}
          />
        </Field>
      ) : null}
      {mode === 'pixel' ? (
        <Field label="尺寸" note={`（边长 ${sizing.minSide}~${sizing.maxSide}，按 ${sizing.divisor} 对齐）`}>
          <div className="row">
            <div>
              <label className="sub-label" htmlFor="width">
                宽
              </label>
              <InputNumber
                id="width"
                value={params.width}
                onChange={(value) => set({ width: value })}
                min={sizing.minSide || 1}
                max={sizing.maxSide || 8192}
                step={1}
                style={wide}
              />
            </div>
            <div>
              <label className="sub-label" htmlFor="height">
                高
              </label>
              <InputNumber
                id="height"
                value={params.height}
                onChange={(value) => set({ height: value })}
                min={sizing.minSide || 1}
                max={sizing.maxSide || 8192}
                step={1}
                style={wide}
              />
            </div>
          </div>
        </Field>
      ) : null}
      {mode === 'freeform' ? (
        <Field label="尺寸" note="（宽x高；不填用上游默认）">
          <Input value={params.sizeText} onChange={(value) => set({ sizeText: value })} placeholder="1024x1024" style={mono} aria-label="尺寸" />
        </Field>
      ) : null}
      {sizeHint(model) ? <div className="model-info">{sizeHint(model)}</div> : null}

      {qualities.length ? (
        <Field label="质量" note="（影响计费）">
          <Select
            optionList={qualities.map((value) => ({ value, label: value }))}
            value={params.quality}
            onChange={(value) => set({ quality: value })}
            style={wide}
            aria-label="质量"
            getPopupContainer={popup}
          />
        </Field>
      ) : null}

      {model && model.steps ? (
        <Field
          label={
            <>
              采样步数 <b>{params.steps}</b>
            </>
          }
          off={off('steps')}
        >
          <Slider min={1} max={model.steps.max} step={1} value={Number(params.steps)} onChange={(value) => set({ steps: Number(value) })} aria-label="采样步数" />
        </Field>
      ) : null}

      {showsParams(model) ? (
        <Field label="高级参数" note="（JSON，供应商特有）">
          <TextArea
            value={params.params}
            onChange={(value) => set({ params: value })}
            autosize={{ minRows: 2, maxRows: 8 }}
            placeholder="{}"
            spellCheck={false}
            style={mono}
            aria-label="高级参数"
          />
          <div className="model-info">
            {model.passthroughParams == null ? '这家不限制参数，原样交给上游' : `可用的键：${model.passthroughParams.join(', ')}`}
          </div>
          {issue ? <div className="model-info warn">{issue}</div> : null}
        </Field>
      ) : null}

      {model && model.supportsSeed ? (
        <Field label="随机种子" note="（留空随机）" off={off('seed')}>
          <div className="row">
            <InputNumber
              value={params.seed === '' ? undefined : Number(params.seed)}
              onChange={(value) => set({ seed: value == null || value === '' ? '' : String(value) })}
              placeholder="随机"
              style={wide}
              aria-label="随机种子"
            />
            <Button theme="light" icon={<IconRestart />} title="清空，使用随机种子" aria-label="使用随机种子" onClick={() => set({ seed: '' })} />
          </div>
        </Field>
      ) : null}

      <Field label="每次生成张数">
        <Select
          optionList={Array.from({ length: (model && model.maxVariants) || 1 }, (_, index) => index + 1).map((n) => ({ value: n, label: `${n} 张` }))}
          value={params.variants}
          onChange={(value) => set({ variants: Number(value) })}
          style={wide}
          aria-label="每次生成张数"
          getPopupContainer={popup}
        />
      </Field>

      <Field label="输出格式">
        <Select optionList={FORMATS} value={params.format} onChange={(value) => set({ format: value })} style={wide} aria-label="输出格式" getPopupContainer={popup} />
      </Field>
    </aside>
  );
}
