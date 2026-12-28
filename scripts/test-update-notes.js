#!/usr/bin/env node
// Checks that the two LuCI views of the updater never hand text to the page
// as HTML: the release notes come from GitHub and are not covered by the
// release signature, and LuCI's E() parses a bare string child as HTML.
//
//   node scripts/test-update-notes.js
//
// Both views are loaded the way LuCI loads them (a function body that returns
// the class), with stand-ins for view, rpc, ui and poll. E() follows
// dom.append of luci.js: an array, a node or a function is appended, anything
// else is assigned to innerHTML, and that is what must not happen.

'use strict';

const fs = require('fs');
const path = require('path');

const DIR = path.join(__dirname, '..', 'awg-feed/luci-app-be7000-update/htdocs/luci-static/resources/view');

String.prototype.format = function() {
	let i = 0;
	const a = arguments;
	return this.replace(/%(\.\d+)?[sdf]/g, () => String(a[i++]));
};

let failed = 0;
function check(cond, what) {
	if (!cond) {
		failed++;
		console.log('FAIL: ' + what);
	}
}

// every string that would have been parsed as HTML
let sinks = [];

function E(tag, attrs, children) {
	const node = { tag, attrs: attrs || {}, kids: [], textContent: '' };
	// E(tag, children) without attributes
	if (Array.isArray(attrs) || typeof attrs === 'string') {
		children = attrs;
		node.attrs = {};
	}
	if (Array.isArray(children))
		children.forEach(c => { if (c !== null && c !== undefined) node.kids.push((typeof c === 'object') ? c : { text: String(c) }); });
	else if (children && typeof children === 'object')
		node.kids.push(children);
	else if (children !== null && children !== undefined && children !== '')
		sinks.push(tag + ' <= ' + children);
	return node;
}

function texts(node, out) {
	out = out || [];
	if (!node)
		return out;
	if (node.text !== undefined)
		out.push(node.text);
	(node.kids || []).forEach(k => texts(k, out));
	return out;
}

function find(node, tag, out) {
	out = out || [];
	if (!node)
		return out;
	if (node.tag === tag)
		out.push(node);
	(node.kids || []).forEach(k => find(k, tag, out));
	return out;
}

function load(file, lang, answers) {
	const src = fs.readFileSync(path.join(DIR, file), 'utf8');
	const ext = { extend: o => o };
	const rpc = { declare: d => () => Promise.resolve(answers[d.method]) };
	const ui = {
		notes: [],
		createHandlerFn: (self, name) => self[name].bind(self),
		showModal: () => {},
		hideModal: () => {},
		addNotification: (t, node) => ui.notes.push(node)
	};
	const document = { documentElement: { lang }, getElementById: () => null };
	const L = { url: p => '/cgi-bin/luci/' + p, resolveDefault: (p, d) => Promise.resolve(p).catch(() => d) };
	const cls = new Function('view', 'baseclass', 'rpc', 'ui', 'poll', 'E', '_', 'L', 'document', 'window', 'confirm', src)(
		ext, ext, rpc, ui, { add: () => {} }, E, s => s, L, document, { setTimeout: () => {} }, () => true);
	cls.ui = ui;
	return cls;
}

const EVIL = '<img src=x onerror=alert(1)>';
const BODY = [
	'MiWRT 9.9.9',
	'- Faster Wi-Fi, see `' + EVIL + '`',
	'- **<svg onload=alert(2)>** and [<b>x</b>](https://example.org/a) ' + EVIL,
	'## Heading ' + EVIL,
	'A paragraph, with `code`, **bold** and a [link](https://example.org/b).'
].join('\n\n');

function status(avail) {
	return {
		ok: true,
		installed: { version: '1.0.0' + EVIL, tag: 'v1.0.0' + EVIL, date: 'no date ' + EVIL, device: 'x', tag_prefix: 'v' },
		downloaded: false,
		autocheck: true,
		latest: {
			tag: 'v9.9.9', latest: '9.9.9' + EVIL, name: EVIL, published_at: 'not a date ' + EVIL,
			body: BODY, image_size: 31457280, available: avail
		}
	};
}

(async function() {
	for (const lang of [ 'en', 'ru', 'zh' ]) {
		// --- the Build update page ---
		const page = load('be7000-update/update.js', lang, { download_start: {}, download_status: { running: false, ok: false, error: EVIL } });
		for (const st of [ status(1), status(0), { ok: true, installed: {}, latest: null }, { ok: false }, null ]) {
			sinks = [];
			const dom = page.render(st);
			check(sinks.length === 0, lang + ': the update page parses text as HTML: ' + sinks.join(' | '));
			check(dom && dom.tag === 'div', lang + ': the update page draws nothing');
		}

		sinks = [];
		const dom = page.render(status(1));
		const all = texts(dom).join('\n');
		check(all.includes(EVIL), lang + ': the text of the release is not shown as it is');
		check(find(dom, 'code').some(n => texts(n).join('') === EVIL), lang + ': `code` of the notes is missing');
		check(find(dom, 'strong').some(n => texts(n).join('') === '<svg onload=alert(2)>'), lang + ': **bold** of the notes is missing');
		const links = find(dom, 'a');
		check(links.some(n => n.attrs.href === 'https://example.org/a' && texts(n).join('') === '<b>x</b>'), lang + ': the link of the notes is missing');
		check(links.every(n => /^https?:\/\//.test(n.attrs.href)), lang + ': a link that is not http(s)');
		check(find(dom, 'button').length === 2, lang + ': the install button is missing');

		// the error of a failed download, and the texts of the dialog
		sinks = [];
		await page.apply({ target: {} }, status(1));
		await new Promise(r => setImmediate(r));
		check(sinks.length === 0, lang + ': the install dialog parses text as HTML: ' + sinks.join(' | '));
		check(page.ui.notes.length === 1 && texts(page.ui.notes[0]).join('') === EVIL, lang + ': the error of a download is not shown as text');

		// --- the block on Status, Overview ---
		const block = load('status/include/04_be7000_update.js', lang, {});
		sinks = [];
		const b = block.render(status(1));
		check(sinks.length === 0, lang + ': the overview block parses text as HTML: ' + sinks.join(' | '));
		check(b && texts(b).join('\n').includes('9.9.9' + EVIL), lang + ': the overview block does not show the version');
		check(block.render(status(0)) === null, lang + ': the overview block shows without an update');
	}

	console.log(failed ? failed + ' check(s) failed' : 'update pages, text as text: OK');
	process.exit(failed ? 1 : 0);
})();
