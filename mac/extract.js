// Crosswire reader view: pulls the article out of the page loaded in the reading pane.
// Runs in an isolated script world next to Readability.js (Mozilla, Apache-2.0), so the page's own
// scripts can't see or break it. Returns JSON: {status: "ok" | "pending" | "paywalled" | "none", ...}.
(() => {
  // Mark elements the reader can't actually see (print-only headers, closed menus, hidden
  // templates) so they stay out of the extract. Parents come before children in document order.
  const marked = [], hidden = new WeakSet();
  if (document.body && Element.prototype.checkVisibility) {
    for (const el of document.body.querySelectorAll("*")) {
      if (hidden.has(el.parentElement)) { hidden.add(el); continue; }
      if (!el.checkVisibility() && getComputedStyle(el).display !== "contents") {
        hidden.add(el); el.setAttribute("data-cw-hidden", ""); marked.push(el);
      }
    }
  }

  const junk = /cookie|consent|gdpr|kakor|paywall|subscribe|subscription|newsletter-signup|modal|overlay|promo/i;
  const boiler = /^(advertisement|skip advertisement|annons|supported by)$/i;

  function parse(dropHidden) {
    const doc = document.cloneNode(true);
    if (dropHidden) doc.querySelectorAll("[data-cw-hidden]").forEach(e => e.remove());
    // cookie banners, consent dialogs, paywall offers and other overlays
    doc.querySelectorAll("[role=dialog],[aria-modal=true],dialog,[id*=cookie i],[class*=cookie i],[id*=consent i],[class*=consent i]")
      .forEach(e => e.remove());
    doc.querySelectorAll("aside,div,section").forEach(e => {
      const tag = (e.id || "") + " " + (typeof e.className === "string" ? e.className : "");
      if (junk.test(tag) && e.textContent.length < 4000) e.remove();
    });
    doc.querySelectorAll("div,p,span,a,button").forEach(e => {
      if (e.children.length === 0 && boiler.test(e.textContent.trim())) e.remove();
    });
    // Some sites (Ars Technica) split one article into blocks with ads between them, and Readability
    // would keep only the biggest block. Join blocks that share a class and each hold real paragraphs
    // into the first of them. (At most 6 blocks, so a list of comments is never merged.)
    const realParas = e => [...e.querySelectorAll("p")].filter(p => p.textContent.trim().length > 80).length;
    const groups = {};
    doc.querySelectorAll("div[class], section[class]").forEach(e => {
      if (typeof e.className === "string" && e.className.trim() && realParas(e) >= 2) (groups[e.tagName + "." + e.className.trim()] ||= []).push(e);
    });
    for (const all of Object.values(groups)) {
      const blocks = all.filter(e => !all.some(o => o !== e && o.contains(e)));  // outermost only
      if (blocks.length < 2 || blocks.length > 6) continue;
      for (const b of blocks.slice(1)) { while (b.firstChild) blocks[0].appendChild(b.firstChild); b.remove(); }
    }
    return new Readability(doc, { charThreshold: 300 }).parse();
  }

  let a;
  try {
    a = parse(true);
    if (!a || a.length < 400) a = parse(false) || a;  // some sites keep the body hidden until a script reveals it
  } finally {
    marked.forEach(e => e.removeAttribute("data-cw-hidden"));
  }
  if (!a) return JSON.stringify({ status: "none" });

  // Tidy the extract: the reader view shows its own title, byline and date, so drop the page's copies
  // of them at the top, along with skip links and loose icons or logos.
  const body = new DOMParser().parseFromString(a.content, "text/html").body;
  const norm = s => (s || "").replace(/\s+/g, " ").trim().toLowerCase();
  body.querySelectorAll("a").forEach(e => { if (/^skip to\b/i.test(e.textContent.trim())) e.remove(); });
  body.querySelectorAll("svg").forEach(e => { if (!e.closest("figure")) e.remove(); });
  const title = norm(a.title), byline = norm(a.byline);
  for (const el of [...body.querySelectorAll("p, h1, h2, h3, div, span, time")]) {
    if (!el.isConnected) continue;
    const t = norm(el.textContent);
    if (t.length >= 160) { if (el.matches("p")) break; else continue; }  // a long paragraph: the article itself has started
    if (el.querySelector("img, figure, picture, video")) continue;
    const dupe = t === "" ? false
      : t === title || t === "by " + byline || (byline && t.replace(/^by\s+/, "") === byline)
        || (el.matches("time") || el.querySelector("time")) && t.length < 60
        || /^by\s/.test(t) && t.length < 80;
    if (dupe) el.remove();
  }
  // wrappers and list items left empty
  const hasMedia = e => e.querySelector("img, picture, video, iframe, figure");
  body.querySelectorAll("li").forEach(e => { if (!e.textContent.trim() && !hasMedia(e)) e.remove(); });
  body.querySelectorAll("p, div, span, ul, ol").forEach(e => { if (!e.textContent.trim() && !hasMedia(e)) e.remove(); });
  // Trailing boilerplate: walk back from the end, dropping short blocks like "6 Comments", "Follow topics
  // and authors", newsletter sign-ups, "Further reading", copyright lines; stop at the first real paragraph.
  const tail = /comments?$|^follow\b|follow (topics|us|this)|sign up|newsletter|further reading|related (articles|stories)|^more from|^share\b|copyright|all rights reserved|^videos?$|^advertisement$/i;
  const blocks = [...body.querySelectorAll("p, li, ul, ol, h2, h3, h4, div")].filter(e => !e.querySelector("p, li, h2, h3, h4, div"));
  for (let i = blocks.length - 1; i >= 0; i--) {
    const e = blocks[i], t = e.textContent.replace(/\s+/g, " ").trim();
    const listOfNames = e.matches("li") && t.length < 60;  // the author list under "Follow topics and authors"
    if (t.length < 200 && (tail.test(t) || listOfNames || /^[0-9a-f]{24,}$/i.test(t))) { e.remove(); continue; }
    if (t.length >= 200 || hasMedia(e)) break;
  }
  body.querySelectorAll("ul, ol").forEach(e => { if (!e.textContent.trim()) e.remove(); });
  a.content = body.innerHTML;

  const text = a.textContent.replace(/\s+/g, " ").trim();
  const words = text ? text.split(" ").length : 0;
  let status = "ok";
  if (/preview view of this article|checking your access/i.test(text)) status = "pending";  // NYT, before access is confirmed
  else if (/subscribe to (unlock|read|continue)|sign in to (read|continue)|unlock this article|already a subscriber\?|create a free account to (read|continue)/i.test(text)
           && words < 450) status = "paywalled";
  else if (words < 60) status = "none";

  let date = "";
  if (a.publishedTime) {
    const d = new Date(a.publishedTime);
    if (!isNaN(d)) date = d.toLocaleDateString(undefined, { year: "numeric", month: "long", day: "numeric" });
  }
  return JSON.stringify({
    status, words, title: a.title || document.title, byline: a.byline || "", site: a.siteName || "",
    date, lang: a.lang || document.documentElement.lang || "", dir: a.dir || "", content: a.content,
  });
})()
