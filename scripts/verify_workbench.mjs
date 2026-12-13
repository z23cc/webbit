import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const bundle = process.argv[2];
assert.ok(bundle, 'Usage: node scripts/verify_workbench.mjs <compiled web.js>');

const initial = {
  id: 'ISS-1', title: 'Initial issue', tags: ['mcp', 'http'], revision: 1, status: 'open',
};
const closed = {
  id: 'ISS-2', title: 'Closed issue', tags: ['http'], revision: 1, status: 'closed',
};
const renamed = { ...closed, title: 'Updated <em>"issue" & priority</em>', revision: 2 };
const renamedAgain = { ...renamed, title: 'Another revision', revision: 3 };
const origin = 'https://workbench.invalid';
const listSelector = "form[data-webbit-op='issues_list']";
const renameSelector = "form[data-webbit-op='issues_rename']";
const entities = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };

function decodeHtml(value) {
  return value.replace(/&(amp|lt|gt|quot|apos|#[0-9]+|#x[0-9a-f]+);/gi, (_, entity) => {
    if (entity.startsWith('#x')) return String.fromCodePoint(parseInt(entity.slice(2), 16));
    if (entity.startsWith('#')) return String.fromCodePoint(Number(entity.slice(1)));
    return entities[entity];
  });
}

class Element {
  constructor(attributes) {
    this.attributes = new Map(attributes);
  }

  getAttribute(name) { return this.attributes.get(name) ?? null; }
  setAttribute(name, value) { this.attributes.set(name, String(value)); }
  removeAttribute(name) { this.attributes.delete(name); }
}

class Form extends Element {
  submitListeners = new Set();

  addEventListener(type, listener) {
    assert.equal(type, 'submit');
    this.submitListeners.add(listener);
  }

  removeEventListener(type, listener) {
    assert.equal(type, 'submit');
    this.submitListeners.delete(listener);
  }

  agentSubmit(fields) {
    assert.equal(this.submitListeners.size, 1, 'expected one active submit listener');
    this.__webbitFields = Object.entries(fields);
    let prevented = false;
    let response;
    const event = {
      agentInvoked: true,
      preventDefault() { prevented = true; },
      respondWith(result) {
        assert.equal(response, undefined, 'submit must respond only once');
        response = result;
      },
    };
    for (const listener of this.submitListeners) listener(event);
    assert.ok(prevented && response, 'expected agent submit interception and respondWith');
    return response;
  }
}

class Results extends Element {
  html = '';
  forms = new Map();

  get innerHTML() { return this.html; }

  set innerHTML(html) {
    this.html = html;
    this.forms.clear();
    // Read the rendered form attributes and allocate fresh nodes for each replacement.
    for (const [, raw] of html.matchAll(/<form\b([^>]*)>/gi)) {
      const attrs = Array.from(raw.matchAll(/([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g),
        ([, name, double, single]) => [name, decodeHtml(double ?? single)]);
      const form = new Form(attrs);
      const op = form.getAttribute('data-webbit-op');
      if (op) this.forms.set(`form[data-webbit-op='${op}']`, form);
    }
  }

  querySelector(selector) { return this.forms.get(selector) ?? null; }
}

const results = new Results([
  ['data-items', JSON.stringify({ items: [initial] })],
  ['data-query', ''],
  ['data-selected', ''],
  ['data-csrf', 'synthetic'],
]);
const listForm = new Form([['data-webbit-op', 'issues_list'], ['action', '/']]);
const tools = new Map();
globalThis.document = {
  querySelector(selector) {
    if (selector === '#issue-results') return results;
    if (selector === listSelector) return listForm;
    return results.querySelector(selector);
  },
  modelContext: {
    registerTool(tool, { signal }) {
      assert.ok(!tools.has(tool.name), `duplicate tool ${tool.name}`);
      tools.set(tool.name, tool);
      signal.addEventListener('abort', () => tools.delete(tool.name), { once: true });
    },
  },
};
globalThis.FormData = undefined; // Exercise the browser bridge's __webbitFields fallback.
globalThis.location = new URL('/', origin);
globalThis.history = {
  replaceState(_state, _unused, url) {
    globalThis.location = new URL(url, globalThis.location);
  },
};

const requests = [];
let resolveOpenQuery;
const json = (value) => ({ status: 200, text: async () => JSON.stringify(value) });
globalThis.fetch = (target, { method, headers, body }) => {
  const url = new URL(target, origin);
  requests.push({ url, method, headers: new Headers(headers), body });
  if (url.origin === origin && method === 'GET' && url.pathname === '/issues') {
    switch (url.searchParams.get('status')) {
      case 'open': return new Promise((resolve) => { resolveOpenQuery = resolve; });
      case 'closed': return Promise.resolve(json({ items: [closed] }));
    }
  }
  if (url.origin === origin && method === 'PATCH' && url.pathname === '/issues/ISS-2') {
    const title = JSON.parse(body).title;
    if (title === renamed.title) return Promise.resolve(json(renamed));
    if (title === renamedAgain.title) return Promise.resolve(json(renamedAgain));
  }
  throw new Error(`Unexpected offline request: ${method} ${url.href}`);
};

function execute(name, args) {
  const tool = tools.get(name);
  assert.ok(tool, `expected registered tool ${name}`);
  return tool.execute(args);
}

const summary = () => execute('issues_ui_summary', {});
const renameForm = () => document.querySelector(renameSelector);
async function select(id) {
  const result = await execute('issues_select', { id });
  assert.notEqual(result?.isError, true, JSON.stringify(result));
  assert.equal((await summary()).selected_id, id);
  assert.equal(location.searchParams.get('selected'), id);
  const form = renameForm();
  assert.ok(form, `expected rename form for ${id}`);
  assert.equal(new URL(form.getAttribute('action'), origin).pathname, `/ui/issues/${id}/rename`);
  assert.equal(form.submitListeners.size, 1);
  return form;
}

await import(pathToFileURL(resolve(bundle)).href);

assert.equal((await summary()).selected_id ?? null, null);
assert.equal(renameForm(), null);
const oldRename = await select(initial.id);

const olderQuery = listForm.agentSubmit({ status: 'open' });
assert.equal(oldRename.submitListeners.size, 0, 'old listener must retire before fetch settles');
assert.equal(renameForm(), null);
assert.deepEqual((await summary()).visible_ids, []);
const latest = await listForm.agentSubmit({ status: 'closed' });
assert.deepEqual(latest, { items: [closed] });
assert.equal(location.searchParams.get('status'), 'closed');
assert.equal((await summary()).selected_id ?? null, null);
assert.equal(renameForm(), null);
assert.deepEqual((await summary()).visible_ids, [closed.id]);

const hiddenSelection = await execute('issues_select', { id: initial.id });
assert.equal(hiddenSelection?.isError, true, 'must reject selecting a filtered-out issue');
assert.equal((await summary()).selected_id ?? null, null);
assert.equal(renameForm(), null);
await select(closed.id);

assert.equal(typeof resolveOpenQuery, 'function', 'older query must be in flight');
resolveOpenQuery(json({ items: [initial] }));
await olderQuery;
assert.equal(location.searchParams.get('status'), 'closed');
assert.equal((await summary()).selected_id, closed.id);
assert.equal(renameForm()?.getAttribute('action'), '/ui/issues/ISS-2/rename?revision=1&status=closed&limit=20');

assert.deepEqual(await renameForm().agentSubmit({ title: renamed.title }), renamed);
assert.ok(decodeHtml(results.innerHTML).includes(renamed.title), 'updated title is missing');
assert.ok(!results.innerHTML.includes('<em>'), 'issue title must be HTML-escaped');
assert.equal((await summary()).selected_id, closed.id);
assert.equal((await summary()).selected_revision, 2);
assert.equal(oldRename.getAttribute('toolname'), null);

// A second rename proves the browser uses the returned revision for its next key.
assert.deepEqual(await renameForm().agentSubmit({ title: renamedAgain.title }), renamedAgain);
const writes = requests.filter(({ method }) => method !== 'GET');
assert.ok(writes.every(({ headers }) => headers.get('x-csrf-token') === 'synthetic'));
assert.deepEqual(writes.map(({ method, url, headers, body }) => [
  method, url.pathname, headers.get('idempotency-key'), JSON.parse(body).title,
]), [
  ['PATCH', '/issues/ISS-2', 'issues-rename-ISS-2-r1', renamed.title],
  ['PATCH', '/issues/ISS-2', 'issues-rename-ISS-2-r2', renamedAgain.title],
]);

const invalid = await listForm.agentSubmit({ status: 'closed', limit: '0' });
assert.equal(invalid.isError, true);
assert.equal(renameForm(), null);
assert.equal((await summary()).selected_id, null);
assert.equal(location.searchParams.has('selected'), false);

console.log('Verified compiled workbench selection, filtering, and rename offline.');
