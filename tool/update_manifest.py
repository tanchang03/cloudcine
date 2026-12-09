#!/usr/bin/env python3
"""生成在线升级清单 `latest.json`。

新版本的交付物以 **CI 构建产物**为准：release job 把三个平台的包下载到
`dist/`，本脚本按**实际文件**算出 sha256 / 大小，再生成清单。应用端只请求：

    https://github.com/<owner>/<repo>/releases/latest/download/latest.json

## 为什么用脚本而不是在 workflow 里拼 shell

版本号、文件名、sha256 三件事必须来自同一份真实产物。把解析写在 YAML 里
（grep / sed / 手写文件名）等于把「命名规则」抄成第二份实现 —— 改一处就
分叉。这个仓库已经因为版本号漂移吃过一次事故（见 `tool/version.dart` 顶部），
所以清单生成也只留一份实现，并且可以在本机直接跑：

    python3 tool/update_manifest.py --dist dist --version 0.1.20 \
        --tag v0.1.20 --repo tanchang03/cloudcine --out dist/latest.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from datetime import datetime, timezone

# 每个平台至少要有一种可安装的包。缺任何一个都说明 CI 产物不齐，
# 这时宁可让发布 job 红，也不要把一个「有更新但某个平台下不了」的清单发出去。
REQUIRED_PLATFORMS = ("macos", "windows", "android")

PLATFORM_PREFIXES = (
    ("macos", "macos"),
    ("windows", "windows"),
)

ANDROID_RE = re.compile(r"-b(\d+)-android\.apk$", re.IGNORECASE)


def classify(name: str, version: str) -> tuple[str, str] | None:
    """按文件名判断平台与包型；不是本次交付物就返回 None。"""
    if not name.startswith(f"cloudcine-{version}-"):
        return None
    if name.endswith(".json"):
        return None

    lower = name.lower()
    for prefix, platform in PLATFORM_PREFIXES:
        if lower.startswith(f"cloudcine-{version}-{prefix}"):
            ext = os.path.splitext(lower)[1].lstrip(".")
            if ext in ("dmg", "zip", "msi"):
                return platform, ext
            return None

    m = ANDROID_RE.search(lower)
    if m:
        return "android", "apk"
    return None


def sha256_of(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def build_manifest(dist: str, version: str, tag: str, repo: str, notes: str) -> dict:
    assets = []
    for name in sorted(os.listdir(dist)):
        path = os.path.join(dist, name)
        if not os.path.isfile(path):
            continue
        kind = classify(name, version)
        if kind is None:
            continue
        platform, ext = kind
        assets.append(
            {
                "platform": platform,
                "name": name,
                "url": f"https://github.com/{repo}/releases/download/{tag}/{name}",
                "sha256": sha256_of(path),
                "size": os.path.getsize(path),
            }
        )

    present = {a["platform"] for a in assets}
    missing = [p for p in REQUIRED_PLATFORMS if p not in present]
    if missing:
        raise SystemExit(
            "缺少这些平台的交付物：" + "、".join(missing) + "\n"
            "dist 里实际有：\n  " + "\n  ".join(sorted(os.listdir(dist)))
        )

    version_code = None
    for a in assets:
        m = ANDROID_RE.search(a["name"].lower())
        if m:
            version_code = int(m.group(1))
            break

    return {
        "schema": 1,
        "version": version,
        "versionCode": version_code,
        "tag": tag,
        "publishedAt": datetime.now(timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z"),
        "releaseUrl": f"https://github.com/{repo}/releases/tag/{tag}",
        "notes": notes.strip(),
        "assets": assets,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="生成在线升级清单 latest.json")
    ap.add_argument("--dist", required=True, help="存放三个平台交付物的目录")
    ap.add_argument("--version", required=True, help="x.y.z")
    ap.add_argument("--tag", required=True, help="git tag，如 v0.1.20")
    ap.add_argument("--repo", required=True, help="owner/name")
    ap.add_argument("--notes-file", help="Release 正文文件（可选）")
    ap.add_argument("--out", help="输出路径，默认 <dist>/latest.json")
    args = ap.parse_args()

    if not re.fullmatch(r"\d+\.\d+\.\d+", args.version):
        print(f"版本号必须是 x.y.z，实际是：{args.version}", file=sys.stderr)
        return 1
    if not os.path.isdir(args.dist):
        print(f"找不到产物目录：{args.dist}", file=sys.stderr)
        return 1

    notes = ""
    if args.notes_file:
        with open(args.notes_file, encoding="utf-8") as f:
            notes = f.read()

    manifest = build_manifest(args.dist, args.version, args.tag, args.repo, notes)

    out = args.out or os.path.join(args.dist, "latest.json")
    with open(out, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print(f"已生成 {out}")
    for a in manifest["assets"]:
        print(f"  {a['platform']:8s} {a['name']}  {a['size']} B  {a['sha256'][:12]}…")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
