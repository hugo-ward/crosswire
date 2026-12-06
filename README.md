# Crosswire

**My personal news reader: built around the papers I read and the topics I follow. It puts every paper's coverage of a story side by side, and uses a local LLM to summarize it, compare the angles, and flag where the papers disagree.**

Crosswire pulls the public RSS feeds of the FT, WSJ and NYT, Swedish media and AI newsletters, groups articles about the same event across outlets, and ranks stories by how important they are rather than by which paper ran them. All AI work runs on your own Mac through [Ollama](https://ollama.com). No cloud API, no account, no tracking.

### Why I built it
There are plenty of news readers, and Crosswire isn't trying to reinvent the category. It's built for one reader: me. Rather than a general-purpose feed, it's tuned to exactly what I read:

- **My papers.** The FT, WSJ and NYT, side by side, because I read all three and wanted to see where they agree and where they don't.
- **AI.** The topic I follow most closely gets its own tab, built from the newsletters and outlets I actually trust (SemiAnalysis, Import AI, Interconnects, Simon Willison and others), with ranking tuned for in-depth analysis rather than just headlines.
- **Sweden.** I'm Swedish, so there's a Sverige tab with SVT, Ekot, DN, SvD and DI, and the daily Briefing includes the top Swedish stories translated into English.
- **The rest of what I read.** F1, the Premier League and weekend reads (film, books, food, travel).

Everything personal lives in `feeds.json`, so anyone who wants their own version can swap in their own sources and tabs.

![Crosswire demo: Top stories, Briefing, the AI tab, an article in reader view and the original page, Following and keyboard shortcuts](docs/demo.gif)

▶ [Watch the full-quality video (MP4)](docs/demo.mp4)

![Reader view: the article set in Crosswire's own typography beside the story list](docs/reader-view.jpg)

![Top stories: one story, three papers, with per-paper angles and a summary column](docs/top-stories.jpg)

![Briefing: the day's biggest stories on one page](docs/briefing.jpg)

---

## Features

### See one story through every paper
- **Same-story grouping.** Articles from different outlets about the same event are grouped into one story card, with a column per paper.
- **Per-paper angles.** Under each paper's name, one line on what its coverage emphasizes compared with the others.
- **Summary column.** A detailed, neutral summary (5–7 sentences) that combines what every outlet reports, including details only one paper has.
- **Where the papers differ.** Real factual disagreements between outlets, such as different figures, dates or accounts of what happened, are listed under the summary. Differences in emphasis don't count, and most stories have none.
- **What's new.** When a developing story picks up new articles, a short note says what the new coverage adds ("New · 28m ago"), so you don't have to reread the whole thing.
- **Story memory.** When new coverage arrives, a story keeps its label and summary on screen (marked *updating*) while the model rewrites them in the background, instead of going blank.

### Ranking and tabs
- **Importance ranking.** The local model rates every article 1–5 as a front-page editor would, without seeing which outlet wrote it. Homepage placement, freshness and how many papers cover the story adjust the score. Major fresh stories are marked **Breaking**.
- **Briefing.** The 10 biggest world stories, the top 5 AI stories, 5 Pursuits reads and the top 5 Swedish stories (in English) on one page, each with its summary and a link to every paper's version.
- **Top stories / Latest.** International news ranked by importance, or newest first.
- **AI.** News and analysis from SemiAnalysis, Import AI, Interconnects, One Useful Thing, Simon Willison, MIT Technology Review, The Verge, TechCrunch, Ars Technica and The Decoder. It uses its own editor perspective for ranking, and in-depth newsletter analysis counts as news. It looks back 7 days instead of 3, since newsletters publish weekly.
- **Sverige.** Swedish news from SVT, Ekot, DN, SvD and DI. The Briefing shows the top Swedish stories machine-translated into idiomatic English.
- **Pursuits.** Fun reads in the spirit of Bloomberg Pursuits: film, TV, books, music, food, travel and style from FT Life & Arts, WSJ Off Duty and NYT Arts. Ranked by how enjoyable a read is, never marked as breaking, and it looks back 7 days.
- **Sports.** Three sub-tabs: **F1** (formula1.com, BBC, Autosport, The Race), **Premier League** (BBC, Sky Sports) and **Other sports** (BBC Sport's tennis, golf, cricket, rugby, athletics, cycling, boxing and Champions League feeds, plus ESPN), which leaves out anything about F1 or Premier League clubs. Rated by a sports editor's judgement and never marked as breaking. The Sports tab reopens the sub-tab you used last.
- **Following + timelines.** Follow any story or keywords. New stories on that topic are picked up automatically, and **Timeline** shows two weeks of coverage on the topic day by day.
- **Reader.** Pick articles with **+ Reader** and go through them as swipeable cards (trackpad swipe, drag, or arrow keys).
- **Saved.** Star articles to keep them past the 14-day cleanup.
- **Search, source toggles, hide read.** Filter any view by keyword or by outlet.

### Mac app
- **Native window** (Swift + WebKit) that starts the server for you.
- **Reading pane.** Articles open beside the story list, never in a browser. Sign in once from the **Accounts** menu (FT, WSJ, NYT) or inside the pane, and your subscriptions work, with logins kept between launches. If an article opens behind a paywall, sign in right there and it switches to reader view.
- **Reader view.** The article is pulled out of the paper's page (with [Readability.js](https://github.com/mozilla/readability), the engine behind Firefox Reader View) and set in Crosswire's own typography, free of ads, cookie banners and clutter, in light or dark mode. If an article can't be extracted, for example behind a paywall you aren't signed in to, the pane shows the original page instead. **⇧⌘R** switches between reader view and the original page; **⌘+ / ⌘−** change the text size.
- **Notifications** for new breaking stories and for new coverage of topics you follow. Clicking one opens the article.
- **Restart Server** (⌥⌘R). The server also restarts itself whenever `server.py` or `feeds.json` changes, after checking that the new code compiles.

### iPhone app
- **Home-screen web app.** Open Crosswire in Safari on your iPhone and add it to the Home Screen. It opens full screen with its own icon, like a native app. There's no App Store, Xcode or signing involved, so it never expires.
- **Phone layout.** Single-column stories, tabs you swipe sideways, bigger tap targets, swipeable Reader cards, and light or dark mode to match the phone. It catches up on new stories as soon as you open it.
- **Your Mac does the work.** The phone shows what the server on your Mac has fetched and summarized, so the Mac needs to be awake. On the same Wi-Fi it works as is. Away from home, install [Tailscale](https://tailscale.com) on both devices. The server only answers this Mac, the local network and Tailscale.

### Keyboard shortcuts
| Key | Action |
|---|---|
| `j` / `k` | Next / previous story |
| `o` or `Enter` | Open the story's first unread article |
| `m` | Mark story read / unread |
| `s` | Save the lead article |
| `a` | Add story to Reader |
| `f` | Follow story |
| `/` | Search |
| `1`–`9` | Switch tabs (1 = Briefing) |
| `r` | Refresh feeds |
| `?` | Show shortcuts |

In the Reader: `←` `→` move between cards, `Enter` opens the article, `D` marks it done.

In the Mac app's reading pane: `⇧⌘R` reader view / original page, `⌘+` `⌘−` `⌘0` text size, `⌘[` `⌘]` back / forward, `⇧⌘O` open in browser, `Esc` close the article.

---

## How it works

```
RSS feeds ──► SQLite (news.db) ──► TF-IDF similarity ──► borderline pairs ──► local LLM: "same story?"
                                                                    │
                     story groups ◄──────────────────────────────────┘
                          │
                          ├─► local LLM: importance 1–5 (outlet hidden), translation
                          ├─► local LLM: label, summary, per-paper angles, disagreements, what's new
                          └─► ranking ─► web UI (static/index.html) ─► Mac app (mac/main.swift)
```

1. **Fetch.** Every 15 minutes, all feeds are fetched in parallel. Only the headline, the feed's own short summary, byline and link are stored. Nothing is scraped from behind a paywall.
2. **Group.** Headlines and summaries are turned into TF-IDF vectors. Pairs above `LINK_T` are linked directly. Borderline pairs from *different* outlets go to the local model, which answers "same underlying event?", and the answers are cached. Union-find with an average-link guard builds the groups, so one bridging article can't chain two stories together.
3. **Enrich.** The local model rates importance, translates Swedish items, and writes each story's label, summary, angles and disagreements. Stories are remembered by their set of articles, so a story that grows keeps its text and gets a "what's new" note rather than starting over.
4. **Serve.** A small `http.server` API feeds a single-page UI written in vanilla JavaScript.

**Stack:** Python 3.9 standard library only (no pip installs), SQLite, vanilla HTML/CSS/JS, Swift (Cocoa + WebKit), Mozilla Readability.js for reader view, Ollama with `gemma4:12b`.

---

## Running it

```bash
# 1. Local model (optional, but summaries, angles, ranking and translation need it)
ollama pull gemma4:12b

# 2. Server
python3 server.py          # then open http://127.0.0.1:8765

# 3. Mac app (optional): builds ~/Applications/Crosswire.app
./mac/build.sh

# 4. Background server (optional): runs from login, even with the Mac app closed
./mac/install-agent.sh     # ./mac/install-agent.sh remove to undo
```

**On your iPhone:** open `http://<your-mac>.local:8765` in Safari (the name is under System Settings → General → Sharing → Local hostname), then tap Share → **Add to Home Screen**. With Tailscale, use the Mac's Tailscale name instead (`http://<mac-name>:8765`). That address then works from anywhere.

Without Ollama, Crosswire still fetches and groups stories by text similarity. The status line says the model is unavailable.

### Configuration (`feeds.json`)
| Key | What it does |
|---|---|
| `sources` | Outlet → section → RSS/Atom URL. A section named `Home` is treated as the homepage, and its order counts toward ranking. |
| `regions` | Which outlets appear in which tab (`world`, `sweden`, `ai`, `pursuits`, and the Sports sub-tabs `f1`, `pl`, `sport`). |
| `region_exclude` | A regex per tab; matching stories are left out of it (keeps F1 and Premier League stories out of Other sports). |
| `colors` | Each outlet's accent colour. |
| `refresh_minutes`, `window_hours`, `keep_days` | Fetch interval, how far back the news tabs look, and how long articles are kept. |
| `region_window_hours` | A longer look-back for specific tabs (AI and Pursuits use 168 h). |
| `ollama` | Model name, URL, and a cap on LLM pair checks per refresh. |
| `notifications` | Turn breaking-story and followed-topic alerts on or off. |

Grouping thresholds (`LINK_T`, `BORDER_T`, `MAX_GAP_H`, `MAX_CLUSTER`) are at the top of `server.py`.

### API
| Endpoint | Returns |
|---|---|
| `GET /api/stories?view=&region=&lang=&q=&sources=&hide_read=` | Ranked story groups with labels, summaries, angles, disagreements, updates |
| `GET /api/briefing` | Top stories per section |
| `GET /api/timeline?id=` | Two weeks of stories on a followed topic |
| `GET /api/notifications?after=` | Queued alerts (polled by the Mac app) |
| `GET /api/status` | Fetch and model progress, article counts |
| `POST /api/refresh`, `/api/read`, `/api/save`, `/api/queue`, `/api/follow`, `/api/unfollow`, `/api/restart` | Actions |

---

## Files
```
server.py          fetching, grouping, LLM passes, ranking, API, auto-restart
static/index.html  the whole web UI (vanilla JS, light and dark mode)
feeds.json         sources, tabs and settings
mac/main.swift     native app: window, reading pane, reader view, accounts, notifications
mac/extract.js     pulls the article out of a page for reader view (strips banners, spots paywalls)
mac/Readability.js Mozilla's article extractor (Apache-2.0, vendored)
mac/build.sh       builds and ad-hoc signs Crosswire.app
mac/install-agent.sh  keeps the server running in the background (launchd), for the iPhone app
static/manifest.webmanifest, static/icons/  iPhone home-screen app manifest and icons
```

## A note on content
Crosswire shows only what publishers put in their public RSS feeds (headlines and short summaries) and links to the original articles. Reading full articles uses your own subscriptions on the publishers' sites. Reader view only reformats the page you've loaded with your own sign-in, on your own Mac; nothing is fetched by the server or stored. Your database of fetched articles (`news.db`) stays on your machine and isn't part of this repository.
