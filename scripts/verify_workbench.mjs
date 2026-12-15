import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import test from 'node:test';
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
const updatedOriginal = { ...initial, title: 'Original issue revised', revision: 2 };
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

  insertAdjacentHTML(position, markup) {
    assert.equal(position, 'beforebegin');
    // Append without re-parsing, so the editor node and its draft survive.
    results.html += markup;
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

// Models the HTML dirty value flag: once anything assigns `value`, refreshing
// `defaultValue` no longer moves what the field would submit.
class Input {
  #dirty = false;
  #value = '';

  constructor(defaultValue) { this.defaultValue = defaultValue; }

  get value() { return this.#dirty ? this.#value : this.defaultValue; }

  set value(next) { this.#dirty = true; this.#value = String(next); }
}

function attachInput(form, defaultValue) {
  const input = new Input(defaultValue);
  form.elements = { namedItem: name => (name === 'title' ? input : null) };
  return input;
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

  get firstElementChild() {
    const first = this.html.match(/^\s*<section\b[\s\S]*?<\/section>/i)?.[0];
    if (!first) return null;
    const root = this;
    return {
      get outerHTML() { return first; },
      set outerHTML(markup) { root.html = markup + root.html.slice(first.length); },
    };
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
const listAlert = { textContent: '' };
listForm.querySelector = selector => selector === '.webbit-form-alert' ? listAlert : null;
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
let resolveOriginalRename;
const json = (value, status = 200) => ({ status, text: async () => JSON.stringify(value) });
// Every write states the revision it read, so a stale one is a conflict.
const conflict = (id, expected, actual) => json({
  status: 409,
  code: 'revision_conflict',
  detail: `issue '${id}' changed to revision ${actual} after revision ${expected}`,
  pointer: '/expected_revision',
}, 409);
const keyPattern = /^issues-rename-[0-9a-zA-Z-]+$/;
const renameKeys = () => requests
  .filter(({ method, url }) => method === 'PATCH' && url.pathname.startsWith('/issues/'))
  .map(({ headers }) => headers.get('idempotency-key'));
// A form's revision and replay key ride in its action, never in its controls.
function renameAction(form) {
  const url = new URL(form.getAttribute('action'), origin);
  const key = url.searchParams.get('key');
  url.searchParams.delete('key');
  return { key, href: `${url.pathname}${url.search}` };
}
globalThis.fetch = (target, { method, headers, body }) => {
  const url = new URL(target, origin);
  requests.push({ url, method, headers: new Headers(headers), body });
  if (url.origin === origin && method === 'GET' && url.pathname === '/issues') {
    switch (url.searchParams.get('status')) {
      case 'open': return new Promise((resolve) => { resolveOpenQuery = resolve; });
      case 'closed': return Promise.resolve(json({ items: [closed] }));
      case null: return Promise.resolve(json({ items: [initial, closed] }));
    }
  }
  if (url.origin === origin && method === 'PATCH' && url.pathname === '/issues/ISS-2') {
    const { title, expected_revision: expected } = JSON.parse(body);
    if (title === renamed.title) {
      return Promise.resolve(expected === 1 ? json(renamed) : conflict('ISS-2', expected, 2));
    }
    if (title === renamedAgain.title) {
      return Promise.resolve(expected === 2 ? json(renamedAgain) : conflict('ISS-2', expected, 3));
    }
  }
  if (url.origin === origin && method === 'PATCH' && url.pathname === '/issues/ISS-1') {
    const { title, expected_revision: expected } = JSON.parse(body);
    if (title === updatedOriginal.title && expected === 1) {
      return new Promise((resolve) => { resolveOriginalRename = resolve; });
    }
    if (expected !== 2) return Promise.resolve(conflict('ISS-1', expected, 2));
    return Promise.resolve(json({ ...updatedOriginal, title, revision: 3 }));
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
  assert.ok(renameAction(form).key, `expected a replay key in the action for ${id}`);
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
assert.equal(renameAction(renameForm()).href, '/ui/issues/ISS-2/rename?revision=1&status=closed&limit=20');

const submittedForm = renameForm();
assert.deepEqual(await submittedForm.agentSubmit({ title: renamed.title }), renamed);
assert.strictEqual(renameForm(), submittedForm, 'a successful rename must keep the editor node');
assert.equal(new URL(submittedForm.getAttribute('action'), origin).searchParams.get('revision'), '2');
assert.equal((await summary()).pinned_revision, 2, 'a saved editor follows its own receipt');
assert.ok(decodeHtml(results.innerHTML).includes(renamed.title), 'updated title is missing');
assert.ok(!results.innerHTML.includes('<em>'), 'issue title must be HTML-escaped');
assert.equal((await summary()).selected_id, closed.id);
assert.equal((await summary()).selected_revision, 2);
assert.equal(oldRename.getAttribute('toolname'), null);

// A second rename proves the browser uses the returned revision for its next key.
assert.deepEqual(await renameForm().agentSubmit({ title: renamedAgain.title }), renamedAgain);
const writes = requests.filter(({ method }) => method !== 'GET');
assert.ok(writes.every(({ headers }) => headers.get('x-csrf-token') === 'synthetic'));
assert.deepEqual(writes.map(({ method, url, body }) => [
  method, url.pathname, JSON.parse(body).title, JSON.parse(body).expected_revision,
]), [
  ['PATCH', '/issues/ISS-2', renamed.title, 1],
  ['PATCH', '/issues/ISS-2', renamedAgain.title, 2],
]);
assert.ok(renameKeys().every((key) => keyPattern.test(key)), 'every write carries a replay key');

const invalid = await listForm.agentSubmit({ status: 'closed', limit: '0' });
assert.equal(invalid.isError, true);
assert.equal(renameForm(), null);
assert.equal((await summary()).selected_id, null);
assert.equal(location.searchParams.has('selected'), false);

await test('a late valid query cannot clear a newer invalid filter error', async () => {
  const pending = listForm.agentSubmit({ status: 'open' });
  const result = await listForm.agentSubmit({ status: 'closed', limit: '0' });
  const errorMarkup = results.innerHTML;
  const latestMessage = listAlert.textContent;
  assert.ok(latestMessage);
  resolveOpenQuery(json({ items: [initial] }));
  await pending;

  assert.equal(result.isError, true);
  assert.equal(listAlert.textContent, latestMessage, 'stale fetch erased current form errors');
  assert.match(errorMarkup, /role=["']alert["']/, 'invalid filter must render an error');
  assert.doesNotMatch(errorMarkup, /No issues to display\./);
  assert.equal(results.innerHTML, errorMarkup, 'late results must leave the error visible');
  assert.deepEqual((await summary()).visible_ids, []);
});

await test('a late rename refreshes its row without replacing another issue draft', async () => {
  assert.deepEqual(await listForm.agentSubmit({}), { items: [initial, closed] });
  const originalForm = await select(initial.id);
  const pending = originalForm.agentSubmit({ title: updatedOriginal.title });
  const activeForm = await select(closed.id);
  const draft = [['title', 'Unsaved changes for ISS-2']];
  activeForm.__webbitFields = draft.map((field) => [...field]);
  resolveOriginalRename(json(updatedOriginal));
  assert.deepEqual(await pending, updatedOriginal);

  assert.equal((await summary()).selected_id, closed.id);
  assert.equal(location.searchParams.get('selected'), closed.id);
  assert.strictEqual(renameForm(), activeForm);
  assert.deepEqual(activeForm.__webbitFields, draft);
  const row = results.innerHTML.match(/<li[^>]*data-issue-id="ISS-1"[^>]*>[\s\S]*?<\/li>/)?.[0];
  assert.ok(row, 'expected the original issue row');
  assert.ok(decodeHtml(row).includes(updatedOriginal.title), 'late success must refresh the row title');
  assert.match(row, /revision 2\b/);

  assert.strictEqual(await select(closed.id), activeForm, 'reselecting the active issue must preserve its form');
  assert.deepEqual(activeForm.__webbitFields, draft);
  const refreshed = await select(initial.id);
  assert.equal((await summary()).selected_revision, 2);
  await refreshed.agentSubmit({ title: 'Original issue revised again' });
  const write = requests.at(-1);
  assert.equal(write.url.pathname, '/issues/ISS-1');
  assert.equal(JSON.parse(write.body).expected_revision, 2);
});

await test('a late list snapshot cannot undo a rename receipt or switch the selection', async () => {
  await listForm.agentSubmit({});
  const pending = (await select(initial.id)).agentSubmit({ title: updatedOriginal.title });
  const pendingSearch = listForm.agentSubmit({ status: 'open' });
  assert.match(results.innerHTML, /Searching issues/);
  resolveOriginalRename(json(updatedOriginal));
  await pending;
  assert.equal(renameForm(), null);
  resolveOpenQuery(json({ items: [initial] }));
  await pendingSearch;
  assert.equal((await summary()).selected_id, null);
  await select(initial.id);
  assert.equal((await summary()).selected_revision, updatedOriginal.revision);
});

await test('a same-issue receipt freezes an unsaved draft at its starting revision', async () => {
  await listForm.agentSubmit({});
  const form = await select(initial.id);
  const frozen = form.getAttribute('action');
  const pending = form.agentSubmit({ title: updatedOriginal.title });
  const draft = 'Title edited while the rename is in flight';
  form.__webbitFields = [['title', draft]];

  resolveOriginalRename(json(updatedOriginal));
  assert.deepEqual(await pending, updatedOriginal);
  assert.strictEqual(renameForm(), form);
  assert.deepEqual(form.__webbitFields, [['title', draft]]);
  // The draft was typed against revision 1 and is never rebased onto a newer
  // one behind the author's back, so its submit earns a conflict they can see.
  assert.equal(form.getAttribute('action'), frozen);
  assert.equal((await summary()).pinned_revision, 1);
  assert.equal((await summary()).selected_revision, 2);
  assert.equal(results.getAttribute('data-pinned-revision'), '1');
  assert.match(results.innerHTML, /class="webbit-remote-update"/);
  assert.match(decodeHtml(results.innerHTML), /now revision 2/);
  assert.ok(!results.innerHTML.includes('<em>'), 'the notice must be HTML-escaped');

  const rejected = await form.agentSubmit({ title: draft });
  assert.equal(rejected.isError, true);
  assert.equal(rejected.fault.code, 'revision_conflict');
  const write = requests.at(-1);
  assert.equal(write.url.pathname, '/issues/ISS-1');
  assert.equal(JSON.parse(write.body).expected_revision, 1);

  // Reselecting the same issue keeps the draft and its frozen revision: only a
  // reload or a fresh search rebuilds the editor from the newer title.
  assert.strictEqual(await select(initial.id), form);
  assert.equal((await summary()).pinned_revision, 1);
  assert.deepEqual(form.__webbitFields, [['title', draft]]);
});

await test('an advanced rename form never keeps text older than its revision', async () => {
  await listForm.agentSubmit({});
  const form = await select(initial.id);
  const input = attachInput(form, initial.title);
  // Typed, then typed back: the field is dirty but reads as the opening title.
  input.value = 'Typed while the agent was writing';
  input.value = initial.title;

  const pending = form.agentSubmit({ title: updatedOriginal.title });
  resolveOriginalRename(json(updatedOriginal));
  assert.deepEqual(await pending, updatedOriginal);

  // Either the form stays at the revision its text was written against, or its
  // text is the receipt's. A form at revision 2 still holding revision 1's text
  // would submit that text as if its author had read revision 2.
  const advanced = renameAction(form).href.includes('revision=2');
  assert.ok(advanced || input.value === initial.title);
  if (advanced) assert.equal(input.value, updatedOriginal.title);
  assert.equal((await summary()).pinned_revision, advanced ? 2 : 1);
  assert.equal(results.getAttribute('data-pinned-revision'), null);
});

await test('a receipt that only trims the submitted title is not a remote update', async () => {
  await listForm.agentSubmit({});
  const form = await select(initial.id);
  const spaced = `  ${updatedOriginal.title}  `;

  const pending = form.agentSubmit({ title: spaced });
  // The schema trims `title`, so the write and its receipt carry no spaces.
  assert.equal(JSON.parse(requests.at(-1).body).title, updatedOriginal.title);
  resolveOriginalRename(json(updatedOriginal));
  assert.deepEqual(await pending, updatedOriginal);

  assert.doesNotMatch(results.innerHTML, /class="webbit-remote-update"/);
  assert.equal((await summary()).pinned_revision, 2, 'trimming is not another writer');
  assert.deepEqual(form.__webbitFields, [['title', updatedOriginal.title]]);
  const next = await form.agentSubmit({ title: 'Original issue revised again' });
  assert.notEqual(next?.isError, true, JSON.stringify(next));
  assert.equal(JSON.parse(requests.at(-1).body).expected_revision, 2);
});

await test('a rename conflict leaves the selection and its draft intact', async () => {
  await listForm.agentSubmit({});
  const form = await select(initial.id);
  const before = await summary();
  const action = form.getAttribute('action');
  const draft = 'Stale browser draft';

  const result = await form.agentSubmit({ title: draft });
  assert.equal(result.isError, true);
  assert.equal(result.fault.code, 'revision_conflict');
  assert.deepEqual(await summary(), before);
  assert.equal(location.searchParams.get('selected'), initial.id);
  assert.strictEqual(renameForm(), form);
  assert.deepEqual(form.__webbitFields, [['title', draft]]);
  assert.equal(form.getAttribute('action'), action);
});

await test('no two rename submissions ever share a replay key', async () => {
  const keys = renameKeys();
  assert.ok(keys.length >= 6, `expected several writes, saw ${keys.length}`);
  assert.ok(keys.every((key) => keyPattern.test(key)), 'every write carries a replay key');
  assert.equal(new Set(keys).size, keys.length,
    'a key derived from (id, revision) would collide across submissions');
});
