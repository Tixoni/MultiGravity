"""Статистика использования Antigravity и Codex по локальной истории разговоров.

Читает базы ~/.gemini/antigravity/conversations/*.db (или ~/.codex/sessions/**/*.jsonl
с флагом --codex) только на чтение и печатает JSON с агрегатами по дням, моделям
и аккаунтам. Тексты разговоров не читаются — только метаданные генераций.

    python -I stats.py [--codex] <папка> [ещё папки или имя=папка ...]
"""
import glob
import json
import os
import shutil
import sqlite3
import sys
import tempfile
from collections import defaultdict
from datetime import datetime, timezone

ACTIVE_GAP = 10 * 60  # паузы длиннее 10 минут не считаются активностью


def varint(b, i):
    r = s = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        s += 7
        if c < 0x80:
            return r, i


def fields(b):
    """Разбор protobuf без схемы: список (номер поля, тип, значение)."""
    i, out = 0, []
    n = len(b or b"")
    while i < n:
        key, i = varint(b, i)
        f, t = key >> 3, key & 7
        if t == 0:
            v, i = varint(b, i)
        elif t == 1:
            v, i = b[i:i + 8], i + 8
        elif t == 5:
            v, i = b[i:i + 4], i + 4
        elif t == 2:
            ln, i = varint(b, i)
            v, i = b[i:i + ln], i + ln
        else:
            raise ValueError("wire type %d" % t)
        out.append((f, t, v))
    return out


def first(fs, num, default=None):
    for f, _, v in fs:
        if f == num:
            return v
    return default


def duration(b):
    if not b:
        return 0.0
    fs = fields(b)
    return first(fs, 1, 0) + first(fs, 2, 0) / 1e9


def packed(fs, num):
    vals = []
    for f, t, v in fs:
        if f != num:
            continue
        if t == 0:
            vals.append(v)
        elif t == 2:
            i = 0
            while i < len(v):
                x, i = varint(v, i)
                vals.append(x)
    return vals


def open_db(path):
    try:
        con = sqlite3.connect("file:" + path + "?mode=ro", uri=True, timeout=2)
        con.execute("select count(*) from sqlite_master").fetchone()
        return con, None
    except sqlite3.Error:
        # база занята запущенным Antigravity — читаем копию
        tmp = tempfile.mkdtemp(prefix="agy-stats-")
        for suffix in ("", "-wal", "-shm"):
            if os.path.exists(path + suffix):
                shutil.copy2(path + suffix, os.path.join(tmp, "c.db" + suffix))
        return sqlite3.connect(os.path.join(tmp, "c.db")), tmp


def parse_iso_ts(val):
    if not val or not isinstance(val, str):
        return None
    s = val.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.timestamp()
    except Exception:
        return None


def collect_codex(targets, rows, acc_rows, stamps_by_conv):
    conversations = errors = 0
    for acc_label, base in targets:
        sess_root = os.path.join(base, "sessions")
        if not os.path.isdir(sess_root):
            continue
        for dirpath, _, filenames in os.walk(sess_root):
            for fn in filenames:
                if not fn.endswith(".jsonl"):
                    continue
                path = os.path.join(dirpath, fn)
                stamps = []
                model = "codex"
                prev_tot = None
                try:
                    with open(path, "r", encoding="utf-8-sig", errors="replace") as f:
                        for line in f:
                            line = line.strip()
                            if not line:
                                continue
                            try:
                                obj = json.loads(line)
                            except Exception:
                                errors += 1
                                continue
                            if not isinstance(obj, dict):
                                continue
                            ts = parse_iso_ts(obj.get("timestamp"))
                            if ts is not None:
                                stamps.append(ts)
                            otype = obj.get("type")
                            payload = obj.get("payload")
                            if not isinstance(payload, dict):
                                continue

                            if otype in ("turn_context", "session_meta"):
                                m = payload.get("model")
                                if not m and isinstance(payload.get("info"), dict):
                                    m = payload["info"].get("model")
                                if m and isinstance(m, str):
                                    model = m
                            elif otype == "event_msg" and payload.get("type") == "token_count":
                                info = payload.get("info")
                                if not isinstance(info, dict):
                                    continue
                                if isinstance(info.get("model"), str) and info["model"]:
                                    model = info["model"]
                                tot_u = info.get("total_token_usage")
                                last_u = info.get("last_token_usage")
                                tot_key = None
                                if isinstance(tot_u, dict):
                                    tot_key = (
                                        int(tot_u.get("input_tokens") or 0),
                                        int(tot_u.get("cached_input_tokens") or 0),
                                        int(tot_u.get("output_tokens") or 0),
                                        int(tot_u.get("reasoning_output_tokens") or 0),
                                    )
                                    if prev_tot is not None and tot_key == prev_tot:
                                        continue
                                if isinstance(last_u, dict):
                                    raw_in = int(last_u.get("input_tokens") or 0)
                                    cache_tok = int(last_u.get("cached_input_tokens") or 0)
                                    out_tok = int(last_u.get("output_tokens") or 0)
                                    think_tok = int(last_u.get("reasoning_output_tokens") or 0)
                                elif tot_key is not None:
                                    if prev_tot is not None:
                                        raw_in = max(0, tot_key[0] - prev_tot[0])
                                        cache_tok = max(0, tot_key[1] - prev_tot[1])
                                        out_tok = max(0, tot_key[2] - prev_tot[2])
                                        think_tok = max(0, tot_key[3] - prev_tot[3])
                                    else:
                                        raw_in, cache_tok, out_tok, think_tok = tot_key
                                else:
                                    continue

                                if tot_key is not None:
                                    prev_tot = tot_key
                                in_tok = max(0, raw_in - cache_tok)
                                if in_tok + cache_tok + out_tok <= 0:
                                    continue

                                use_ts = ts if ts is not None else (stamps[-1] if stamps else os.path.getmtime(path))
                                day = datetime.fromtimestamp(use_ts).strftime("%Y-%m-%d")

                                r = rows[(day, model)]
                                r["n"] += 1
                                r["in"] += in_tok
                                r["out"] += out_tok
                                r["think"] += think_tok
                                r["cache"] += cache_tok
                                if not r["name"]:
                                    r["name"] = model

                                if acc_label:
                                    ar = acc_rows[(acc_label, day, model)]
                                    ar["n"] += 1
                                    ar["in"] += in_tok
                                    ar["out"] += out_tok
                                    ar["think"] += think_tok
                                    ar["cache"] += cache_tok
                                    if not ar["name"]:
                                        ar["name"] = model
                    if stamps:
                        conversations += 1
                        stamps_by_conv[path] = sorted(stamps)
                except Exception:
                    errors += 1
    return conversations, errors


def main():
    args = sys.argv[1:]
    codex_mode = False
    if args and args[0] == "--codex":
        codex_mode = True
        args = args[1:]

    targets = []
    for arg in args:
        if not os.path.exists(arg) and "=" in arg:
            label, base = arg.split("=", 1)
        else:
            label, base = "", arg
        targets.append((label, base))

    rows = defaultdict(lambda: {"n": 0, "in": 0, "out": 0, "think": 0, "cache": 0, "cw": 0,
                                "gen": 0.0, "ttft": 0.0, "cr": 0, "name": ""})
    acc_rows = defaultdict(lambda: {"n": 0, "in": 0, "out": 0, "think": 0, "cache": 0, "cw": 0,
                                    "gen": 0.0, "name": ""})
    stamps_by_conv = {}
    conversations = errors = 0

    if codex_mode:
        conversations, errors = collect_codex(targets, rows, acc_rows, stamps_by_conv)
    else:
        for acc_label, base in targets:
            for path in glob.glob(os.path.join(base, "conversations", "*.db")):
                tmp = None
                try:
                    con, tmp = open_db(path)
                    steps = {}
                    for idx, meta in con.execute("select idx, metadata from steps"):
                        try:
                            created = first(fields(meta), 1)
                            if created:
                                steps[idx] = first(fields(created), 1, 0)
                        except Exception:
                            pass
                    if not steps:
                        con.close()
                        continue
                    conversations += 1
                    fallback = max(steps.values())
                    stamps_by_conv[path] = sorted(steps.values())

                    for (data,) in con.execute("select data from gen_metadata"):
                        try:
                            gm = fields(data)
                            chat = first(gm, 1)
                            if not chat:
                                continue
                            cm = fields(chat)
                            usage = fields(first(cm, 4, b""))
                            custom = {}
                            for f, _, v in cm:
                                if f == 20:
                                    kv = fields(v)
                                    custom[first(kv, 1, b"").decode("utf-8", "replace")] = first(kv, 2, b"").decode("utf-8", "replace")
                            model = custom.get("model_enum") or "MODEL_%s" % first(cm, 3, 0)
                            name = (first(cm, 21) or first(cm, 19) or b"").decode("utf-8", "replace")
                            idxs = [steps[i] for i in packed(gm, 2) if i in steps]
                            ts = min(idxs) if idxs else fallback
                            day = datetime.fromtimestamp(ts).strftime("%Y-%m-%d")

                            in_tok = first(usage, 2, 0)
                            out_tok = first(usage, 3, 0)
                            think_tok = first(usage, 9, 0)
                            cache_tok = first(usage, 5, 0)
                            cw_tok = first(usage, 4, 0)
                            ttft_sec = duration(first(cm, 11))
                            gen_sec = ttft_sec + duration(first(cm, 12))
                            cr_val = first(cm, 13, 0)

                            r = rows[(day, model)]
                            r["n"] += 1
                            r["in"] += in_tok
                            r["out"] += out_tok
                            r["think"] += think_tok
                            r["cache"] += cache_tok
                            r["cw"] += cw_tok
                            r["ttft"] += ttft_sec
                            r["gen"] += gen_sec
                            r["cr"] += cr_val
                            if name and not r["name"]:
                                r["name"] = name

                            if acc_label:
                                ar = acc_rows[(acc_label, day, model)]
                                ar["n"] += 1
                                ar["in"] += in_tok
                                ar["out"] += out_tok
                                ar["think"] += think_tok
                                ar["cache"] += cache_tok
                                ar["cw"] += cw_tok
                                ar["gen"] += gen_sec
                                if name and not ar["name"]:
                                    ar["name"] = name
                        except Exception:
                            errors += 1
                    con.close()
                except Exception:
                    errors += 1
                finally:
                    if tmp:
                        shutil.rmtree(tmp, ignore_errors=True)

    # активность: шаги всех разговоров на одной шкале, паузы больше ACTIVE_GAP не считаем
    activity = defaultdict(lambda: {"sec": 0.0, "conv": set(), "steps": 0})
    events = sorted((t, c) for c, ts in stamps_by_conv.items() for t in ts)
    prev = None
    for t, c in events:
        day = datetime.fromtimestamp(t).strftime("%Y-%m-%d")
        a = activity[day]
        a["steps"] += 1
        a["conv"].add(c)
        if prev is not None and 0 <= t - prev <= ACTIVE_GAP:
            a["sec"] += t - prev
        prev = t

    out = {
        "conversations": conversations,
        "errors": errors,
        "first": events[0][0] if events else None,
        "last": events[-1][0] if events else None,
        "rows": [dict(d=d, m=m, **{k: (round(v, 2) if isinstance(v, float) else v) for k, v in r.items()})
                 for (d, m), r in sorted(rows.items())],
        "acc_rows": [dict(a=a, d=d, m=m, **{k: (round(v, 2) if isinstance(v, float) else v) for k, v in r.items()})
                     for (a, d, m), r in sorted(acc_rows.items())],
        "activity": [{"d": d, "min": round(a["sec"] / 60, 1), "conv": len(a["conv"]), "steps": a["steps"]}
                     for d, a in sorted(activity.items())],
        # дни, в которые шёл каждый разговор: чтобы считать разговоры за период без повторов
        "convs": [sorted({datetime.fromtimestamp(t).strftime("%Y-%m-%d") for t in ts})
                  for ts in stamps_by_conv.values()],
    }
    json.dump(out, sys.stdout, ensure_ascii=True)


if __name__ == "__main__":
    main()
