#!/usr/bin/env python3
"""把 awesome-gpt-image-2 的案例提示词导入生图工作台的提示词库。

上游仓库更新后重跑一次即可：

    python3 scripts/build-prompt-library/import.py <awesome-gpt-image-2 的本地克隆> \
        [--out macos/Resources/web/prompts.json] [--thumbs macos/Resources/web/thumbs] [--skip-thumbs]

输入
    <克隆>/data/cases.json           案例：标题、完整提示词、分类、预览图、出处
    <克隆>/data/style-library.json   分类、风格、场景的中英文标签，以及带写法指南的模板
    <克隆>/data/images/              案例预览图
    <克隆>/LICENSE                   MIT 许可，随数据一起分发
    本目录下的 presets.json          应用自带的精选预设，与案例库合并后一起输出

输出
    prompts.json          工作台与 MCP 共用的提示词库（items 在前的先展示）
    thumbs/*.jpg          预览图缩略图（长边 384），只用于列表与详情里的展示
    prompts.LICENSE.txt   上游的许可声明

约定
    案例的 id 是 case 加上游的案例编号（case550）；预设保留原来的 id（l1、p1、a1…）；
    用户自己添加的提示词由应用运行时保存，id 以 c_ 开头，三者不会冲突。

这里只生成随应用打包的那一份。用户在应用里点「更新提示词库」时，网关自己从七个开源仓库取最新的内容
（awesome-gpt-image-2 加另外六家），合成后存进数据目录的 image-prompt-library/，比打包的新时就用它。
那边的解析与合成在 macos/Sources/CodingBalance/Gateway/Images/ImagePromptSources.swift 与
ImagePromptLibraryBuilder.swift，其余六家的 id 前缀登记在那里（stl-、gpt4o-、nb-、nbpro-、seedream-、evolink-）。
"""

import argparse
import datetime
import hashlib
import json
import pathlib
import sys

THUMB_EDGE = 384
THUMB_QUALITY = 72


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def pick(bilingual, fallback=""):
    """中英对照的字段取中文；只有一种语言时取那一种"""
    if isinstance(bilingual, dict):
        value = bilingual.get("zh") or bilingual.get("en") or fallback
    else:
        value = bilingual or fallback
    if isinstance(value, list):
        return [str(item).strip() for item in value if str(item).strip()]
    return str(value).strip()


def build_cases(cases, categories_by_value):
    items = []
    for case in cases:
        prompt = (case.get("prompt") or "").strip()
        if not prompt:
            print(f"跳过没有提示词的案例 {case.get('id')}", file=sys.stderr)
            continue
        category = categories_by_value.get(case.get("category"))
        if category is None:
            print(f"跳过分类未知的案例 {case.get('id')}：{case.get('category')}", file=sys.stderr)
            continue
        styles = [str(value) for value in case.get("styles") or []]
        scenes = [str(value) for value in case.get("scenes") or []]
        item = {
            "id": f"case{case['id']}",
            "source": "awesome",
            "category": category,
            "title": (case.get("title") or "").strip() or f"案例 {case['id']}",
            "prompt": prompt,
            # 标签 = 风格 + 场景，沿用提示词库原有的 tags 字段，搜索时一并匹配
            "tags": list(dict.fromkeys(styles + scenes)),
            "image": "/thumbs/" + pathlib.Path(case["image"]).stem + ".jpg",
            "credit": (case.get("sourceLabel") or "").strip() or None,
            "sourceURL": (case.get("sourceUrl") or "").strip() or None,
            "featured": bool(case.get("featured")),
        }
        items.append({key: value for key, value in item.items() if value is not None})
    return items


def build_templates(templates, categories_by_value):
    result = []
    for template in templates:
        category = categories_by_value.get(template.get("category"))
        result.append({
            "id": template["id"],
            "title": pick(template.get("title")),
            "description": pick(template.get("description")),
            "category": category or template.get("category"),
            "tags": [str(tag) for tag in template.get("tags") or []],
            "useWhen": pick(template.get("useWhen")),
            "guidance": pick(template.get("guidance")),
            "pitfalls": pick(template.get("pitfalls")),
            "exampleCases": [f"case{case}" for case in template.get("exampleCases") or []],
        })
    return result


def make_thumbs(images_dir, thumbs_dir, cases):
    try:
        from PIL import Image, ImageOps
    except ImportError:
        print("没有安装 Pillow（pip install Pillow），无法生成缩略图", file=sys.stderr)
        return False
    thumbs_dir.mkdir(parents=True, exist_ok=True)
    for stale in thumbs_dir.glob("*.jpg"):
        stale.unlink()
    wanted = {pathlib.Path(case["image"]).stem for case in cases}
    for name in sorted(wanted):
        sources = [path for path in images_dir.glob(name + ".*") if path.suffix.lower() in (".jpg", ".jpeg", ".png", ".webp")]
        if not sources:
            print(f"找不到预览图 {name}.*", file=sys.stderr)
            continue
        image = ImageOps.exif_transpose(Image.open(sources[0]))
        if image.mode in ("RGBA", "LA", "P"):
            image = image.convert("RGBA")
            flat = Image.new("RGB", image.size, (255, 255, 255))
            flat.paste(image, mask=image.getchannel("A"))
            image = flat
        else:
            image = image.convert("RGB")
        image.thumbnail((THUMB_EDGE, THUMB_EDGE), Image.LANCZOS)
        image.save(thumbs_dir / (name + ".jpg"), "JPEG", quality=THUMB_QUALITY, optimize=True)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("source", help="awesome-gpt-image-2 的本地克隆")
    parser.add_argument("--out", default="macos/Resources/web/prompts.json")
    parser.add_argument("--thumbs", default="macos/Resources/web/thumbs")
    parser.add_argument("--skip-thumbs", action="store_true", help="不生成缩略图")
    arguments = parser.parse_args()

    source = pathlib.Path(arguments.source).resolve()
    presets = load(pathlib.Path(__file__).with_name("presets.json"))
    library = load(source / "data" / "style-library.json")
    cases = load(source / "data" / "cases.json")["cases"]

    categories_by_value = {entry["value"]: entry["id"] for entry in library["categories"]}
    awesome_categories = [{"id": entry["id"], "name": pick(entry["title"]), "source": "awesome"} for entry in library["categories"]]
    preset_categories = [dict(entry) for entry in presets["categories"]]
    # 用户自己添加的提示词所在的分类，排在最后。工作台里另有「收藏」功能，这里不叫「我的收藏」免得混淆
    custom = [entry for entry in preset_categories if entry["id"] == "custom"]
    for entry in custom:
        entry["name"] = "我添加的"
    preset_categories = [entry for entry in preset_categories if entry["id"] != "custom"]

    items = build_cases(cases, categories_by_value)
    case_ids = {item["id"] for item in items}
    # 预设排在案例后面：案例库是主角
    for entry in presets["items"]:
        items.append({
            "id": entry["id"], "source": "builtin", "category": entry["category"], "title": entry["title"],
            "prompt": entry["prompt"], "tags": entry.get("tags") or [],
            **({"negative": entry["negative"]} if entry.get("negative") else {}),
        })

    templates = build_templates(library.get("templates") or [], categories_by_value)
    for template in templates:
        template["exampleCases"] = [case for case in template["exampleCases"] if case in case_ids]

    # id 会被收藏、历史回填和 MCP 的 image_prompt_get 引用，必须唯一
    duplicated = sorted({item["id"] for item in items if sum(1 for other in items if other["id"] == item["id"]) > 1})
    if duplicated:
        print(f"提示词 id 重复：{duplicated[:10]}", file=sys.stderr)
        sys.exit(1)

    document = {
        "version": 3,
        "importedAt": datetime.date.today().isoformat(),
        "sources": [
            {"id": "builtin", "name": "精选预设", "url": "", "license": "", "author": "Coding Balance"},
            {"id": "awesome", "name": "awesome-gpt-image-2", "url": library["repository"],
             "license": "MIT", "author": "freestylefly"},
        ],
        "categories": awesome_categories + preset_categories + custom,
        "negativeCommon": presets["negativeCommon"],
        "templates": templates,
        "items": items,
    }
    # 内容摘要：缩略图按它带版本号，数据更新后浏览器不会继续用旧图
    body = json.dumps(document, ensure_ascii=False, sort_keys=True).encode("utf-8")
    document["digest"] = hashlib.sha256(body).hexdigest()[:12]

    out = pathlib.Path(arguments.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(document, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    license_out = out.with_name("prompts.LICENSE.txt")
    license_out.write_text((source / "LICENSE").read_text(encoding="utf-8"), encoding="utf-8")

    if not arguments.skip_thumbs:
        make_thumbs(source / "data" / "images", pathlib.Path(arguments.thumbs), cases)

    missing = [item["id"] for item in items if item.get("image") and not (pathlib.Path(arguments.thumbs) / pathlib.Path(item["image"]).name).exists()]
    print(f"已写入 {out}：案例 {len(case_ids)} 条，预设 {len(presets['items'])} 条，模板 {len(templates)} 个，摘要 {document['digest']}")
    if missing:
        print(f"缺少缩略图 {len(missing)} 张，例如 {missing[:5]}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
