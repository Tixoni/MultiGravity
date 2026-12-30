"""Статистика использования Antigravity и Codex по локальной истории разговоров.

Читает:
- Antigravity: ~/.gemini/antigravity/conversations/*.db (protobuf, только на чтение)
- Codex: в приоритете точные данные самого Codex из sessions/**/*.jsonl и *.jsonl.zst
  (token_count / token_usage_record + длительности ходов из thread_history_1.sqlite),
  при отсутствии rollout — фолбэк на state_5.sqlite + thread_history_1.sqlite,
  а для локально сохранённого каталога чатов ChatGPT (sqlite/codex.db) — восстановление
  разговоров и активности без искажения точных счётчиков токенов.

Использование:
    python -I stats.py <папка> [ещё папки или имя=папка ...]
    python -I stats.py --codex <папка> [ещё папки или имя=папка ...]
    python -I stats.py --mixed <имя=папка> [codex:имя=папка ...]
"""
import ctypes
import ctypes.util
import glob
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

ACTIVE_GAP = 10 * 60  # паузы длиннее 10 минут не считаются активностью
CACHE_VERSION = 4
AGY_CACHE_VERSION = 1
MAX_LINE_KEEP = 65536  # метаданные и token_count всегда маленькие; гигантские base64-строки пропускаем
UUID_RE = re.compile(r"([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})")
TS_PREFIX_RE = re.compile(rb'"timestamp"\s*:\s*"([^"]{10,40})"')

EFFORT_LABELS = {
    "xhigh": "XHigh",
    "high": "High",
    "medium": "Medium",
    "low": "Low",
    "minimal": "Minimal",
    "none": "None",
}


# --- protobuf разбор для Antigravity -----------------------------------------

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
        con = sqlite3.connect("file:" + path + "?mode=ro", uri=True, timeout=1.5)
        con.execute("select count(*) from sqlite_master").fetchone()
        return con, None
    except sqlite3.Error:
        # база занята запущенным процессом — читаем временную копию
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


def norm_unix_ts(val):
    if val is None:
        return None
    try:
        v = float(val)
    except Exception:
        return None
    if v <= 0:
        return None
    if v > 1e12:
        v /= 1000.0
    if v < 1e9 or v > 3e9:
        return None
    return v


def format_codex_model(model, effort=""):
    m = (model or "codex").strip() or "codex"
    ef = (effort or "").strip().lower()
    if ef and "(" not in m:
        lbl = EFFORT_LABELS.get(ef, ef.capitalize())
        return f"{m} ({lbl})"
    return m


# --- потоковая распаковка .jsonl.zst без внешних pip-зависимостей ------------

class _ZstdInBuffer(ctypes.Structure):
    _fields_ = [("src", ctypes.c_void_p), ("size", ctypes.c_size_t), ("pos", ctypes.c_size_t)]


class _ZstdOutBuffer(ctypes.Structure):
    _fields_ = [("dst", ctypes.c_void_p), ("size", ctypes.c_size_t), ("pos", ctypes.c_size_t)]


_ZSTD_LIB = None
_ZSTD_MODE = None  # "stdlib" | "zstandard" | "pyzstd" | "ctypes" | "cli" | "none"
_ZSTD_CLI = None


def _find_zstd_dll():
    candidates = []
    pf = os.environ.get("ProgramFiles", r"C:\Program Files")
    winapps = os.path.join(pf, "WindowsApps")
    if os.path.isdir(winapps):
        for pat in (
            os.path.join(winapps, "OpenAI.CodexPrimaryRuntime*", "dependencies", "native", "poppler", "Library", "bin", "zstd.dll"),
            os.path.join(winapps, "OpenAI.CodexPrimaryRuntime*", "dependencies", "native", "poppler", "Library", "bin", "libzstd.dll"),
            os.path.join(winapps, "OpenAI.CodexPrimaryRuntime*", "dependencies", "native", "git", "ucrt64", "bin", "libzstd.dll"),
        ):
            candidates.extend(sorted(glob.glob(pat), reverse=True))
    candidates.extend([
        os.path.join(pf, "Git", "mingw64", "bin", "libzstd.dll"),
        os.path.join(pf, "Git", "usr", "bin", "msys-zstd-1.dll"),
    ])
    found = ctypes.util.find_library("zstd") or ctypes.util.find_library("libzstd")
    if found:
        candidates.append(found)
    for dll in candidates:
        if dll and os.path.isfile(dll):
            try:
                lib = ctypes.CDLL(dll)
                lib.ZSTD_createDStream.restype = ctypes.c_void_p
                lib.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]
                lib.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
                lib.ZSTD_initDStream.restype = ctypes.c_size_t
                lib.ZSTD_decompressStream.argtypes = [
                    ctypes.c_void_p,
                    ctypes.POINTER(_ZstdOutBuffer),
                    ctypes.POINTER(_ZstdInBuffer),
                ]
                lib.ZSTD_decompressStream.restype = ctypes.c_size_t
                lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
                lib.ZSTD_isError.restype = ctypes.c_uint
                return lib
            except Exception:
                continue
    return None


def _init_zstd():
    global _ZSTD_LIB, _ZSTD_MODE, _ZSTD_CLI
    if _ZSTD_MODE is not None:
        return
    try:
        from compression import zstd as _stdlib_zstd  # Python 3.14+
        _ZSTD_LIB = _stdlib_zstd
        _ZSTD_MODE = "stdlib"
        return
    except Exception:
        pass
    try:
        import zstandard as _zstd_mod
        _ZSTD_LIB = _zstd_mod
        _ZSTD_MODE = "zstandard"
        return
    except Exception:
        pass
    try:
        import pyzstd as _pyzstd_mod
        _ZSTD_LIB = _pyzstd_mod
        _ZSTD_MODE = "pyzstd"
        return
    except Exception:
        pass
    lib = _find_zstd_dll()
    if lib is not None:
        _ZSTD_LIB = lib
        _ZSTD_MODE = "ctypes"
        return
    cli = shutil.which("zstd")
    if cli:
        _ZSTD_CLI = cli
        _ZSTD_MODE = "cli"
        return
    _ZSTD_MODE = "none"


def _iter_chunks_as_bounded_lines(chunk_iter):
    """Разбивает поток байт на строки: длинные строки (> MAX_LINE_KEEP) обрезаются до заголовка (64 Б) без O(N^2)."""
    parts = []
    plen = 0
    skip = False
    head = b""
    for block in chunk_iter:
        if not block:
            continue
        start = 0
        blen = len(block)
        while start < blen:
            nl = block.find(b"\n", start)
            if nl < 0:
                seg = block[start:]
                if not skip:
                    if plen + len(seg) > MAX_LINE_KEEP:
                        head = (b"".join(parts) + seg)[:96]
                        parts.clear()
                        plen = 0
                        skip = True
                    else:
                        parts.append(seg)
                        plen += len(seg)
                break
            if skip:
                yield (head, True)
                head = b""
                skip = False
            else:
                seg = block[start:nl]
                if parts:
                    parts.append(seg)
                    line = b"".join(parts)
                    parts.clear()
                    plen = 0
                else:
                    line = seg
                yield (line, False)
            start = nl + 1
    if skip and head:
        yield (head, True)
    elif parts:
        yield (b"".join(parts), False)


def _iter_zst_chunks_ctypes(path):
    lib = _ZSTD_LIB
    dstream = lib.ZSTD_createDStream()
    if not dstream:
        return
    try:
        lib.ZSTD_initDStream(dstream)
        out_buf = ctypes.create_string_buffer(512 * 1024)
        out_ptr = ctypes.addressof(out_buf)
        out_len = len(out_buf)
        with open(path, "rb") as f:
            while True:
                chunk = f.read(256 * 1024)
                if not chunk:
                    break
                in_arr = ctypes.create_string_buffer(chunk, len(chunk))
                in_b = _ZstdInBuffer(ctypes.addressof(in_arr), len(chunk), 0)
                while in_b.pos < in_b.size:
                    out_b = _ZstdOutBuffer(out_ptr, out_len, 0)
                    ret = lib.ZSTD_decompressStream(dstream, ctypes.byref(out_b), ctypes.byref(in_b))
                    if lib.ZSTD_isError(ret):
                        return
                    if out_b.pos:
                        yield out_buf.raw[:out_b.pos]
    finally:
        lib.ZSTD_freeDStream(dstream)


def _iter_zst_chunks(path):
    _init_zstd()
    if _ZSTD_MODE == "ctypes":
        yield from _iter_zst_chunks_ctypes(path)
    elif _ZSTD_MODE == "stdlib":
        with _ZSTD_LIB.open(path, "rb") as f:
            while True:
                b = f.read(512 * 1024)
                if not b:
                    break
                yield b
    elif _ZSTD_MODE == "zstandard":
        dctx = _ZSTD_LIB.ZstdDecompressor()
        with open(path, "rb") as fh, dctx.stream_reader(fh) as r:
            while True:
                b = r.read(512 * 1024)
                if not b:
                    break
                yield b
    elif _ZSTD_MODE == "pyzstd":
        with _ZSTD_LIB.open(path, "rb") as f:
            while True:
                b = f.read(512 * 1024)
                if not b:
                    break
                yield b
    elif _ZSTD_MODE == "cli":
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        p = subprocess.Popen([_ZSTD_CLI, "-dc", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, creationflags=flags)
        try:
            while True:
                b = p.stdout.read(512 * 1024)
                if not b:
                    break
                yield b
        finally:
            try:
                p.stdout.close()
            except Exception:
                pass
            p.wait()


def _iter_jsonl_chunks(path, offset=0):
    with open(path, "rb") as f:
        if offset > 0:
            f.seek(offset)
        while True:
            b = f.read(512 * 1024)
            if not b:
                break
            yield b


# --- кеш разобранных файлов Codex --------------------------------------------

def _default_cache_path():
    local = os.environ.get("LOCALAPPDATA")
    if local:
        return os.path.join(local, "MultiGravity", "codex-stats-cache.json")
    return os.path.join(tempfile.gettempdir(), "multigravity-codex-stats-cache.json")


def _load_cache(cache_path):
    if not cache_path or not os.path.isfile(cache_path):
        return {}
    try:
        with open(cache_path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if isinstance(obj, dict) and obj.get("v") == CACHE_VERSION and isinstance(obj.get("files"), dict):
            return obj["files"]
    except Exception:
        pass
    return {}


def _save_cache(cache_path, files_map):
    if not cache_path:
        return
    try:
        os.makedirs(os.path.dirname(cache_path), exist_ok=True)
        tmp = cache_path + ".tmp." + str(os.getpid())
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"v": CACHE_VERSION, "files": files_map}, f, ensure_ascii=True, separators=(",", ":"))
        os.replace(tmp, cache_path)
    except Exception:
        pass


# --- разбор одного rollout-файла Codex (.jsonl / .jsonl.zst) -----------------

def _extract_msg_chars(payload):
    """Грубая оценка длины текста сообщения для колхозного фолбэка, если в файле нет token_count."""
    if not isinstance(payload, dict):
        return 0, ""
    role = payload.get("role") or ""
    chars = 0
    content = payload.get("content")
    if isinstance(content, str):
        chars += len(content)
    elif isinstance(content, list):
        for item in content:
            if isinstance(item, dict):
                t = item.get("text")
                if isinstance(t, str):
                    chars += len(t)
    elif isinstance(payload.get("message"), str):
        chars += len(payload["message"])
    return chars, role


def _parse_codex_file(path, cached=None):
    st = os.stat(path)
    mtime_ns = int(getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9)))
    size = int(st.st_size)
    is_zst = path.endswith(".jsonl.zst")

    if cached and cached.get("mtime_ns") == mtime_ns and cached.get("size") == size:
        return cached, False

    if is_zst:
        _init_zstd()
        if _ZSTD_MODE == "none":
            return None, False

    # Инкрементальное дочитывание растущего .jsonl-файла с последнего байта
    incremental = (
        not is_zst
        and cached is not None
        and cached.get("has_exact")
        and isinstance(cached.get("offset"), int)
        and 0 < cached["offset"] <= size
        and cached.get("size") == cached["offset"]
    )

    if incremental:
        offset = cached["offset"]
        thread_id = cached.get("thread_id") or ""
        model = cached.get("model") or "codex"
        effort = cached.get("effort") or ""
        pt = cached.get("prev_tot")
        prev_tot = tuple(pt) if isinstance(pt, list) and len(pt) == 4 else None
        rows = {k: list(v) for k, v in (cached.get("rows") or {}).items()}
        stamps_buckets = set(cached.get("stamps") or [])
        days_set = set(cached.get("days") or [])
        has_tc = True
        tur_rows = {}
        est_in_ch = est_out_ch = est_turns = 0
        est_day = ""
    else:
        offset = 0
        m_uuid = UUID_RE.search(os.path.basename(path))
        thread_id = m_uuid.group(1) if m_uuid else ""
        model = "codex"
        effort = ""
        prev_tot = None
        rows = {}
        stamps_buckets = set()
        days_set = set()
        has_tc = False
        tur_rows = {}
        est_in_ch = est_out_ch = est_turns = 0
        est_day = ""

    chunk_iter = _iter_zst_chunks(path) if is_zst else _iter_jsonl_chunks(path, offset)
    last_ts = None

    for raw, truncated in _iter_chunks_as_bounded_lines(chunk_iter):
        if not raw:
            continue
        if truncated:
            m = TS_PREFIX_RE.search(raw)
            if m:
                ts = parse_iso_ts(m.group(1).decode("ascii", "ignore"))
                if ts is not None:
                    last_ts = ts
                    stamps_buckets.add(int(ts // 30) * 30)
                    days_set.add(datetime.fromtimestamp(ts).strftime("%Y-%m-%d"))
            continue

        # Быстрый фильтр до json.loads: для обычных строк достаём только timestamp
        interesting = (
            b'"token_count"' in raw
            or b'"turn_context"' in raw
            or b'"session_meta"' in raw
            or b'"token_usage_record"' in raw
            or (not has_tc and (b'"response_item"' in raw or b'"user_message"' in raw or b'"agent_message"' in raw))
        )
        if not interesting:
            m = TS_PREFIX_RE.search(raw[:120])
            if m:
                ts = parse_iso_ts(m.group(1).decode("ascii", "ignore"))
                if ts is not None:
                    last_ts = ts
                    stamps_buckets.add(int(ts // 30) * 30)
                    days_set.add(datetime.fromtimestamp(ts).strftime("%Y-%m-%d"))
            continue

        try:
            obj = json.loads(raw)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue

        ts = parse_iso_ts(obj.get("timestamp"))
        if ts is not None:
            last_ts = ts
            stamps_buckets.add(int(ts // 30) * 30)
            day_str = datetime.fromtimestamp(ts).strftime("%Y-%m-%d")
            days_set.add(day_str)
        else:
            day_str = None

        otype = obj.get("type")
        payload = obj.get("payload")
        if not isinstance(payload, dict):
            continue

        if otype == "session_meta":
            # Сохраняем UUID из имени файла в приоритете (у subagent/форков session_meta может содержать id родителя)
            sid = payload.get("id")
            if isinstance(sid, str) and sid and not thread_id:
                thread_id = sid
            m = payload.get("model")
            if not m and isinstance(payload.get("info"), dict):
                m = payload["info"].get("model")
            if m and isinstance(m, str):
                model = m
        elif otype == "turn_context":
            m = payload.get("model")
            if m and isinstance(m, str):
                model = m
            ef = payload.get("effort") or payload.get("reasoning_effort")
            if ef and isinstance(ef, str):
                effort = ef
        elif otype == "token_usage_record":
            m = payload.get("model")
            if m and isinstance(m, str):
                model = m
            if not has_tc:
                u = payload.get("usage")
                if isinstance(u, dict):
                    raw_in = int(u.get("input_tokens") or 0)
                    cache_tok = int(u.get("cached_input_tokens") or 0)
                    cw_tok = int(u.get("cache_write_input_tokens") or 0)
                    out_tok = int(u.get("output_tokens") or 0)
                    think_tok = int(u.get("reasoning_output_tokens") or 0)
                    in_tok = max(0, raw_in - cache_tok)
                    if in_tok + cache_tok + out_tok > 0:
                        use_day = day_str or (datetime.fromtimestamp(last_ts).strftime("%Y-%m-%d") if last_ts else datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d"))
                        mk = use_day + "|" + format_codex_model(model, effort)
                        r = tur_rows.get(mk)
                        if r is None:
                            tur_rows[mk] = [1, in_tok, out_tok, think_tok, cache_tok, cw_tok]
                        else:
                            r[0] += 1; r[1] += in_tok; r[2] += out_tok; r[3] += think_tok; r[4] += cache_tok; r[5] += cw_tok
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
            cw_tok = 0
            if isinstance(last_u, dict):
                raw_in = int(last_u.get("input_tokens") or 0)
                cache_tok = int(last_u.get("cached_input_tokens") or 0)
                cw_tok = int(last_u.get("cache_write_input_tokens") or 0)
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
            has_tc = True
            use_day = day_str or (datetime.fromtimestamp(last_ts).strftime("%Y-%m-%d") if last_ts else datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d"))
            mk = use_day + "|" + format_codex_model(model, effort)
            r = rows.get(mk)
            if r is None:
                rows[mk] = [1, in_tok, out_tok, think_tok, cache_tok, cw_tok]
            else:
                r[0] += 1; r[1] += in_tok; r[2] += out_tok; r[3] += think_tok; r[4] += cache_tok; r[5] += cw_tok
        elif not has_tc and otype == "response_item":
            ch, role = _extract_msg_chars(payload)
            if ch > 0:
                if role == "assistant":
                    est_out_ch += ch
                    est_turns += 1
                else:
                    est_in_ch += ch
                if day_str:
                    est_day = day_str

    # Приоритет 1а: token_count; Приоритет 1б: token_usage_record (если token_count отсутствовал)
    has_exact = has_tc
    if not has_tc and tur_rows:
        rows = tur_rows
        has_exact = True

    est = None
    if not has_exact and (est_in_ch > 0 or est_out_ch > 0):
        use_day = est_day or (sorted(days_set)[-1] if days_set else datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d"))
        est = [max(1, est_turns), max(1, est_in_ch // 4), max(0, est_out_ch // 4), use_day, format_codex_model(model, effort)]

    entry = {
        "mtime_ns": mtime_ns,
        "size": size,
        "offset": 0 if is_zst else size,
        "thread_id": thread_id,
        "model": model,
        "effort": effort,
        "prev_tot": list(prev_tot) if prev_tot is not None else None,
        "has_exact": has_exact,
        "rows": rows,
        "stamps": sorted(stamps_buckets),
        "days": sorted(days_set),
        "est": est,
    }
    return entry, True


def _load_codex_turn_durations(base):
    """Читает длительности ходов и метаданные из thread_history_1.sqlite (если есть)."""
    db_path = os.path.join(base, "thread_history_1.sqlite")
    by_thread_day = defaultdict(lambda: defaultdict(lambda: [0.0, 0]))  # thread_id -> day -> [gen_sec, turns]
    stamps_by_thread = defaultdict(list)
    if not os.path.isfile(db_path):
        return by_thread_day, stamps_by_thread
    tmp = None
    try:
        con, tmp = open_db(db_path)
        for tid, s_at, c_at, dur_ms in con.execute(
            "SELECT thread_id, started_at, completed_at, duration_ms FROM thread_turns"
        ):
            if not tid:
                continue
            ts0 = norm_unix_ts(s_at)
            ts1 = norm_unix_ts(c_at)
            use_ts = ts0 or ts1
            if ts0:
                stamps_by_thread[tid].append(ts0)
            if ts1:
                stamps_by_thread[tid].append(ts1)
            if use_ts:
                day = datetime.fromtimestamp(use_ts).strftime("%Y-%m-%d")
                rec = by_thread_day[tid][day]
                rec[1] += 1
                if dur_ms and dur_ms > 0:
                    # ограничиваем выбросы (например, спящий режим ПК во время ожидания)
                    rec[0] += min(float(dur_ms) / 1000.0, 3600.0)
        con.close()
    except Exception:
        pass
    finally:
        if tmp:
            shutil.rmtree(tmp, ignore_errors=True)
    return by_thread_day, stamps_by_thread


def _add_row_metrics(rows, acc_rows, acc_label, provider, day, model_key, n, in_tok, out_tok, think_tok, cache_tok, cw_tok, gen_sec=0.0):
    r = rows[(provider, day, model_key)]
    r["n"] += n
    r["in"] += in_tok
    r["out"] += out_tok
    r["think"] += think_tok
    r["cache"] += cache_tok
    r["cw"] += cw_tok
    r["gen"] += gen_sec
    if not r["name"]:
        r["name"] = model_key
    if acc_label:
        ar = acc_rows[(acc_label, provider, day, model_key)]
        ar["n"] += n
        ar["in"] += in_tok
        ar["out"] += out_tok
        ar["think"] += think_tok
        ar["cache"] += cache_tok
        ar["cw"] += cw_tok
        ar["gen"] += gen_sec
        if not ar["name"]:
            ar["name"] = model_key


def collect_codex(targets, rows, acc_rows, stamps_by_conv, cache_path=None):
    conversations = errors = 0
    sources = {"rollout": 0, "sqlite": 0, "estimated": 0, "catalog": 0}
    cache = _load_cache(cache_path)
    cache_dirty = False

    for acc_label, base in targets:
        if not base or not os.path.isdir(base):
            continue

        turn_gen_by_thread, turn_stamps_by_thread = _load_codex_turn_durations(base)
        covered_tids = set()
        exact_tids = set()

        # --- ПРИОРИТЕТ 1: точные rollout-файлы sessions/**/*.jsonl и *.jsonl.zst ---
        sess_root = os.path.join(base, "sessions")
        rollout_files = []
        if os.path.isdir(sess_root):
            for dirpath, _, filenames in os.walk(sess_root):
                for fn in filenames:
                    if fn.endswith(".jsonl") or fn.endswith(".jsonl.zst"):
                        rollout_files.append(os.path.join(dirpath, fn))

        parsed_entries = []
        if rollout_files:
            to_parse = []
            for fp in rollout_files:
                ck = fp.lower()
                c_ent = cache.get(ck)
                try:
                    st = os.stat(fp)
                    m_ns = int(getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9)))
                    if c_ent and c_ent.get("mtime_ns") == m_ns and c_ent.get("size") == int(st.st_size):
                        parsed_entries.append((fp, c_ent))
                    else:
                        to_parse.append((fp, c_ent))
                except Exception:
                    errors += 1

            if to_parse:
                if len(to_parse) > 2:
                    workers = min(6, max(2, os.cpu_count() or 4))
                    with ThreadPoolExecutor(max_workers=workers) as pool:
                        futs = [(fp, pool.submit(_parse_codex_file, fp, c_ent)) for fp, c_ent in to_parse]
                        for fp, fut in futs:
                            try:
                                ent, dirty = fut.result()
                                if ent is not None:
                                    parsed_entries.append((fp, ent))
                                    if dirty:
                                        cache[fp.lower()] = ent
                                        cache_dirty = True
                            except Exception:
                                errors += 1
                else:
                    for fp, c_ent in to_parse:
                        try:
                            ent, dirty = _parse_codex_file(fp, c_ent)
                            if ent is not None:
                                parsed_entries.append((fp, ent))
                                if dirty:
                                    cache[fp.lower()] = ent
                                    cache_dirty = True
                        except Exception:
                            errors += 1

        for fp, ent in parsed_entries:
            m_fn = UUID_RE.search(os.path.basename(fp))
            file_tid = m_fn.group(1) if m_fn else ""
            tid = file_tid or (ent.get("thread_id") or "")
            stamps = list(ent.get("stamps") or [])
            ent_rows = ent.get("rows") or {}
            has_exact = bool(ent.get("has_exact")) and bool(ent_rows)

            if has_exact:
                for xid in (file_tid, ent.get("thread_id") or ""):
                    if xid:
                        covered_tids.add(xid)
                        exact_tids.add(xid)

            # Распределяем точное время генерации (duration_ms из thread_history_1.sqlite) по дням этого треда
            gen_by_day = {}
            if tid and tid in turn_gen_by_thread:
                for d, (gsec, _tn) in turn_gen_by_thread[tid].items():
                    if gsec > 0:
                        gen_by_day[d] = gsec

            if has_exact:
                sources["rollout"] += 1
                # находим доминирующую модель треда в каждый день, чтобы привязать время генерации
                dom_model = {}
                for mk, vals in ent_rows.items():
                    d, mkey = mk.split("|", 1)
                    tot_v = vals[1] + vals[2] + vals[4]
                    if d not in dom_model or tot_v > dom_model[d][1]:
                        dom_model[d] = (mkey, tot_v)
                for mk, vals in ent_rows.items():
                    d, mkey = mk.split("|", 1)
                    gsec = 0.0
                    if d in gen_by_day and dom_model.get(d, (None,))[0] == mkey:
                        gsec = gen_by_day.pop(d)
                    _add_row_metrics(
                        rows, acc_rows, acc_label, "codex", d, mkey,
                        vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], gsec
                    )
                if stamps:
                    conversations += 1
                    stamps_by_conv[("codex", fp)] = sorted(stamps)
            elif ent.get("est"):
                # Фолбэк для rollout без token_count: оценка по длине сообщений
                if tid:
                    covered_tids.add(tid)
                sources["estimated"] += 1
                en, ein, eout, eday, emodel = ent["est"]
                gsec = sum(gen_by_day.values())
                _add_row_metrics(rows, acc_rows, acc_label, "codex", eday, emodel, en, ein, eout, 0, 0, 0, gsec)
                if stamps:
                    conversations += 1
                    stamps_by_conv[("codex", fp)] = sorted(stamps)

        # --- ПРИОРИТЕТ 2: фолбэк на state_5.sqlite + thread_history_1.sqlite ---
        # Срабатывает только для тредов, которых не было в rollout (или если на ПК нет zstd)
        state_db = os.path.join(base, "state_5.sqlite")
        if os.path.isfile(state_db):
            tmp = None
            try:
                con, tmp = open_db(state_db)
                for tid, created_at, updated_at, tok_used, t_model, t_effort in con.execute(
                    "SELECT id, created_at, updated_at, tokens_used, model, reasoning_effort FROM threads"
                ):
                    if not tid or tid in exact_tids or tid in covered_tids:
                        continue
                    tok_used = int(tok_used or 0)
                    if tok_used <= 0:
                        continue
                    covered_tids.add(tid)
                    sources["sqlite"] += 1
                    mkey = format_codex_model(t_model or "codex", t_effort or "")
                    # Оценка разбивки (типичное соотношение кеша/входа/выхода в Codex) при сохранении точного total tokens_used
                    est_cache = int(tok_used * 0.85)
                    est_out = max(1, int(tok_used * 0.015))
                    est_in = max(0, tok_used - est_cache - est_out)

                    t_days = turn_gen_by_thread.get(tid)
                    if t_days:
                        tot_turns = sum(v[1] for v in t_days.values()) or 1
                        for d, (gsec, tn) in t_days.items():
                            share = tn / tot_turns
                            _add_row_metrics(
                                rows, acc_rows, acc_label, "codex", d, mkey,
                                max(1, tn),
                                int(round(est_in * share)),
                                int(round(est_out * share)),
                                0,
                                int(round(est_cache * share)),
                                0,
                                gsec,
                            )
                        ts_list = turn_stamps_by_thread.get(tid) or []
                    else:
                        ts0 = norm_unix_ts(created_at)
                        ts1 = norm_unix_ts(updated_at)
                        use_ts = ts1 or ts0
                        if use_ts:
                            d = datetime.fromtimestamp(use_ts).strftime("%Y-%m-%d")
                            _add_row_metrics(rows, acc_rows, acc_label, "codex", d, mkey, max(1, tok_used // 50000), est_in, est_out, 0, est_cache, 0, 0.0)
                        ts_list = [t for t in (ts0, ts1) if t]

                    if ts_list:
                        conversations += 1
                        stamps_by_conv[("codex", "state:" + tid)] = sorted(ts_list)
                con.close()
            except Exception:
                errors += 1
            finally:
                if tmp:
                    shutil.rmtree(tmp, ignore_errors=True)

        # --- ПРИОРИТЕТ 3: локальный каталог чатов ChatGPT (sqlite/codex.db) ---
        # Восстанавливает число чатов и активность по дням (без выдумывания фейковых токенов/стоимости)
        cat_db = os.path.join(base, "sqlite", "codex.db")
        if os.path.isfile(cat_db):
            tmp = None
            try:
                con, tmp = open_db(cat_db)
                for tid, s_cr, s_up in con.execute(
                    "SELECT thread_id, source_created_at, source_updated_at FROM local_thread_catalog WHERE source_kind='chatgpt'"
                ):
                    if not tid or tid in covered_tids:
                        continue
                    ts0 = norm_unix_ts(s_cr)
                    ts1 = norm_unix_ts(s_up)
                    if not ts0 and not ts1:
                        continue
                    covered_tids.add(tid)
                    sources["catalog"] += 1
                    a = ts0 or ts1
                    b = ts1 or ts0
                    if b < a:
                        a, b = b, a
                    # Ограничиваем интервал одного облачного чата окном ACTIVE_GAP, чтобы простой не раздувал активность
                    span_end = min(b, a + ACTIVE_GAP)
                    st_list = [a] if span_end <= a else [a, span_end]
                    conversations += 1
                    stamps_by_conv[("codex", "chatgpt:" + tid)] = st_list
                con.close()
            except Exception:
                pass
            finally:
                if tmp:
                    shutil.rmtree(tmp, ignore_errors=True)

    if cache_dirty:
        _save_cache(cache_path, cache)

    return conversations, errors, sources


def _agy_cache_path(codex_cache_path):
    if codex_cache_path:
        d = os.path.dirname(codex_cache_path)
        if d:
            return os.path.join(d, "antigravity-stats-cache.json")
    local = os.environ.get("LOCALAPPDATA")
    if local:
        return os.path.join(local, "MultiGravity", "antigravity-stats-cache.json")
    return os.path.join(tempfile.gettempdir(), "multigravity-antigravity-stats-cache.json")


def _load_cache_ver(cache_path, ver):
    if not cache_path or not os.path.isfile(cache_path):
        return {}
    try:
        with open(cache_path, "r", encoding="utf-8") as f:
            obj = json.load(f)
        if isinstance(obj, dict) and obj.get("v") == ver and isinstance(obj.get("files"), dict):
            return obj["files"]
    except Exception:
        pass
    return {}


def _save_cache_ver(cache_path, ver, files_map):
    if not cache_path:
        return
    try:
        os.makedirs(os.path.dirname(cache_path), exist_ok=True)
        tmp = cache_path + ".tmp." + str(os.getpid())
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"v": ver, "files": files_map}, f, ensure_ascii=True, separators=(",", ":"))
        os.replace(tmp, cache_path)
    except Exception:
        pass


def _stat_pair(de):
    st = de.stat()
    return int(getattr(st, "st_mtime_ns", int(st.st_mtime * 1e9))), int(st.st_size)


def _encode_stamps(ts_sorted):
    if not ts_sorted:
        return []
    out = [int(ts_sorted[0])]
    prev = out[0]
    for t in ts_sorted[1:]:
        ti = int(t)
        out.append(ti - prev)
        prev = ti
    return out


def _decode_stamps(enc):
    if not enc:
        return []
    out = [enc[0]]
    cur = enc[0]
    for d in enc[1:]:
        cur += d
        out.append(cur)
    return out


def _parse_antigravity_db(path, sig):
    tmp = None
    errs = 0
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
            return {"sig": sig, "stamps": [], "rows": {}}, 0

        stamps_sorted = sorted(steps.values())
        fallback = stamps_sorted[-1]
        day_cache = {}

        def _day_of(ts):
            hk = int(ts) // 3600
            d = day_cache.get(hk)
            if d is None:
                d = datetime.fromtimestamp(ts).strftime("%Y-%m-%d")
                day_cache[hk] = d
            return d

        db_rows = {}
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
                day = _day_of(ts)

                in_tok = first(usage, 2, 0)
                out_tok = first(usage, 3, 0)
                think_tok = first(usage, 9, 0)
                cache_tok = first(usage, 5, 0)
                cw_tok = first(usage, 4, 0)
                ttft_sec = duration(first(cm, 11))
                gen_sec = ttft_sec + duration(first(cm, 12))
                cr_val = first(cm, 13, 0)

                mk = day + "|" + model
                r = db_rows.get(mk)
                if r is None:
                    db_rows[mk] = [1, in_tok, out_tok, think_tok, cache_tok, cw_tok, ttft_sec, gen_sec, cr_val, name]
                else:
                    r[0] += 1; r[1] += in_tok; r[2] += out_tok; r[3] += think_tok
                    r[4] += cache_tok; r[5] += cw_tok; r[6] += ttft_sec; r[7] += gen_sec; r[8] += cr_val
                    if name and not r[9]:
                        r[9] = name
            except Exception:
                errs += 1
        con.close()
        return {"sig": sig, "stamps": _encode_stamps(stamps_sorted), "rows": db_rows}, errs
    except Exception:
        return None, errs + 1
    finally:
        if tmp:
            shutil.rmtree(tmp, ignore_errors=True)


def collect_antigravity(targets, rows, acc_rows, stamps_by_conv, cache_path=None):
    conversations = errors = 0
    agy_cache_file = _agy_cache_path(cache_path)
    cache = _load_cache_ver(agy_cache_file, AGY_CACHE_VERSION)
    cache_dirty = False

    work_items = []  # (acc_label, path, sig)
    cached_items = []  # (acc_label, path, entry)

    for acc_label, base in targets:
        if not base or not os.path.isdir(base):
            continue
        conv_dir = os.path.join(base, "conversations")
        if not os.path.isdir(conv_dir):
            continue
        try:
            db_entries = []
            wal_sigs = {}
            with os.scandir(conv_dir) as it:
                for de in it:
                    nm = de.name
                    if nm.endswith(".db-wal"):
                        try:
                            wal_sigs[nm[:-4].lower()] = _stat_pair(de)
                        except OSError:
                            pass
                    elif nm.endswith(".db"):
                        db_entries.append(de)
            for de in db_entries:
                path = de.path
                try:
                    m_ns, sz = _stat_pair(de)
                except OSError:
                    errors += 1
                    continue
                wm_ns, wsz = wal_sigs.get(de.name.lower(), (0, 0))
                sig = [m_ns, sz, wm_ns, wsz]
                ck = path.lower()
                ent = cache.get(ck)
                if ent is not None and ent.get("sig") == sig:
                    cached_items.append((acc_label, path, ent))
                else:
                    work_items.append((acc_label, path, sig))
        except OSError:
            errors += 1

    if work_items:
        if len(work_items) > 2:
            workers = min(3, max(2, os.cpu_count() or 2))
            with ThreadPoolExecutor(max_workers=workers) as pool:
                futs = [(acc_label, path, pool.submit(_parse_antigravity_db, path, sig)) for acc_label, path, sig in work_items]
                for acc_label, path, fut in futs:
                    try:
                        ent, errs = fut.result()
                        errors += errs
                        if ent is not None:
                            cached_items.append((acc_label, path, ent))
                            cache[path.lower()] = ent
                            cache_dirty = True
                    except Exception:
                        errors += 1
        else:
            for acc_label, path, sig in work_items:
                ent, errs = _parse_antigravity_db(path, sig)
                errors += errs
                if ent is not None:
                    cached_items.append((acc_label, path, ent))
                    cache[path.lower()] = ent
                    cache_dirty = True

    for acc_label, path, ent in cached_items:
        enc_stamps = ent.get("stamps")
        if not enc_stamps:
            continue
        conversations += 1
        stamps_by_conv[("gemini", path)] = _decode_stamps(enc_stamps)
        for mk, v in (ent.get("rows") or {}).items():
            day, model = mk.split("|", 1)
            r = rows[("gemini", day, model)]
            r["n"] += v[0]
            r["in"] += v[1]
            r["out"] += v[2]
            r["think"] += v[3]
            r["cache"] += v[4]
            r["cw"] += v[5]
            r["ttft"] += v[6]
            r["gen"] += v[7]
            r["cr"] += v[8]
            if v[9] and not r["name"]:
                r["name"] = v[9]
            if acc_label:
                ar = acc_rows[(acc_label, "gemini", day, model)]
                ar["n"] += v[0]
                ar["in"] += v[1]
                ar["out"] += v[2]
                ar["think"] += v[3]
                ar["cache"] += v[4]
                ar["cw"] += v[5]
                ar["gen"] += v[7]
                if v[9] and not ar["name"]:
                    ar["name"] = v[9]

    if cache_dirty:
        _save_cache_ver(agy_cache_file, AGY_CACHE_VERSION, cache)

    return conversations, errors


_DAY_CACHE = {}


def _ts_to_day(t):
    hk = int(t) // 3600
    d = _DAY_CACHE.get(hk)
    if d is None:
        d = datetime.fromtimestamp(t).strftime("%Y-%m-%d")
        _DAY_CACHE[hk] = d
    return d


def _calc_active_seconds(events):
    by_day = defaultdict(float)
    prev = None
    for t in sorted(events):
        day = _ts_to_day(t)
        if prev is not None and 0 <= t - prev <= ACTIVE_GAP:
            by_day[day] += t - prev
        prev = t
    return by_day


def main():
    args = sys.argv[1:]
    mode = "gemini"
    cache_path = _default_cache_path()
    filtered = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--codex":
            mode = "codex"
        elif a == "--mixed":
            mode = "mixed"
        elif a == "--cache" and i + 1 < len(args):
            i += 1
            cache_path = args[i]
        else:
            filtered.append(a)
        i += 1

    targets = []
    for arg in filtered:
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
    codex_sources = {"rollout": 0, "sqlite": 0, "estimated": 0, "catalog": 0}

    if mode == "codex":
        c, e, codex_sources = collect_codex(targets, rows, acc_rows, stamps_by_conv, cache_path)
        conversations += c
        errors += e
    elif mode == "mixed":
        agy_t = [(lbl, p) for lbl, p in targets if not lbl.startswith("codex:")]
        cdx_t = [(lbl, p) for lbl, p in targets if lbl.startswith("codex:")]
        c1, e1 = collect_antigravity(agy_t, rows, acc_rows, stamps_by_conv, cache_path)
        c2, e2, codex_sources = collect_codex(cdx_t, rows, acc_rows, stamps_by_conv, cache_path)
        conversations = c1 + c2
        errors = e1 + e2
    else:
        c, e = collect_antigravity(targets, rows, acc_rows, stamps_by_conv, cache_path)
        conversations += c
        errors += e

    # активность: общая шкала (без двойного счёта при параллельной работе) + отдельно Gemini и Codex
    activity = defaultdict(lambda: {"sec": 0.0, "conv": set(), "steps": 0, "g_steps": 0, "c_steps": 0})
    all_events = []
    gem_events = []
    cdx_events = []
    convs_all = []
    convs_g = []
    convs_c = []
    for (prov, cid), ts_list in stamps_by_conv.items():
        day_list = sorted({_ts_to_day(t) for t in ts_list})
        convs_all.append(day_list)
        if prov == "codex":
            convs_c.append(day_list)
        else:
            convs_g.append(day_list)
        for t in ts_list:
            all_events.append((t, cid, prov))
            if prov == "codex":
                cdx_events.append(t)
            else:
                gem_events.append(t)

    all_events.sort()
    prev = None
    for t, cid, prov in all_events:
        day = _ts_to_day(t)
        a = activity[day]
        a["steps"] += 1
        if prov == "codex":
            a["c_steps"] += 1
        else:
            a["g_steps"] += 1
        a["conv"].add(cid)
        if prev is not None and 0 <= t - prev <= ACTIVE_GAP:
            a["sec"] += t - prev
        prev = t

    g_sec_by_day = _calc_active_seconds(gem_events)
    c_sec_by_day = _calc_active_seconds(cdx_events)

    out = {
        "conversations": conversations,
        "errors": errors,
        "codex_sources": codex_sources,
        "first": all_events[0][0] if all_events else None,
        "last": all_events[-1][0] if all_events else None,
        "rows": [
            dict(p=p, d=d, m=m, **{k: (round(v, 2) if isinstance(v, float) else v) for k, v in r.items()})
            for (p, d, m), r in sorted(rows.items())
        ],
        "acc_rows": [
            dict(a=acc, p=p, d=d, m=m, **{k: (round(v, 2) if isinstance(v, float) else v) for k, v in r.items()})
            for (acc, p, d, m), r in sorted(acc_rows.items())
        ],
        "activity": [
            {
                "d": d,
                "min": round(a["sec"] / 60, 1),
                "g_min": round(g_sec_by_day.get(d, 0.0) / 60, 1),
                "c_min": round(c_sec_by_day.get(d, 0.0) / 60, 1),
                "conv": len(a["conv"]),
                "steps": a["steps"],
                "g_steps": a["g_steps"],
                "c_steps": a["c_steps"],
            }
            for d, a in sorted(activity.items())
        ],
        # дни, в которые шёл каждый разговор: чтобы считать разговоры за период без повторов
        "convs": convs_all,
        "convs_g": convs_g,
        "convs_c": convs_c,
    }
    json.dump(out, sys.stdout, ensure_ascii=True)


if __name__ == "__main__":
    main()
