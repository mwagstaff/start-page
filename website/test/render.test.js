import { test } from 'node:test';
import assert from 'node:assert/strict';
import { renderWidget } from '../public/cards.js';
import { relativeTime, renderPage } from '../lib/render.js';

const now = Date.parse('2026-10-29T12:00:00Z');

test('relative times read as minutes, hours, days, then a date', () => {
  assert.equal(relativeTime('2026-10-29T11:55:00Z', now), '5m');
  assert.equal(relativeTime('2026-10-29T09:00:00Z', now), '3h');
  assert.equal(relativeTime('2026-10-27T12:00:00Z', now), '2d');
  assert.equal(relativeTime('2026-10-01T12:00:00Z', now), '1 Oct');
  assert.equal(relativeTime(null, now), '');
});

test('escapes feed text and shows failed sources', () => {
  const html = renderPage({
    now,
    tabs: [{ id: 'home', label: 'Home' }],
    activeTab: { id: 'home' },
    widgets: [{
      id: 'tech',
      title: 'Tech',
      link: null,
      thumbnails: false,
      merged: true,
      failedSources: ['The Register'],
      items: [{ title: '<script>alert(1)</script>', link: 'https://example.com/?a=1&b="2"', date: '2026-10-29T11:00:00Z', source: 'Ars' }],
    }],
  });
  assert.match(html, /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
  assert.doesNotMatch(html, /<script>alert/);
  assert.match(html, /href="https:\/\/example\.com\/\?a=1&amp;b=&quot;2&quot;"/);
  assert.match(html, /The Register unavailable/);
  assert.match(html, /<span class="source">Ars<\/span>/);
});

test('shows an empty state when every source failed', () => {
  const html = renderPage({
    now,
    tabs: [{ id: 'home', label: 'Home' }],
    activeTab: { id: 'home' },
    widgets: [{ id: 'hn', title: 'Hacker News', link: null, thumbnails: false, merged: false, failedSources: ['Hacker News'], items: [] }],
  });
  assert.match(html, /Couldn't load this feed/);
});

test('the page carries its version, Customise button, the setup bar\'s place, and an import map', () => {
  const widgets = [{ id: 'hn', title: 'HN', link: null, thumbnails: false, merged: false, failedSources: [], items: [] }];
  const html = renderPage({ tabs: [{ id: 'home', label: 'Home', widgets: ['hn'] }], activeTab: { id: 'home' }, widgets, version: 'abc123', versions: { 'page.js': 'h1', 'cards.js': 'h2' } });
  assert.match(html, /data-tab="home" data-version="abc123"/);
  assert.doesNotMatch(html, /class="refresh"|class="history-open/);
  assert.match(html, /<button class="customise-open" type="button"[^>]* aria-controls="setup-bar" hidden>.*<span>Customise<\/span><\/button>/);
  assert.match(html, /<div class="setup-bar-wrap wrap" id="setup-bar" hidden><\/div>\s*<nav class="fixture-strip"[^>]* hidden><\/nav>\s*<main class="wrap grid" id="stories" tabindex="-1">/);
  assert.match(html, /<form class="search" action="https:\/\/www\.google\.com\/search" method="get" target="_blank" rel="noopener" role="search">\s*<input type="search" name="q"/);
  assert.match(html, /<script type="importmap">\{"imports":\{"\/static\/page\.js":"\/static\/page\.js\?v=h1","\/static\/cards\.js":"\/static\/cards\.js\?v=h2"\}\}<\/script>/);
  assert.match(html, /src="\/static\/page\.js\?v=h1"/);
  assert.match(html, /localStorage\.getItem\("start-page:settings"\)\)/);
  assert.match(html, /settings\?\.tabs\?\.\["home"\]/);
  assert.match(html, /<script type="module" src="\/static\/setup-bar\.js">/);
  assert.match(html, /<script type="module" src="\/static\/keyboard\.js">/);
  assert.match(html, /class="skip-stories" href="#stories"/);
  assert.doesNotMatch(html, /class="keyboard-open"|Keyboard on/);
  assert.doesNotMatch(html, /autofocus/); // Keyboard mode must not steal focus on load.
  assert.doesNotMatch(html, /class="date"/);
  assert.doesNotMatch(html, /Keyboard navigation \(\/\)/);
  assert.match(html, /settings\.welcome === true\)\) root\.classList\.add\('setup-pending'\)/);
});

test('mobile cards show 100 stories by default and honour a lower per-card limit', () => {
  const items = Array.from({ length: 116 }, (_, i) => ({ title: String(i), link: `https://example.com/${i}` }));
  const widget = { id: 'news', title: 'News', failedSources: [], items };
  for (const [limit, expected] of [[undefined, 100], [14, 14]]) {
    const html = renderWidget(widget, now, limit);
    assert.equal((html.match(/<li class="item/g) ?? []).length, items.length);
    assert.equal((html.match(/mobile-overflow/g) ?? []).length, items.length - expected);
  }
});

test('only confirmed pending summaries show a spinner when cards are drawn', () => {
  const item = { title: 'Football story', link: 'https://example.com/match' };
  const card = { id: 'football', title: 'Football', failedSources: [] };
  for (const state of [undefined, 'pending', 'ready', 'unavailable']) {
    const html = renderWidget({ ...card, items: [{ ...item, summaryState: state }] }, now);
    const button = html.match(/<button type="button" class="summary-link"[^>]*>/)[0];
    assert.ok(button.includes(`data-state="${state ?? 'checking'}"`));
    assert.equal(button.includes('disabled'), state !== 'ready');
  }
});
