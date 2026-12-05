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
