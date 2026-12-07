#!/usr/bin/env python3
"""/orchestrate の作業セッションとオーケストレータが使ったトークンを、Claude Code の会話記録から集計する。

モデルを使わずに数えるので、何度実行してもトークンを使わない。

    python3 usage.py <プロジェクトのルート> [--since 2026-12-01T09:00] [--issues 121,122]

- 作業セッション: 最初の依頼に `--orchestrator` を含む会話。Issue ごとにまとめる（サブエージェントの分も含む）
- オーケストレータ: `/orchestrate` を実行した会話。`--since` より後の呼び出しだけを数える
- 金額は API の料金に換算した目安。利用上限の計算式とは一致しない
"""
import argparse
import glob
import json
import os
import re
from collections import defaultdict

# $/100 万トークン: 入力, キャッシュ書き込み, キャッシュ読み込み, 出力。モデルの価格が変わったら直す
PRICE = {
    "fable": (8, 10, 0.8, 40),
    "opus": (4, 5, 0.4, 20),
    "sonnet": (2, 2.5, 0.2, 10),
    "haiku": (1, 1.25, 0.1, 5),
}


def price(model):
    for name, p in PRICE.items():
        if name in (model or ""):
            return p
    return None


def user_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return ""


def read(path, since):
    """会話記録 1 つを読み、(最初の依頼, /orchestrate を含むか, 集計) を返す。"""
    calls = {}
    first = None
    orchestrate = False
    with open(path, errors="replace") as f:
        for line in f:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            m = e.get("message") or {}
            if e.get("type") == "user" and not e.get("isMeta"):
                text = user_text(m)
                if text and first is None and "<local-command" not in text:
                    first = text[:500]
                if "<command-name>/orchestrate" in text or "<command-name>/dev-flow:orchestrate" in text:
                    orchestrate = True
            elif e.get("type") == "assistant" and m.get("usage") and price(m.get("model")):
                if since and (e.get("timestamp") or "") < since:
                    continue
                calls[m.get("id") or e.get("uuid")] = (m["model"], m["usage"])
    total = defaultdict(float)
    for model, u in calls.values():
        p = price(model)
        i, cw = u.get("input_tokens", 0), u.get("cache_creation_input_tokens", 0)
        cr, o = u.get("cache_read_input_tokens", 0), u.get("output_tokens", 0)
        total["calls"] += 1
        total["read"] += cr
        total["out"] += o
        total["peak"] = max(total["peak"], i + cw + cr)
        total["cost"] += (i * p[0] + cw * p[1] + cr * p[2] + o * p[3]) / 1e6
    return first or "", orchestrate, total


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root")
    ap.add_argument("--since", default="", help="この日時（ISO 8601、UTC）より後の呼び出しだけを数える")
    ap.add_argument("--issues", default="", help="数える Issue 番号（カンマ区切り）")
    a = ap.parse_args()
    since = a.since.replace(" ", "T")
    issues = {s.strip().lstrip("#") for s in a.issues.split(",") if s.strip()}

    key = re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(a.root))
    base = os.path.expanduser("~/.claude/projects")
    rows = defaultdict(lambda: defaultdict(float))
    for path in glob.glob(os.path.join(base, key + "*", "*.jsonl")):
        first, orchestrate, total = read(path, since)
        if "--orchestrator" in first:
            m = re.search(r"#(\d+)", first)
            name = "#" + (m.group(1) if m else "?")
            if issues and name[1:] not in issues:
                continue
        elif orchestrate:
            name = "オーケストレータ"
        else:
            continue
        if not total["calls"]:
            continue
        r = rows[name]
        for sub in glob.glob(os.path.join(path[:-6], "subagents", "*.jsonl")):
            r["sub"] += read(sub, since)[2]["cost"]
        for k in ("calls", "read", "out", "cost"):
            r[k] += total[k]
        r["peak"] = max(r["peak"], total["peak"])
        r["sessions"] += 1

    if not rows:
        print("集計できる会話記録がありません")
        return
    print(f"{'':16}{'呼び出し':>8}{'最大文脈':>10}{'読み直し':>10}{'出力':>8}{'API換算':>10}{'うちサブ':>9}")
    order = sorted(rows, key=lambda n: (n == "オーケストレータ", int(n[1:]) if n[1:].isdigit() else 0))
    total = defaultdict(float)
    for name in order:
        r = rows[name]
        cost = r["cost"] + r["sub"]
        for k in ("calls", "read", "out"):
            total[k] += r[k]
        total["cost"] += cost
        total["sub"] += r["sub"]
        print(f"{name:16}{int(r['calls']):>8}{r['peak'] / 1e3:>9.0f}k{r['read'] / 1e6:>9.1f}M{r['out'] / 1e3:>7.0f}k"
              f"{'$' + format(cost, '.2f'):>10}{'$' + format(r['sub'], '.2f'):>9}")
    print(f"{'合計':16}{int(total['calls']):>8}{'':>10}{total['read'] / 1e6:>9.1f}M{total['out'] / 1e3:>7.0f}k"
          f"{'$' + format(total['cost'], '.2f'):>10}{'$' + format(total['sub'], '.2f'):>9}")


if __name__ == "__main__":
    main()
