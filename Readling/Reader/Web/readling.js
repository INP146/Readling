// The reader's side of a chapter page (see docs/epub-webview-design.md). Runs in its own content world; the book's
// own scripts are off. Everything the app stores counts UTF-16 offsets in the chapter's document text: every text
// node under <body> in document order, run together, skipping script, style and template — the rule Swift's
// `DocumentText` follows. Nothing here may change that text: marks use the CSS Custom Highlight API.
(() => {
  'use strict';
  const SKIPPED = new Set(['script', 'style', 'template']);
  // Words in the Latin alphabet, accents included (café, naïve): what the dictionary and the word list hold.
  const WORD = /[\p{Script=Latin}\p{M}]+(?:['’‐‑-][\p{Script=Latin}\p{M}]+)*/gu;
  const post = (message) => window.webkit.messageHandlers.readling.postMessage(message);
  const textRoot = () => document.body || document.documentElement;

  // MARK: Document text

  let nodes = null;
  let starts = null;
  let total = 0;

  function index() {
    if (nodes) return;
    nodes = [];
    starts = [];
    total = 0;
    const walk = (element) => {
      for (let node = element.firstChild; node; node = node.nextSibling) {
        if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE) {
          nodes.push(node);
          starts.push(total);
          total += node.data.length;
        } else if (node.nodeType === Node.ELEMENT_NODE && !SKIPPED.has(node.localName)) {
          walk(node);
        }
      }
    };
    walk(textRoot());
  }

  function domText() {
    index();
    return nodes.map((node) => node.data).join('');
  }

  /// The index of the text node holding `offset`.
  function nodeAt(target) {
    let low = 0;
    let high = nodes.length - 1;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (starts[mid] <= target) low = mid; else high = mid - 1;
    }
    return low;
  }

  /// The text node holding `offset`, and the offset inside it.
  function locate(offset) {
    index();
    if (!nodes.length) return null;
    const target = Math.max(0, Math.min(offset, total));
    let low = nodeAt(target);
    // An offset at the very end of a node belongs to the next one, where the following text is.
    while (low + 1 < nodes.length && target - starts[low] >= nodes[low].data.length && starts[low + 1] === target) low++;
    return { node: nodes[low], offset: Math.min(target - starts[low], nodes[low].data.length) };
  }

  /// The document text from `start` up to `end`.
  function slice(start, end) {
    index();
    if (!nodes.length || end <= start) return '';
    let text = '';
    for (let at = nodeAt(Math.max(0, start)); at < nodes.length && starts[at] < end; at++) {
      text += nodes[at].data.slice(Math.max(0, start - starts[at]), Math.max(0, end - starts[at]));
    }
    return text;
  }

  /// The document-text offset of a DOM boundary point.
  function offsetOf(container, offset) {
    index();
    if (container.nodeType === Node.TEXT_NODE || container.nodeType === Node.CDATA_SECTION_NODE) {
      const at = nodes.indexOf(container);
      if (at >= 0) return starts[at] + offset;
    }
    const point = document.createRange();
    point.setStart(container, offset);
    let low = 0;
    let high = nodes.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (point.comparePoint(nodes[mid], 0) < 0) low = mid + 1; else high = mid;
    }
    return low < nodes.length ? starts[low] : total;
  }

  function rangeOf(offset, length) {
    const start = locate(offset);
    const end = locate(offset + length);
    if (!start || !end) return null;
    const range = document.createRange();
    range.setStart(start.node, start.offset);
    range.setEnd(end.node, end.offset);
    return range;
  }

  /// Text nodes found to have no boxes at the current layout (hidden, or white space between blocks), so they
  /// are asked only once.
  let boxless = null;

  function visibleRect(range) {
    for (const rect of range.getClientRects()) {
      if (rect.width > 0 && rect.height > 0) {
        return { left: rect.left + window.scrollX, top: rect.top + window.scrollY, right: rect.right + window.scrollX,
                 bottom: rect.bottom + window.scrollY };
      }
    }
    return null;
  }

  /// A visible rectangle for the first text shown at or after `offset`, in page coordinates: client rectangles
  /// moved by the scroll position. Text that isn't shown (white space between blocks, anything `display: none`,
  /// however long) is passed over; null only when nothing is shown from there to the chapter's end. The rectangle
  /// may run on to the end of the text's line.
  function rectAt(offset) {
    index();
    if (!nodes.length) return null;
    if (!boxless) boxless = new Uint8Array(nodes.length);
    const target = Math.max(0, offset);
    const range = document.createRange();
    let from = target - starts[nodeAt(target)];
    for (let at = nodeAt(target); at < nodes.length; at++, from = 0) {
      const node = nodes[at];
      const length = node.data.length;
      if (from >= length || boxless[at]) continue;
      // The text right there first: a long node has a rectangle for every line after it.
      for (const end of [Math.min(length, from + 64), length]) {
        range.setStart(node, from);
        range.setEnd(node, end);
        const rect = visibleRect(range);
        if (rect) return rect;
        if (end === length) break;
      }
      if (from === 0) boxless[at] = 1;
    }
    return null;
  }

  /// The first offset where `reached(rect)` holds; it must not hold before and then fail later. Text that isn't
  /// shown counts as where the next shown text is, so it never stands in the way.
  function firstOffset(reached) {
    index();
    let low = 0;
    let high = total;
    while (low < high) {
      const mid = (low + high) >> 1;
      const rect = rectAt(mid);
      if (!rect || reached(rect)) high = mid; else low = mid + 1;
    }
    return low;
  }

  // MARK: Words and sentences

  /// The sentences the `length` characters from `offset` of a text node reach into, from its block. Line breaks in
  /// the source are spaces once laid out, but the segmenter would end sentences at them.
  function sentencesAround(node, offset, length) {
    let block = node.parentElement;
    while (block && block !== textRoot() && getComputedStyle(block).display.startsWith('inline')) block = block.parentElement;
    if (!block) return '';
    const before = document.createRange();
    before.setStart(block, 0);
    before.setEnd(node, offset);
    const text = block.textContent.replace(/\s/g, ' ');
    const from = Math.min(before.toString().length, text.length - 1);
    const to = Math.min(text.length, Math.max(from + length, from + 1));
    let first = -1;
    let last = -1;
    for (const part of new Intl.Segmenter('en', { granularity: 'sentence' }).segment(text)) {
      const end = part.index + part.segment.length;
      if (end <= from) continue;
      if (part.index >= to) break;
      if (first < 0) first = part.index;
      last = end;
    }
    return first < 0 ? '' : text.slice(first, last).trim().replace(/\s+/g, ' ');
  }

  /// Offsets in the document text where one piece of laid-out text ends and another starts: the edges of every
  /// element that isn't part of its line (blocks, cells, list items, line breaks, pictures). The text itself has
  /// nothing there when the source has no white space between the two, as in `<td>One</td><td>two</td>`.
  function blockEdges() {
    const edges = [];
    let at = 0;
    const walk = (element) => {
      for (let node = element.firstChild; node; node = node.nextSibling) {
        if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE) {
          at += node.data.length;
        } else if (node.nodeType === Node.ELEMENT_NODE && !SKIPPED.has(node.localName)) {
          const display = getComputedStyle(node).display;
          const inLine = (display === 'inline' || display === 'contents' || display === 'ruby' || display === 'ruby-base')
            && node.localName !== 'br' && node.localName !== 'img';
          if (!inLine) edges.push(at);
          walk(node);
          if (!inLine) edges.push(at);
        }
      }
    };
    walk(textRoot());
    return edges;
  }

  /// The chapter's words as the page shows them, as offsets and lengths in the document text. A word runs across
  /// inline elements (a drop cap, an italic syllable) but never from one block into the next. A book's own style
  /// decides what is a block and the reader's settings don't change it, so the words are found once.
  let wordList = null;
  function words() {
    if (wordList) return wordList;
    const text = domText();
    const offsets = [];
    const lengths = [];
    let start = 0;
    for (const edge of blockEdges().concat([text.length])) {
      if (edge <= start) continue;
      const piece = text.slice(start, edge);
      WORD.lastIndex = 0;
      let match;
      while ((match = WORD.exec(piece))) {
        offsets.push(start + match.index);
        lengths.push(match[0].length);
      }
      start = edge;
    }
    wordList = { offsets, lengths };
    return wordList;
  }

  /// The word holding `offset` as [offset, length], or the one character there.
  function wordHolding(offset) {
    const { offsets, lengths } = words();
    let low = 0;
    let high = offsets.length - 1;
    while (low < high) {
      const mid = (low + high + 1) >> 1;
      if (offsets[mid] <= offset) low = mid; else high = mid - 1;
    }
    if (offsets.length && offsets[low] <= offset && offset < offsets[low] + lengths[low]) return [offsets[low], lengths[low]];
    return [offset, 1];
  }

  function clientRect(range) {
    const rect = range.getBoundingClientRect();
    return [rect.left, rect.top, rect.width, rect.height];
  }

  /// The word under a point in the page's client coordinates.
  function wordAt(x, y) {
    const caret = document.caretRangeFromPoint(x, y);
    if (!caret || caret.startContainer.nodeType !== Node.TEXT_NODE) return null;
    const node = caret.startContainer;
    WORD.lastIndex = 0;
    let match;
    while ((match = WORD.exec(node.data))) {
      const start = match.index;
      const end = start + match[0].length;
      if (caret.startOffset < start || caret.startOffset > end) continue;
      const range = document.createRange();
      range.setStart(node, start);
      range.setEnd(node, end);
      const rect = range.getBoundingClientRect();
      if (x < rect.left - 4 || x > rect.right + 4 || y < rect.top - 4 || y > rect.bottom + 4) return null;
      return { range, node, start, end };
    }
    return null;
  }

  /// What the app looks up for a selected range: its place in the document text without the white space at its
  /// ends, its words as laid out (`shown`, the selection's own text: the source's line breaks and indentation are
  /// single spaces, cells and blocks are apart), and the sentences it is in.
  function describe(range, shown) {
    let start = offsetOf(range.startContainer, range.startOffset);
    const raw = slice(start, offsetOf(range.endContainer, range.endOffset));
    const body = raw.trim();
    start += raw.length - raw.trimStart().length;
    const point = body ? locate(start) : null;
    return {
      text: (shown && shown.trim() ? shown : body).replace(/\s+/g, ' ').trim(),
      offset: start,
      length: body.length,
      sentence: point ? sentencesAround(point.node, point.offset, body.length) : '',
      rect: clientRect(range),
    };
  }

  // MARK: Layout

  /// Resolves once the next frame is painted; a page not in a window paints no frames, so not later than 100 ms.
  function painted() {
    return new Promise((resolve) => {
      const timer = setTimeout(resolve, 100);
      requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(timer); resolve(); }));
    });
  }

  let paged = true;

  // Paged chapters are laid out in columns one page wide, after one blank page and before another, in a view three
  // pages wide: page N is the middle third when scrolled to N pages, with its neighbours painted on either side.
  let width = window.innerWidth;
  function pageWidth() { return width; }

  function pageCount() {
    if (!paged) return 1;
    return Math.max(1, Math.round(document.scrollingElement.scrollWidth / pageWidth()) - 2);
  }

  function configure(settings) {
    const style = document.documentElement.style;
    for (const [name, value] of Object.entries(settings.variables || {})) style.setProperty(name, value);
    paged = settings.paged;
    boxless = null;
    width = settings.pageWidth || window.innerWidth;
    document.documentElement.classList.toggle('readling-paged', paged);
    document.documentElement.classList.toggle('readling-scroll', !paged);
    document.documentElement.classList.toggle('readling-dark', !!settings.dark);
    return painted().then(() => pageCount());
  }

  function setSelectable(selectable) {
    document.documentElement.classList.toggle('readling-locked', !selectable);
    if (!selectable) clearSelection();
  }

  /// Scrolls to a page and resolves once WebKit has painted it.
  function showPage(page) {
    document.scrollingElement.scrollLeft = page * pageWidth();
    return painted().then(() => page);
  }

  function pageOf(offset) {
    const rect = rectAt(offset);
    if (!rect) return 0;
    return Math.max(0, Math.min(pageCount() - 1, Math.floor((rect.left - pageWidth() + 1) / pageWidth())));
  }

  /// Where a page's text starts.
  function pageStart(page) {
    if (page <= 0) return 0;
    const left = (page + 1) * pageWidth();
    return firstOffset((rect) => rect.right > left + 1);
  }

  /// Scroll mode: the first text below the top inset.
  function offsetAtTop(inset) {
    const top = window.scrollY + inset;
    return firstOffset((rect) => rect.bottom > top + 1);
  }

  function scrollToOffset(offset, inset) {
    const rect = rectAt(offset);
    window.scrollTo(0, Math.max(0, rect ? rect.top - inset : 0));
  }

  /// Scroll mode: the chapter's last screen, as it shows above the chapter after it.
  function scrollToEnd() {
    window.scrollTo(0, document.scrollingElement.scrollHeight);
  }

  // MARK: Marks

  function mark(name, spans) {
    if (!window.CSS || !CSS.highlights) return;
    const ranges = spans.map(([offset, length]) => rangeOf(offset, length)).filter(Boolean);
    if (ranges.length) CSS.highlights.set(name, new Highlight(...ranges)); else CSS.highlights.delete(name);
  }

  let flashTimer = null;
  function flash(offset, length) {
    clearTimeout(flashTimer);
    mark('readling-flash', [length > 0 ? [offset, length] : wordHolding(offset)]);
    flashTimer = setTimeout(() => mark('readling-flash', []), 1600);
  }

  // MARK: Touch

  // A tap is the app's to interpret (turn, toolbars, link), except that a second tap on a word selects it.
  let lastTap = null;
  document.addEventListener('click', (event) => {
    const link = event.target.closest && event.target.closest('a[href]');
    if (link) {
      event.preventDefault();
      // With something selected, a tap anywhere only lets go of it.
      if (!document.getSelection().isCollapsed) {
        post({ type: 'tap', x: event.clientX, y: event.clientY, selected: true });
        return;
      }
      post({ type: 'link', href: new URL(link.getAttribute('href'), document.baseURI).href });
      return;
    }
    const now = Date.now();
    const double = lastTap && now - lastTap.time < 400 && Math.hypot(event.clientX - lastTap.x, event.clientY - lastTap.y) < 30;
    lastTap = double ? null : { time: now, x: event.clientX, y: event.clientY };
    if (double && doubleTapped(event.clientX, event.clientY)) return;
    post({ type: 'tap', x: event.clientX, y: event.clientY, selected: !document.getSelection().isCollapsed });
  }, true);

  // Selects the word at a point for the second tap of a double tap; false if there is no word there.
  function doubleTapped(x, y) {
    post({ type: 'doubletap' });
    const word = wordAt(x, y);
    if (!word) return false;
    const selection = document.getSelection();
    selection.removeAllRanges();
    selection.addRange(word.range);
    return true;
  }

  // WebKit usually takes the second tap itself (a page that can't zoom gets it as a double click, not a click), and the
  // double click's own way of selecting the word scrolls it towards the middle of the view: it is selected here instead.
  document.addEventListener('mousedown', (event) => { if (event.detail >= 2) event.preventDefault(); }, true);
  document.addEventListener('dblclick', (event) => {
    event.preventDefault();
    lastTap = null;
    if (event.target.closest && event.target.closest('a[href]')) return;
    doubleTapped(event.clientX, event.clientY);
  }, true);

  // Selecting is looking up. Every change of the selection is reported; the app looks it up once the finger that
  // made it has lifted (it follows the fingers, which a page can't once a selection gesture has taken them).
  let selectionTimer = null;
  let reported = false;
  document.addEventListener('selectionchange', () => {
    clearTimeout(selectionTimer);
    selectionTimer = setTimeout(() => {
      const selection = document.getSelection();
      if (!selection || selection.isCollapsed || !selection.rangeCount) {
        if (reported) post({ type: 'deselect' });
        reported = false;
        return;
      }
      const found = describe(selection.getRangeAt(0), selection.toString());
      if (!found.text || !found.length) return;
      reported = true;
      post(Object.assign({ type: 'select' }, found));
    }, 10);
  });

  /// Selects the word at a point, as a long press there does; for a press that began before the page could take it.
  /// Like the system's, a press between lines or words takes the word nearest to it.
  function selectWordAt(x, y) {
    let word = null;
    for (const [dx, dy] of [[0, 0], [0, -10], [0, 10], [-12, 0], [12, 0], [0, -20], [0, 20], [-24, 0], [24, 0]]) {
      word = wordAt(x + dx, y + dy);
      if (word) break;
    }
    if (!word) return false;
    const selection = document.getSelection();
    selection.removeAllRanges();
    selection.addRange(word.range);
    return true;
  }

  function clearSelection() {
    reported = false;
    document.getSelection().removeAllRanges();
  }

  window.readling = { domText, configure, showPage, pageCount, pageOf, pageStart, offsetAtTop, scrollToOffset, scrollToEnd, mark, flash,
                      clearSelection, selectWordAt, setSelectable, rectAt, words, total: () => { index(); return total; } };

  const ready = () => post({ type: 'ready', href: location.href });
  (document.fonts ? document.fonts.ready : Promise.resolve()).then(ready);
})();
