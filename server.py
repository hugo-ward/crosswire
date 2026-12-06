#!/usr/bin/env python3
"""Crosswire: a local news reader that groups coverage of the same story across many outlets.

Headlines and summaries come from each publisher's public RSS feeds. Clicking an
article opens it on the publisher's site in your browser, where your subscription
login gets you past the paywall. Nothing is scraped from behind the paywall.

Run:  python3 server.py   then open http://127.0.0.1:8765
"""
import email.utils
import hashlib
import html
import ipaddress
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
import traceback
import urllib.request
import xml.etree.ElementTree as ET
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse, urlunparse

ROOT = Path(__file__).resolve().parent
CONFIG = json.loads((ROOT / "feeds.json").read_text())
DB_PATH = ROOT / "news.db"
# Listens on every interface so the iPhone web app can reach it, but answers only this Mac, the local
# network and Tailscale (see allowed_client). Set "host": "127.0.0.1" in feeds.json to keep it Mac-only.
HOST, PORT = CONFIG.get("host", "0.0.0.0"), 8765
PRIVATE_NETS = [ipaddress.ip_network(n) for n in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16",
    "100.64.0.0/10",  # Tailscale
    "::1/128", "fe80::/10", "fc00::/7")]
STATIC_FILES = {  # path -> (file under static/, content type)
    "/manifest.webmanifest": ("manifest.webmanifest", "application/manifest+json"),
    "/apple-touch-icon.png": ("icons/apple-touch-icon.png", "image/png"),
    "/icons/icon-192.png": ("icons/icon-192.png", "image/png"),
    "/icons/icon-512.png": ("icons/icon-512.png", "image/png"),
}


def allowed_client(addr):
    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return False
    if getattr(ip, "ipv4_mapped", None):
        ip = ip.ipv4_mapped
    return any(ip in n for n in PRIVATE_NETS)
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Crosswire/1.0"

# Similarity thresholds for grouping (TF-IDF cosine on headline + summary).
LINK_T = 0.30        # at or above this, two articles are treated as the same story
BORDER_T = 0.14      # between BORDER_T and LINK_T, cross-source pairs go to the local LLM
MAX_GAP_H = 48       # articles further apart than this are never grouped
MAX_CLUSTER = 14

# ---------------------------------------------------------------- database

db_lock = threading.RLock()
db = sqlite3.connect(DB_PATH, check_same_thread=False)
db.row_factory = sqlite3.Row
db.executescript("""
CREATE TABLE IF NOT EXISTS articles(
  id TEXT PRIMARY KEY, source TEXT, section TEXT, title TEXT, summary TEXT,
  url TEXT, author TEXT, image TEXT, published REAL, fetched REAL,
  read INTEGER DEFAULT 0, saved INTEGER DEFAULT 0);
CREATE INDEX IF NOT EXISTS idx_pub ON articles(published);
CREATE TABLE IF NOT EXISTS pair_checks(a TEXT, b TEXT, same INTEGER, PRIMARY KEY(a,b));
CREATE TABLE IF NOT EXISTS labels(key TEXT PRIMARY KEY, label TEXT, angles TEXT);
CREATE TABLE IF NOT EXISTS follows(id INTEGER PRIMARY KEY, name TEXT, terms TEXT, created REAL);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE IF NOT EXISTS notifications(id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT, title TEXT, body TEXT,
  url TEXT, created REAL);
CREATE TABLE IF NOT EXISTS notified(ref TEXT PRIMARY KEY, at REAL);
CREATE TABLE IF NOT EXISTS alerts(at REAL, tokens TEXT, title TEXT);
CREATE TABLE IF NOT EXISTS alert_checks(aid TEXT PRIMARY KEY, ok INTEGER, reason TEXT, at REAL);
""")
for table, col in (("alerts", "title TEXT"),
                   ("articles", "importance INTEGER"), ("articles", "home_rank REAL DEFAULT 0"),
                   ("articles", "title_en TEXT"), ("articles", "summary_en TEXT"),
                   ("labels", "label_en TEXT"), ("labels", "angles_en TEXT"),
                   ("labels", "summary TEXT"), ("labels", "summary_en TEXT"),
                   # Reader: articles picked for the swipeable card reader (separate from Saved)
                   ("articles", "queued INTEGER DEFAULT 0"), ("articles", "queued_at REAL"),
                   # story memory: which articles a label was written for, so it survives new coverage
                   ("labels", "ids TEXT"), ("labels", "created REAL"), ("labels", "updated REAL"),
                   ("labels", "conflicts TEXT"), ("labels", "conflicts_en TEXT"),
                   ("labels", "update_text TEXT"), ("labels", "update_en TEXT"), ("labels", "update_at REAL")):
    try:
        db.execute(f"ALTER TABLE {table} ADD COLUMN {col}")
    except sqlite3.OperationalError:
        pass  # column already exists

# Bump when the summary prompt changes, so stored summaries are rewritten on the next labeling pass.
SUMMARY_VERSION = "2"
if (db.execute("SELECT v FROM meta WHERE k='summary_version'").fetchone() or [None])[0] != SUMMARY_VERSION:
    db.execute("UPDATE labels SET summary=NULL, summary_en=NULL")
    db.execute("INSERT OR REPLACE INTO meta VALUES('summary_version', ?)", (SUMMARY_VERSION,))
    db.commit()


def q(sql, args=(), one=False):
    with db_lock:
        cur = db.execute(sql, args)
        rows = cur.fetchall()
        db.commit()
    return (rows[0] if rows else None) if one else rows


status = {"last_fetch": None, "fetching": False, "errors": {}, "llm_pending": 0, "llm_stage": "",
          "llm_busy": False, "llm_error": None, "version": 0}

# ---------------------------------------------------------------- fetching

NS = {"dc": "http://purl.org/dc/elements/1.1/", "media": "http://search.yahoo.com/mrss/"}


def clean_text(s):
    if not s:
        return ""
    s = re.sub(r"<[^>]+>", " ", s)
    return re.sub(r"\s+", " ", html.unescape(s)).strip()


def canonical(url):
    p = urlparse(url.strip())
    return urlunparse((p.scheme, p.netloc.lower(), p.path.rstrip("/"), "", "", ""))


def parse_date(s):
    s = (s or "").strip()
    try:
        return email.utils.parsedate_to_datetime(s).timestamp()
    except Exception:
        pass
    try:  # ISO 8601, used by Atom feeds
        from datetime import datetime
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return time.time()


ATOM = "{http://www.w3.org/2005/Atom}"


def atom_items(root):
    """Turn Atom <entry> elements into the same shape as RSS <item> fields."""
    out = []
    for e in root.iter(ATOM + "entry"):
        link = ""
        for l in e.findall(ATOM + "link"):
            if l.get("rel", "alternate") == "alternate":
                link = l.get("href", "")
                break
        out.append({"link": link, "title": e.findtext(ATOM + "title"),
                    "description": e.findtext(ATOM + "summary") or e.findtext(ATOM + "content"),
                    "author": e.findtext(f"{ATOM}author/{ATOM}name"), "image": "",
                    "date": e.findtext(ATOM + "published") or e.findtext(ATOM + "updated")})
    return out


def rss_items(root):
    out = []
    for it in root.iter("item"):
        media = it.find("media:content", NS)
        out.append({"link": it.findtext("link"), "title": it.findtext("title"),
                    "description": it.findtext("description"),
                    "author": it.findtext("dc:creator", namespaces=NS),
                    "image": media.get("url") if media is not None else "",
                    "date": it.findtext("pubDate")})
    return out


REGION_OF = {src: reg for reg, srcs in CONFIG["regions"].items() for src in srcs}
SPORTS = {"f1", "pl", "sport"}          # the Sports tab's sub-tabs
NO_ALERTS = {"pursuits"} | SPORTS       # tabs that never show "breaking" or send notifications
# a tab can drop stories that belong to another tab (Other sports leaves out F1 and the Premier League)
EXCLUDE = {r: re.compile(rx, re.I) for r, rx in CONFIG.get("region_exclude", {}).items()}


def excluded(a, region):
    rx = EXCLUDE.get(region)
    return bool(rx and (rx.search(a["title"]) or rx.search(a.get("summary") or "")))


def window_hours(region=None):
    """How far back a tab looks. Newsletter-heavy tabs (AI) look back further. No region = the longest."""
    extra = CONFIG.get("region_window_hours", {})
    if region is None:
        return max([CONFIG["window_hours"], *extra.values()])
    return extra.get(region, CONFIG["window_hours"])


def fetch_feed(source, section, url):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=20) as r:
        root = ET.fromstring(r.read())
    out = []
    items = atom_items(root) if root.tag == ATOM + "feed" else rss_items(root)
    for pos, it in enumerate(items):
        link = (it["link"] or "").strip()
        title = clean_text(it["title"])
        if not link or not title:
            continue
        out.append({
            "id": hashlib.sha1(canonical(link).encode()).hexdigest()[:16],
            "source": source, "section": section, "title": title,
            "summary": clean_text(it["description"])[:600],
            "url": link, "author": clean_text(it["author"]), "image": it["image"],
            "published": parse_date(it["date"]),
            # homepage feeds are ordered by editors: top slot = 1.0, last slot near 0
            "home_rank": (1 - pos / len(items)) if section == "Home" else 0.0,
        })
    return out


def refresh():
    if status["fetching"]:
        return
    status["fetching"] = True
    try:
        jobs = [(s, sec, u) for s, secs in CONFIG["sources"].items() for sec, u in secs.items()]
        now = time.time()
        with ThreadPoolExecutor(8) as ex:
            futs = {ex.submit(fetch_feed, *j): j for j in jobs}
            for f, (s, sec, u) in futs.items():
                key = f"{s} {sec}"
                try:
                    items = f.result()
                    status["errors"].pop(key, None)
                except Exception as e:
                    status["errors"][key] = str(e)[:200]
                    continue
                if sec == "Home":  # stories that dropped off the homepage lose their placement
                    q("UPDATE articles SET home_rank=0 WHERE source=?", (s,))
                for a in items:
                    q("""INSERT INTO articles(id,source,section,title,summary,url,author,image,published,fetched,home_rank)
                         VALUES(?,?,?,?,?,?,?,?,?,?,?)
                         ON CONFLICT(id) DO UPDATE SET title=excluded.title, summary=excluded.summary,
                           home_rank=MAX(home_rank, excluded.home_rank)""",
                      (a["id"], a["source"], a["section"], a["title"], a["summary"], a["url"],
                       a["author"], a["image"], a["published"], now, a["home_rank"]))
        q("DELETE FROM articles WHERE saved=0 AND COALESCE(queued,0)=0 AND published < ?",
          (now - CONFIG["keep_days"] * 86400,))
        status["last_fetch"] = now
        status["version"] += 1
    finally:
        status["fetching"] = False
    if CONFIG["ollama"]["enabled"]:
        threading.Thread(target=llm_pass, daemon=True).start()

# ---------------------------------------------------------------- text similarity

STOP = set("""a about above after again against all also am amid among an and any are as at be because been
before being below between both but by can could did do does doing down during each even few for from further
get gets got had has have having he her here hers him his how i if in into is it its itself just last like make
makes many may me might more most much my new news no nor not now of off on once one only or other our out over
own same says said say she should so some still such take takes than that the their them then there these they
this those through to too two under until up us very was way we week were what when where which while who whom
why will with would year years you your back first next could amid against live updates update latest opinion
review analysis day days time times what's here's report reports set big top deal look looks""".split())
STOP |= set("""och att det som en på är av för med till den har de inte om ett han men var jag sig från vi så kan
man när år säger sade nya nytt ny efter under mot hon kommer ska skulle får fick blir blev bli eller också nu där
alla även sina sin sitt deras hans hennes vad hur varför vilket vilka vill mer många två första enligt dag igår idag
inför efter över utan mellan ingen inget något några bara redan än efter då denna detta dessa sedan just hade haft
varit vara finns kunna skriver uppgifter senaste direkt""".split())


def stem(w):
    if len(w) > 5 and w.endswith("ies"):
        return w[:-3] + "y"
    if len(w) > 4 and w.endswith("s") and not w.endswith(("ss", "us", "is")):
        return w[:-1]
    return w


def tokens(text):
    text = text.lower().replace("’", "'").replace("‘", "'")
    text = re.sub(r"'s\b", "", text)
    return [stem(w) for w in re.findall(r"[^\W_][\w\-]+", text)
            if w not in STOP and len(w) > 2 and not w.isdigit()]


def vectorize(arts):
    """Return L2-normalised TF-IDF vectors (dicts). Headline words count double."""
    tfs = []
    for a in arts:
        c = Counter(tokens(a["title"]) * 2 + tokens(a["summary"]))
        tfs.append(c)
    n = len(arts)
    df = Counter(t for c in tfs for t in c)
    vecs = []
    for c in tfs:
        v = {t: (1 + math.log(f)) * math.log((n + 1) / (df[t] + 0.5)) for t, f in c.items()}
        norm = math.sqrt(sum(x * x for x in v.values())) or 1
        vecs.append({t: x / norm for t, x in v.items()})
    return vecs, df


def pair_sims(arts, vecs, df):
    n = len(arts)
    inv = defaultdict(list)
    for i, v in enumerate(vecs):
        for t, w in v.items():
            if df[t] <= max(3, n * 0.15):  # skip near-ubiquitous terms
                inv[t].append((i, w))
    sims = defaultdict(float)
    for postings in inv.values():
        for x in range(len(postings)):
            i, wi = postings[x]
            for y in range(x + 1, len(postings)):
                j, wj = postings[y]
                sims[(i, j) if i < j else (j, i)] += wi * wj
    gap = MAX_GAP_H * 3600
    return {k: s for k, s in sims.items()
            if s >= BORDER_T and abs(arts[k[0]]["published"] - arts[k[1]]["published"]) <= gap}

# ---------------------------------------------------------------- clustering


def pair_key(a, b):
    return (a, b) if a < b else (b, a)


def load_window(hours):
    rows = q("SELECT * FROM articles WHERE published >= ? OR saved=1 ORDER BY published DESC",
             (time.time() - hours * 3600,))
    return [dict(r) for r in rows if r["source"] in CONFIG["sources"]]


def cluster(arts):
    vecs, df = vectorize(arts)
    sims = pair_sims(arts, vecs, df)
    checks = {(r["a"], r["b"]): r["same"] for r in q("SELECT * FROM pair_checks")}
    pending = []

    edges = []
    for (i, j), s in sims.items():
        if s >= LINK_T:
            edges.append((s, i, j))
            continue
        if arts[i]["source"] == arts[j]["source"]:
            continue
        verdict = checks.get(pair_key(arts[i]["id"], arts[j]["id"]))
        if verdict is None:
            pending.append((s, arts[i]["id"], arts[j]["id"]))
        elif verdict:
            sims[(i, j)] = LINK_T
            edges.append((LINK_T, i, j))
    edges.sort(reverse=True)

    parent = list(range(len(arts)))
    members = {i: [i] for i in range(len(arts))}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for s, i, j in edges:
        ri, rj = find(i), find(j)
        if ri == rj or len(members[ri]) + len(members[rj]) > MAX_CLUSTER:
            continue
        # average-link guard so one bridging article can't chain two different stories together
        tot = sum(sims.get(pair_key(a, b), 0) for a in members[ri] for b in members[rj])
        if tot / (len(members[ri]) * len(members[rj])) < LINK_T * 0.45:
            continue
        parent[rj] = ri
        members[ri] += members.pop(rj)

    groups = []
    for idxs in members.values():
        items = sorted((arts[i] for i in idxs), key=lambda a: -a["published"])
        centroid = Counter()
        for i in idxs:
            centroid.update(vecs[i])
        groups.append({
            "items": items,
            "terms": [t for t, _ in centroid.most_common(8)],
            "tokenset": set(t for i in idxs for t in vecs[i]),
        })
    pending.sort(reverse=True)
    return groups, pending


def group_key(items):
    return hashlib.sha1(",".join(sorted(a["id"] for a in items)).encode()).hexdigest()[:16]


def label_index():
    """All stored labels, by key and by the articles they were written for."""
    rows = [dict(r) for r in q("SELECT * FROM labels")]
    by_art = defaultdict(list)
    for r in rows:
        r["idset"] = set(json.loads(r["ids"])) if r["ids"] else set()
        for i in r["idset"]:
            by_art[i].append(r)
    return {r["key"]: r for r in rows}, by_art


def find_label(items, idx):
    """The label for a story: an exact match on its articles, or else a stored label whose story is mostly still
    here (the same story after new coverage arrived). A fragment that shares one article with a bigger story does
    not inherit its label. Returns (row or None, exact?)."""
    exact, by_art = idx
    row = exact.get(group_key(items))
    if row:
        return row, True
    ids = {a["id"] for a in items}
    counts, rows = Counter(), {}
    for i in ids:
        for r in by_art.get(i, ()):
            counts[r["key"]] += 1
            rows[r["key"]] = r
    for k, n in counts.most_common():
        if n >= math.ceil(0.5 * len(rows[k]["idset"])) and n >= math.ceil(0.34 * len(ids)):
            return rows[k], False
    return None, False


SOFT = re.compile(r"\b(opinion|roundup|market talk|firstft|photos|what to know|newsletter|quiz|"
                  r"crossword|letters|recipe|review|podcast|briefing|the morning)\b", re.I)


def importance(a):
    """1-5. The local LLM's rating if we have it, else a rough guess."""
    if a.get("importance"):
        return a["importance"]
    if REGION_OF.get(a["source"]) in NO_ALERTS:
        return 3
    if a["section"] == "Opinion" or SOFT.search(a["title"]):
        return 1.5
    return 3


def is_breaking(g):
    if REGION_OF.get(g["items"][0]["source"]) in NO_ALERTS:
        return False   # fun reads and sport are never "breaking"
    age_h = (time.time() - g["items"][0]["published"]) / 3600
    return age_h < 3 and max(importance(a) for a in g["items"]) >= 4


def score(g):
    """Rank by how important the story is, not by which paper ran it.
    Importance dominates, homepage placement and freshness adjust it,
    and coverage by several papers is only a small nudge."""
    items = g["items"]
    imp = max(importance(a) for a in items)
    home = max(a.get("home_rank") or 0 for a in items)
    srcs = len({a["source"] for a in items})
    age_h = max(0, (time.time() - items[0]["published"]) / 3600)
    s = imp * 2 + home * 1.5 + (srcs - 1) * 0.5 + min(len(items), 6) * 0.1 - age_h / 8
    if is_breaking(g):
        s += 1.5
    return s


def follow_matches(f_terms, tokenset):
    if not f_terms:
        return False
    hits = sum(1 for t in f_terms if t in tokenset)
    return hits >= max(1, math.ceil(len(f_terms) * 0.5))

# ---------------------------------------------------------------- local LLM (Ollama)


def ollama_json(prompt, schema):
    cfg = CONFIG["ollama"]
    body = json.dumps({"model": cfg["model"], "stream": False, "think": False, "format": schema,
                       "options": {"temperature": 0},
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    req = urllib.request.Request(cfg["url"] + "/api/chat", data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(json.loads(r.read())["message"]["content"])


def fmt(a):
    return f"[{a['source']}] {a['title']} — {a['summary']}"


def window_by_region():
    arts = load_window(window_hours())
    regions = defaultdict(list)
    for a in arts:
        reg = REGION_OF.get(a["source"], "world")
        if (a["published"] >= time.time() - window_hours(reg) * 3600 or a["saved"]) and not excluded(a, reg):
            regions[reg].append(a)
    return arts, regions


def cluster_all_regions():
    groups, pending = [], []
    for region_arts in window_by_region()[1].values():
        g, p = cluster(region_arts)
        groups += g
        pending += p
    pending.sort(reverse=True)
    return groups, pending


EDITOR = {"world": "the front-page editor of a serious international newspaper",
          "ai": ("the editor of a respected newsletter on artificial intelligence and semiconductors, writing for "
                 "readers who follow the AI industry closely: new models and research, chips and datacenters, "
                 "company strategy, funding and policy"),
          "sweden": "the front-page editor of a serious Swedish national newspaper, writing for readers in Sweden",
          "pursuits": ("the editor of a weekend culture and lifestyle section, like Bloomberg Pursuits or FT Weekend, "
                       "choosing the most enjoyable reads: films, TV, books, music, art, food, travel, style, "
                       "cars and homes"),
          "f1": "the Formula 1 correspondent of a major sports desk, writing for fans who follow every race weekend",
          "pl": "the Premier League editor of a major sports desk, writing for fans who follow English top-flight football",
          "sport": ("the sports editor of a major international newspaper, covering every sport except Formula 1 "
                    "and the Premier League")}


def llm_pass():
    if status["llm_busy"]:
        return
    status["llm_busy"] = True
    status["llm_error"] = None
    try:
        # 0) rate how important each new article is (outlet name withheld, so no source bias)
        unrated = [dict(r) for r in q("SELECT * FROM articles WHERE importance IS NULL AND published >= ? "
                                      "ORDER BY published DESC", (time.time() - window_hours() * 3600,))
                   if r["source"] in CONFIG["sources"]]
        # batch within a region so each batch gets the right editorial perspective
        unrated.sort(key=lambda a: REGION_OF.get(a["source"], "world"))
        status["llm_stage"] = "Rating importance"
        status["llm_pending"] = len(unrated)
        for k in range(0, len(unrated), 12):
            batch = unrated[k:k + 12]
            region = REGION_OF.get(batch[0]["source"], "world")
            batch = [a for a in batch if REGION_OF.get(a["source"], "world") == region]
            schema = {"type": "object", "required": ["scores"], "properties": {"scores": {
                "type": "array", "items": {"type": "integer", "minimum": 1, "maximum": 5}}}}
            prompt = (f"You are {EDITOR.get(region, EDITOR['world'])}. Rate how important "
                      "each item below is for readers today, on this scale:\n"
                      "5 = major breaking news of wide significance (war, major attack or disaster, election result, "
                      "central bank decision, market crash, landmark ruling, head of state/government news)\n"
                      "4 = important hard news about a significant new development\n"
                      "3 = solid news of moderate interest\n"
                      "2 = minor or niche news (routine company or market items, small local stories)\n"
                      + ("1 = filler: product deals, how-to guides, gadget reviews, items only loosely about AI\n"
                         "In-depth original analysis and research write-ups from respected newsletters count as news: "
                         "rate them by how significant their subject is.\n\n" if region == "ai" else
                         "1 = filler: listings, routine roundups, shopping lists, puzzles, recipes without a story\n"
                         "This is a section of fun, absorbing reads, not hard news. Rate by how interesting and enjoyable "
                         "each piece is: big film/TV/book releases, standout reviews, profiles, great travel and food "
                         "writing, and anything people will be talking about rate high.\n\n" if region == "pursuits" else
                         "1 = filler: betting tips, fantasy picks, quizzes, live-blog shells, ticket and TV listings\n"
                         "This is a sports section. Judge importance within sport: results of big races and matches, "
                         "title deciders, major transfers and signings, manager or team-principal changes, injuries "
                         "to star players and rule changes rate high; routine previews and quotes rate low.\n\n"
                         if region in SPORTS else
                         "1 = not news: opinion, columns, features, lifestyle, explainers, roundups, newsletters, photo galleries\n\n")
                      + "\n".join(f"{n + 1}. [{a['section']}] {a['title']} — {a['summary']}" for n, a in enumerate(batch))
                      + f"\n\nReturn JSON {{\"scores\": [...]}} with exactly {len(batch)} integers, in the same order.")
            try:
                scores = ollama_json(prompt, schema)["scores"]
            except Exception as e:
                status["llm_error"] = f"importance: {e}"
                break
            if len(scores) == len(batch):
                for a, sc in zip(batch, scores):
                    q("UPDATE articles SET importance=? WHERE id=?", (max(1, min(5, int(sc))), a["id"]))
            status["llm_pending"] -= len(batch)
            status["version"] += 1

        # 0b) translate Swedish headlines and summaries into English
        sv = set(CONFIG["regions"].get("sweden", []))
        untranslated = [dict(r) for r in q("SELECT * FROM articles WHERE title_en IS NULL AND published >= ? "
                                           "ORDER BY published DESC", (time.time() - window_hours() * 3600,))
                        if r["source"] in sv]
        status["llm_stage"] = "Translating Swedish news"
        status["llm_pending"] = len(untranslated)
        for k in range(0, len(untranslated), 8):
            batch = untranslated[k:k + 8]
            schema = {"type": "object", "required": ["items"], "properties": {"items": {"type": "array", "items": {
                "type": "object", "required": ["title", "summary"],
                "properties": {"title": {"type": "string"}, "summary": {"type": "string"}}}}}}
            prompt = ("Translate these Swedish news headlines and summaries into natural, idiomatic English, as an "
                      "English-language newspaper would write them. Keep names of people, parties and places; add a "
                      "short clarification only where an English reader would be lost (e.g. \"Centre Party\" for "
                      "Centerpartiet). If a summary is empty, return an empty string.\n\n"
                      + "\n\n".join(f"{n + 1}.\nTitle: {a['title']}\nSummary: {a['summary']}" for n, a in enumerate(batch))
                      + f"\n\nReturn JSON {{\"items\": [{{\"title\": ..., \"summary\": ...}}, ...]}} with exactly "
                      f"{len(batch)} items in the same order.")
            try:
                items = ollama_json(prompt, schema)["items"]
            except Exception as e:
                status["llm_error"] = f"translation: {e}"
                break
            if len(items) == len(batch):
                for a, t in zip(batch, items):
                    q("UPDATE articles SET title_en=?, summary_en=? WHERE id=?",
                      (t["title"].strip()[:300], t["summary"].strip()[:800], a["id"]))
            status["llm_pending"] -= len(batch)
            status["version"] += 1

        # 1) settle borderline cross-source pairs: same story or not?
        status["llm_stage"] = "Matching stories"
        arts = load_window(window_hours())
        by_id = {a["id"]: a for a in arts}
        _, pending = cluster_all_regions()
        pending = pending[: CONFIG["ollama"]["max_pair_checks_per_refresh"]]
        status["llm_pending"] = len(pending)
        schema = {"type": "object", "properties": {"same": {"type": "boolean"}}, "required": ["same"]}
        for _, a, b in pending:
            prompt = ("Two newspaper items are below. Answer true if a reader would want them grouped together "
                      "as coverage of the same news story: the same underlying event or development (a ruling, "
                      "announcement, data release, deal, attack, storm, etc.), even if the headlines stress different "
                      "angles, one is analysis or explainer, or the wording differs. Answer false if they only share a "
                      "broad theme (e.g. both about AI, stocks, or tariffs) but are about different developments, or if "
                      "either is a generic roundup.\n\n"
                      f"A: {fmt(by_id[a])}\nB: {fmt(by_id[b])}\n\nReply as JSON: {{\"same\": true}} or {{\"same\": false}}")
            try:
                same = bool(ollama_json(prompt, schema)["same"])
            except Exception as e:
                status["llm_error"] = f"pair check: {e}"
                break
            x, y = pair_key(a, b)
            q("INSERT OR REPLACE INTO pair_checks VALUES(?,?,?)", (x, y, int(same)))
            status["llm_pending"] -= 1
        status["version"] += 1

        status["llm_stage"] = "Summarizing stories"
        label_pass()
        status["llm_stage"] = "Checking notifications"
        check_notifications()
    except Exception:
        status["llm_error"] = traceback.format_exc(limit=1)
    finally:
        status["llm_busy"] = False
        status["llm_pending"] = 0
        status["version"] += 1


SINGLE_PER_PASS = 25  # cap on single-paper stories summarized per refresh, so shared stories stay fast


def label_prompt(g, prev):
    items = g["items"][:MAX_CLUSTER]
    srcs = sorted({a["source"] for a in g["items"]})
    multi = len(srcs) > 1
    swedish = REGION_OF.get(items[0]["source"]) == "sweden"
    new_ids = {a["id"] for a in items} - prev["idset"] if prev else set()
    S = {"type": "string"}
    angle_schema = {"type": "object", "required": srcs, "properties": {x: S for x in srcs}}
    list_schema = {"type": "array", "items": S, "maxItems": 3}
    props = {"label": S, "summary": S}
    if multi:
        props.update(angles=angle_schema, conflicts=list_schema)
    if prev:
        props["update"] = S
    if swedish:
        props.update({k + "_en": v for k, v in list(props.items())})
    schema = {"type": "object", "required": list(props), "properties": props}

    lines = "\n".join(("(NEW) " if a["id"] in new_ids else "") + fmt(a) for a in items)
    prompt = (("These items from different newspapers cover one news story." if multi else
               "These items from one newspaper cover one news story.") + "\n\n" + lines + "\n\n")
    if prev and prev.get("summary"):
        prompt += ("An earlier summary of this story, written before the items marked (NEW) appeared:\n"
                   + prev["summary"] + "\n\n")
    prompt += ("Return JSON with:\n"
               "- \"label\": a neutral name for the story, 3 to 7 words, no outlet names\n")
    if multi:
        prompt += ("- \"summary\": a detailed, neutral summary of the story combining what all the outlets report, "
                   "5 to 7 sentences and about 110 to 160 words. Cover what happened, who is involved, the key "
                   "specifics (figures, places, dates, quotes or positions where given), the background, and what "
                   "happens next or why it matters. Include details that only one outlet reports. Use only facts "
                   "stated in the items; do not add outside knowledge. No outlet names.\n"
                   f"- \"angles\": for each outlet ({', '.join(srcs)}), one sentence of at most 18 words on "
                   "what its coverage emphasizes compared with the others.\n"
                   "- \"conflicts\": a list of at most 3 genuine factual disagreements between outlets: different "
                   "figures, dates, or accounts of what happened. Each is one sentence naming the outlets, e.g. "
                   "\"WSJ puts the cost at $2bn; FT says $3bn.\" A detail that one outlet simply leaves out, or a "
                   "difference in emphasis, is NOT a disagreement. Most stories have none: return an empty list "
                   "unless the items clearly contradict each other.\n")
    else:
        prompt += ("- \"summary\": a neutral summary combining what the items report, 3 to 5 sentences and about "
                   "60 to 100 words: what happened, who is involved, the key specifics, and why it matters. Use only "
                   "facts stated in the items; do not add outside knowledge.\n")
    if prev:
        prompt += ("- \"update\": 1 or 2 sentences, at most 40 words, on what the items marked (NEW) add to the "
                   "earlier summary: new developments, figures or reactions. If they add nothing new, return an "
                   "empty string.\n")
    prompt += "Use only the headlines and summaries above. Write in the same language as the items."
    if swedish:
        prompt += ("\n- Also return each field again with \"_en\" added to its name (" +
                   ", ".join(k for k in props if k.endswith("_en")) + "), translated into English.")
    return prompt, schema


def label_pass():
    """Write a label and summary for every story that needs one: shared stories first, then single-paper
    stories with several articles. A story that gained articles keeps its old text until the new one is ready,
    and gets a short note on what the new coverage adds."""
    groups, _ = cluster_all_regions()
    idx = label_index()
    jobs = []
    for g in groups:
        items = g["items"]
        multi = len({a["source"] for a in items}) > 1
        if not multi and len(items) < 2:
            continue
        key, ids = group_key(items), {a["id"] for a in items}
        swedish = REGION_OF.get(items[0]["source"]) == "sweden"
        lab, exact = find_label(items, idx)
        if lab and exact and not lab["ids"]:  # label from before story memory existed: remember its articles
            q("UPDATE labels SET ids=?, updated=COALESCE(updated, ?) WHERE key=?",
              (json.dumps(sorted(ids)), time.time(), key))
            lab["ids"], lab["idset"] = "x", ids
        complete = bool(lab and lab["summary"] and (lab["conflicts"] is not None or not multi)
                        and (not swedish or (lab["label_en"] and lab["summary_en"])))
        if lab and exact and complete:
            continue
        prev = lab if (lab and not exact and lab["idset"]) else None
        if prev and complete and not (ids - prev["idset"]):
            # articles only dropped out of the window: same story, nothing new to say
            try:
                q("UPDATE labels SET key=?, ids=? WHERE key=?", (key, json.dumps(sorted(ids)), prev["key"]))
            except sqlite3.IntegrityError:
                pass
            continue
        jobs.append((0 if multi else 1, -score(g), g, prev))
    jobs.sort(key=lambda j: j[:2])
    singles = [j for j in jobs if j[0] == 1][:SINGLE_PER_PASS]
    jobs = [j for j in jobs if j[0] == 0] + singles
    status["llm_pending"] = len(jobs)
    for _, _, g, prev in jobs:
        items = g["items"]
        prompt, schema = label_prompt(g, prev)
        try:
            r = ollama_json(prompt, schema)
        except Exception as e:
            status["llm_error"] = f"labeling: {e}"
            return
        now = time.time()
        upd, upd_en, upd_at = (prev or {}).get("update_text"), (prev or {}).get("update_en"), (prev or {}).get("update_at")
        if prev and (r.get("update") or "").strip():
            upd, upd_en, upd_at = r["update"].strip()[:400], (r.get("update_en") or "").strip()[:400] or None, now
        conflicts = r.get("conflicts") if "conflicts" in r else None
        conflicts_en = r.get("conflicts_en") if "conflicts_en" in r else None
        q("INSERT OR REPLACE INTO labels(key,ids,label,angles,label_en,angles_en,summary,summary_en,conflicts,"
          "conflicts_en,update_text,update_en,update_at,created,updated) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
          (group_key(items), json.dumps(sorted(a["id"] for a in items)),
           r.get("label", "")[:120], json.dumps(r.get("angles", {})),
           (r.get("label_en") or "")[:120] or None, json.dumps(r["angles_en"]) if r.get("angles_en") else None,
           (r.get("summary") or "")[:2000] or None, (r.get("summary_en") or "")[:2000] or None,
           json.dumps([c for c in conflicts if c.strip()][:3]) if conflicts is not None else None,
           json.dumps([c for c in conflicts_en if c.strip()][:3]) if conflicts_en is not None else None,
           upd, upd_en, upd_at, (prev or {}).get("created") or now, now))
        if prev and prev["key"] != group_key(items):
            q("DELETE FROM labels WHERE key=?", (prev["key"],))
        status["llm_pending"] -= 1
        status["version"] += 1
    # forget labels for stories that have aged out, and old-style labels no current story uses
    q("DELETE FROM labels WHERE COALESCE(updated, 0) < ? AND ids IS NOT NULL",
      (time.time() - CONFIG["keep_days"] * 86400,))
    q("DELETE FROM labels WHERE ids IS NULL")

# ---------------------------------------------------------------- notifications


def notify_cfg():
    return {"breaking": True, "follows": True, "max_per_day": 8, "min_gap_minutes": 45, "fresh_hours": 2,
            **CONFIG.get("notifications", {})}


# Opinion, debate and analysis never trigger an alert, however highly they're rated.
NOT_NEWS = re.compile(r"\b(opinion|guest essay|editorial|column|letters?|debatt?|debate|ledare|kolumn|krönika|"
                      r"analys|analysis|review|recension|podcast|newsletter|briefing|the morning|explainer)\b", re.I)


def alert_time(g):
    """When a story became worth a notification: the moment a second paper ran a top-importance (5)
    news article on it. A single outlet's rating isn't enough; the local model gives out a lot of 5s.
    None if the story never got there (and always for Pursuits)."""
    first_by_source = {}
    for a in sorted(g["items"], key=lambda a: a["published"]):
        if REGION_OF.get(a["source"]) in NO_ALERTS or importance(a) < 5:
            continue
        if NOT_NEWS.search(a["title"]) or NOT_NEWS.search(a.get("section") or ""):
            continue
        first_by_source.setdefault(a["source"], a["published"])
    times = sorted(first_by_source.values())
    return times[1] if len(times) >= 2 else None


def same_story(a, b):
    """Two stories' token sets overlap enough to be the same event (a story can regroup as it grows)."""
    return bool(a and b) and len(a & b) / min(len(a), len(b)) >= 0.4


def pick_alerts(cands, sent, now, cfg):
    """Choose which breaking stories to notify about now.
    cands: [(alert_time, score, tokenset, payload)]; sent: [(time, tokenset)] of earlier alerts.
    None within min_gap_minutes of the last, at most max_per_day a day, never the same story twice within
    18 h, and only while the story is fresh. Returns the eligible payloads, best first; send at most one."""
    recent = [(t, toks) for t, toks in sent if now - t < 86400]
    if len(recent) >= cfg["max_per_day"]:
        return []
    if recent and now - max(t for t, _ in recent) < cfg["min_gap_minutes"] * 60:
        return []
    fresh = [c for c in cands if 0 <= now - c[0] < cfg["fresh_hours"] * 3600
             and not any(now - t < 18 * 3600 and same_story(c[2], toks) for t, toks in sent)]
    return [c[3] for c in sorted(fresh, key=lambda c: -c[1])]


ALERT_SCHEMA = {"type": "object", "properties": {"alert": {"type": "boolean"}, "reason": {"type": "string"}},
                "required": ["alert", "reason"]}


def alert_judgement(headline, sources, summary, recent):
    """Ask the local model whether a story deserves a push notification. Returns (ok, reason).
    If the model is unavailable, the rule-based filter alone decides (ok)."""
    sent = "\n".join(f"- {t}" for t in recent) or "(none yet)"
    prompt = (
        "You are the editor deciding push notifications for a news app, like the breaking-news alerts the BBC, "
        "NYT or Reuters send to phones. The reader wants only a handful a day.\n\n"
        "Say YES only for a major, genuinely new development of wide significance: a war or major attack, a "
        "disaster, a head of government falling or a government formed, a major election result, a landmark "
        "court ruling or law, a central bank decision that surprises, a death of a world figure, a market crash, "
        "a big break in an ongoing story (e.g. a budget is agreed, a ceasefire is signed).\n"
        "Say NO for: reactions, comments and quotes from politicians or experts about a story, analysis, "
        "features, previews of things that haven't happened yet, routine politics, negotiations that are only "
        "ongoing, niche or local stories, and anything that is the same event as an alert already sent "
        "(even in another language or with a new detail).\n\n"
        f"Alerts already sent in the last two days:\n{sent}\n\n"
        f"Story: {headline}\nCovered by: {', '.join(sources)}\nSummary: {summary[:900]}\n\n"
        'Answer as JSON: {"alert": true or false, "reason": "a few words"}')
    try:
        r = ollama_json(prompt, ALERT_SCHEMA)
        return bool(r.get("alert")), str(r.get("reason", ""))[:200]
    except Exception as e:
        return True, f"model unavailable ({e.__class__.__name__}); rule only"


def story_text(g, idx):
    """English headline and summary for a story (Swedish stories use their translations)."""
    lab, _ = find_label(g["items"], idx)
    a = g["items"][0]
    sv = REGION_OF.get(a["source"]) == "sweden"
    head = ((lab and (lab["label_en"] if sv else lab["label"])) or (sv and a.get("title_en")) or a["title"])
    summ = ((lab and (lab["summary_en"] if sv else lab["summary"])) or (sv and a.get("summary_en"))
            or a.get("summary") or "")
    return head, summ


def check_notifications():
    """Queue a notification for new breaking stories and for new coverage of followed stories.
    The Mac app polls /api/notifications and shows them. The very first run only records what exists."""
    cfg = notify_cfg()
    first = q("SELECT v FROM meta WHERE k='notify_init'", one=True) is None
    seen = {r["ref"] for r in q("SELECT ref FROM notified")}
    groups, _ = cluster_all_regions()
    idx = label_index()
    follows = [dict(r) for r in q("SELECT * FROM follows")]
    out, marks = [], []

    def headline(g):
        lab, _ = find_label(g["items"], idx)
        a = g["items"][0]
        sv = REGION_OF.get(a["source"]) == "sweden"
        return ((lab and (lab["label_en"] if sv else lab["label"])) or (sv and a.get("title_en")) or a["title"]), a

    now = time.time()
    cands = []
    for g in groups:
        ids = [a["id"] for a in g["items"]]
        t = alert_time(g)
        if t is not None:
            cands.append((t, score(g), g["tokenset"], g))
        for f in follows:
            if not follow_matches(json.loads(f["terms"]), g["tokenset"]):
                continue
            refs = [f"f:{f['id']}:{i}" for i in ids]
            new = [r for r in refs if r not in seen]
            # only articles fetched after the follow was created count as new coverage
            fresh = [a for a, r in zip(g["items"], refs) if r in new and (a["fetched"] or 0) > f["created"]]
            if fresh:
                title, a = headline(g)
                n = len(fresh)
                out.append(("follow", f"Following: {f['name']}",
                            f"{n} new article{'s' if n > 1 else ''}: {title}", fresh[0]["url"]))
            marks += refs
    rows = q("SELECT at, tokens, title FROM alerts")
    sent = [(r["at"], set(json.loads(r["tokens"]))) for r in rows]
    recent_titles = [r["title"] for r in rows if r["title"]]  # the last 2 days
    if first:  # the very first run: treat what's already breaking as sent
        picked = []
        for t, _, toks, _ in cands:
            if now - t < cfg["fresh_hours"] * 3600:
                q("INSERT INTO alerts(at, tokens) VALUES(?,?)", (now, json.dumps(sorted(toks))))
    else:
        # the rule shortlists; the local model makes the final call, once per story (by its earliest article)
        picked = []
        for g in pick_alerts(cands, sent, now, cfg):
            aid = min(g["items"], key=lambda a: a["published"])["id"]
            done = q("SELECT ok FROM alert_checks WHERE aid=?", (aid,), one=True)
            if done is not None and not done["ok"]:
                continue
            head, summ = story_text(g, idx)
            ok, why = alert_judgement(head, sorted({x["source"] for x in g["items"]}), summ, recent_titles)
            q("INSERT OR REPLACE INTO alert_checks VALUES(?,?,?,?)", (aid, int(ok), why, now))
            if ok:
                picked = [g]
                break
    for g in picked:
        title, a = headline(g)
        q("INSERT INTO alerts(at, tokens, title) VALUES(?,?,?)", (now, json.dumps(sorted(g["tokenset"])), story_text(g, idx)[0]))
        out.append(("breaking", "Breaking", f"{title} · {', '.join(sorted({x['source'] for x in g['items']}))}",
                    a["url"]))
    for ref in set(marks) - seen:
        q("INSERT OR IGNORE INTO notified VALUES(?,?)", (ref, now))
    if first:
        q("INSERT OR REPLACE INTO meta VALUES('notify_init', '1')")
        return
    for kind, title, body, url in out:
        if cfg.get("breaking" if kind == "breaking" else "follows"):
            q("INSERT INTO notifications(kind,title,body,url,created) VALUES(?,?,?,?,?)", (kind, title, body, url, now))
    q("DELETE FROM notified WHERE at < ?", (now - CONFIG["keep_days"] * 86400,))
    q("DELETE FROM notifications WHERE created < ?", (now - 7 * 86400,))
    q("DELETE FROM alerts WHERE at < ?", (now - 2 * 86400,))
    q("DELETE FROM alert_checks WHERE at < ?", (now - 7 * 86400,))
    if out:
        status["version"] += 1


def scheduler():
    while True:
        try:
            refresh()
        except Exception:
            traceback.print_exc()
        time.sleep(CONFIG["refresh_minutes"] * 60)

# ---------------------------------------------------------------- API


def public(a, english=False):
    out = {k: a[k] for k in ("id", "source", "section", "title", "summary", "url", "author",
                              "image", "published", "read", "saved", "importance")}
    out["queued"] = bool(a.get("queued"))
    if english:
        out["original_title"] = a["title"]
        out["translated"] = bool(a.get("title_en"))
        out["title"] = a.get("title_en") or a["title"]
        out["summary"] = (a.get("summary_en") or a["summary"]) if a.get("title_en") else a["summary"]
    return out


def stories(params):
    view = params.get("view", "top")
    region = params.get("region", "world")
    allowed = set(CONFIG["regions"].get(region, CONFIG["sources"]))
    sources = (set(filter(None, params.get("sources", "").split(","))) & allowed) or allowed
    query = params.get("q", "").strip()
    hide_read = params.get("hide_read") == "1"
    english = params.get("lang") == "en"

    arts = [a for a in load_window(window_hours(region if region in CONFIG["regions"] else None))
            if a["source"] in sources and not excluded(a, REGION_OF.get(a["source"], "world"))]
    if view == "saved":
        arts = [a for a in arts if a["saved"]]
    groups, _ = cluster(arts) if arts else ([], [])
    follows = [dict(r) for r in q("SELECT * FROM follows ORDER BY created DESC")]
    qterms = tokens(query) if query else []
    idx = label_index()

    out = []
    for g in groups:
        items = g["items"]
        srcs = sorted({a["source"] for a in items})
        if hide_read and all(a["read"] for a in items):
            continue
        if qterms and not all(t in g["tokenset"] for t in qterms):
            text = " ".join(f"{a['title']} {a['summary']} {a.get('title_en') or ''} {a.get('summary_en') or ''}"
                            for a in items)
            if query.lower() not in text.lower():
                continue
        matched = [f["name"] for f in follows if follow_matches(json.loads(f["terms"]), g["tokenset"])]
        if view == "following" and not matched:
            continue
        lab, exact = find_label(items, idx)
        pick = lambda f: lab and (lab[f + "_en"] if english else lab[f])
        label, angles, summary, conflicts = pick("label"), pick("angles"), pick("summary"), pick("conflicts")
        update = lab and (lab["update_en"] if english else lab["update_text"])
        out.append({
            "key": group_key(items), "sources": srcs, "terms": [] if english else g["terms"][:6],
            "label": label or None, "summary": summary or None, "refreshing": bool(lab and not exact),
            "conflicts": json.loads(conflicts) if conflicts else [],
            "update": update or None, "update_at": lab and lab["update_at"],
            "angles": json.loads(angles) if angles else {},
            "follows": matched, "score": score(g), "breaking": is_breaking(g),
            "latest": items[0]["published"], "articles": [public(a, english) for a in items],
        })
    if view in ("top", "following"):
        out.sort(key=lambda s: -s["score"])
    else:
        out.sort(key=lambda s: -s["latest"])
    return {"stories": out[:300], "follows": [{"id": f["id"], "name": f["name"],
            "terms": json.loads(f["terms"])} for f in follows]}


def briefing():
    """The day's biggest stories on one page: world news, then Swedish news in English."""
    sections = []
    for title, params, n in (("World", {"view": "top", "region": "world"}, 10),
                             ("AI", {"view": "top", "region": "ai"}, 5),
                             ("Pursuits", {"view": "top", "region": "pursuits"}, 5),
                             ("Sweden", {"view": "top", "region": "sweden", "lang": "en"}, 5)):
        if params["region"] in CONFIG["regions"]:
            sections.append({"title": title, "region": params["region"], "stories": stories(params)["stories"][:n]})
    return {"sections": sections, "generated": time.time()}


def timeline(follow_id):
    """Everything on a followed topic over the last keep_days, one entry per story, newest first."""
    f = q("SELECT * FROM follows WHERE id=?", (follow_id,), one=True)
    if not f:
        return None
    terms = json.loads(f["terms"])
    # cluster everything (per region) so stories group the same way as in the main views, then filter
    by_region = defaultdict(list)
    for a in load_window(CONFIG["keep_days"] * 24):
        by_region[REGION_OF.get(a["source"], "world")].append(a)
    groups = [g for arts in by_region.values() for g in cluster(arts)[0]]
    idx = label_index()
    entries = []
    need = max(1, math.ceil(len(terms) * 0.67))  # stricter than the Following view: two weeks is a lot of news
    for g in groups:
        if sum(1 for t in terms if t in g["tokenset"]) < need:
            continue
        items = g["items"]
        lab, _ = find_label(items, idx)
        sv = REGION_OF.get(items[0]["source"]) == "sweden"
        entries.append({
            "label": (lab and (lab["label_en"] if sv else lab["label"])) or None,
            "summary": (lab and (lab["summary_en"] if sv else lab["summary"])) or None,
            "first": min(a["published"] for a in items), "latest": items[0]["published"],
            "sources": sorted({a["source"] for a in items}),
            "articles": [public(a, english=sv) for a in items],
        })
    entries.sort(key=lambda e: -e["latest"])
    return {"follow": {"id": f["id"], "name": f["name"], "terms": terms}, "entries": entries}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def refuse(self):
        """True (and a 403 sent) when the request comes from outside this Mac / LAN / Tailscale."""
        if allowed_client(self.client_address[0]):
            return False
        self.send(403, {"error": "forbidden"})
        return True

    def do_GET(self):
        if self.refuse():
            return
        u = urlparse(self.path)
        params = {k: v[0] for k, v in parse_qs(u.query).items()}
        if u.path == "/":
            return self.send(200, (ROOT / "static" / "index.html").read_bytes(), "text/html; charset=utf-8")
        if u.path in STATIC_FILES:
            name, ctype = STATIC_FILES[u.path]
            return self.send(200, (ROOT / "static" / name).read_bytes(), ctype)
        if u.path == "/api/stories":
            return self.send(200, stories(params))
        if u.path == "/api/queue":
            # Reader pile, in the order articles were added. Includes the English translation when there is one.
            rows = [dict(r) for r in q("SELECT * FROM articles WHERE queued=1 ORDER BY queued_at, published DESC")]
            items = []
            for a in rows:
                item = public(a)
                if a.get("title_en") and a["title_en"] != a["title"]:
                    item["title_en"], item["summary_en"] = a["title_en"], a.get("summary_en")
                items.append(item)
            return self.send(200, {"items": items})
        if u.path == "/api/briefing":
            return self.send(200, briefing())
        if u.path == "/api/timeline":
            t = timeline(int(params.get("id", 0) or 0))
            return self.send(200, t) if t else self.send(404, {"error": "no such follow"})
        if u.path == "/api/notifications":
            latest = (q("SELECT MAX(id) m FROM notifications", one=True)["m"]) or 0
            if "after" not in params:  # a fresh client only wants to know where to start
                return self.send(200, {"latest": latest, "items": []})
            rows = q("SELECT * FROM notifications WHERE id > ? ORDER BY id LIMIT 10", (int(params["after"]),))
            return self.send(200, {"latest": latest, "items": [dict(r) for r in rows]})
        if u.path == "/api/config":
            return self.send(200, {"regions": CONFIG["regions"], "colors": CONFIG["colors"]})
        if u.path == "/api/status":
            counts = {r["source"]: r["n"] for r in q(
                "SELECT source, COUNT(*) n FROM articles WHERE published >= ? GROUP BY source",
                (time.time() - CONFIG["window_hours"] * 3600,))}
            return self.send(200, {**status, "counts": counts, "model": CONFIG["ollama"]["model"],
                                   "llm_enabled": CONFIG["ollama"]["enabled"]})
        self.send(404, {"error": "not found"})

    def do_POST(self):
        if self.refuse():
            return
        path, b = urlparse(self.path).path, self.body()
        if path == "/api/refresh":
            threading.Thread(target=refresh, daemon=True).start()
        elif path == "/api/read":
            ids = b.get("ids", [])
            q(f"UPDATE articles SET read=? WHERE id IN ({','.join('?' * len(ids))})",
              [int(b.get("read", True))] + ids)
        elif path == "/api/queue":
            ids = [str(i) for i in b.get("ids", [])][:500]
            if ids:
                marks = ",".join("?" * len(ids))
                if b.get("queued", True):
                    # keep the original position for articles already in the pile
                    q(f"UPDATE articles SET queued=1, queued_at=CASE WHEN queued=1 THEN queued_at ELSE ? END "
                      f"WHERE id IN ({marks})", [time.time()] + ids)
                else:
                    q(f"UPDATE articles SET queued=0 WHERE id IN ({marks})", ids)
        elif path == "/api/save":
            q("UPDATE articles SET saved=? WHERE id=?", (int(b.get("saved", True)), b["id"]))
        elif path == "/api/follow":
            terms = b.get("terms") or tokens(b.get("name", ""))
            if not terms:
                return self.send(400, {"error": "no usable keywords"})
            q("INSERT INTO follows(name,terms,created) VALUES(?,?,?)",
              (b.get("name") or " ".join(terms[:3]), json.dumps(terms[:6]), time.time()))
        elif path == "/api/unfollow":
            q("DELETE FROM follows WHERE id=?", (b["id"],))
        elif path == "/api/restart":
            self.send(200, {"ok": True})
            threading.Timer(0.3, restart, args=("requested",)).start()
            return
        else:
            return self.send(404, {"error": "not found"})
        self.send(200, {"ok": True})


def restart(why):
    """Replace this process with a fresh copy of server.py (same PID, so the Mac app still owns it)."""
    try:
        compile((ROOT / "server.py").read_text(), "server.py", "exec")
        json.loads((ROOT / "feeds.json").read_text())
    except Exception as e:
        print(f"Not restarting ({why}): {e}", flush=True)
        return False
    print(f"Restarting: {why}", flush=True)
    sys.stdout.flush()
    os.execv(sys.executable, [sys.executable, str(ROOT / "server.py")])


def watch_files():
    """Restart when server.py or feeds.json changes. index.html is read on every request, so it needs nothing."""
    files = [ROOT / "server.py", ROOT / "feeds.json"]
    mtimes = {f: f.stat().st_mtime for f in files}
    while True:
        time.sleep(2)
        for f in files:
            try:
                m = f.stat().st_mtime
            except OSError:
                continue
            if m != mtimes[f]:
                mtimes[f] = m
                time.sleep(0.5)  # let the editor finish writing
                restart(f"{f.name} changed")


class Server(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    threading.Thread(target=scheduler, daemon=True).start()
    threading.Thread(target=watch_files, daemon=True).start()
    print(f"Crosswire running at http://{HOST}:{PORT}  (Ctrl-C to stop)")
    for attempt in range(20):  # right after a restart the old socket can take a moment to free up
        try:
            httpd = Server((HOST, PORT), Handler)
            break
        except OSError:
            time.sleep(0.5)
    else:
        raise SystemExit(f"Port {PORT} is busy")
    httpd.serve_forever()
