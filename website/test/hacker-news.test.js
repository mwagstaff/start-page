import assert from 'node:assert/strict';
import test from 'node:test';
import { createHackerNewsReader } from '../lib/hacker-news.js';
import { buildCards } from '../public/stories.js';

test('a 30-item front page fills a 100-story card, including after a failed page refresh', async () => {
  const story = id => ({ title: 'Story ' + id, link: 'https://example.org/' + id });
  const first = Array.from({ length: 30 }, (_, i) => story(i + 1));
  let fail = false;
  const read = createHackerNewsReader({ log: { warn() {} }, request: async url => {
    const page = Number(new URL(url).searchParams.get('p'));
    if (fail && page === 2) return new Response(null, { status: 503 });
    // One story overlaps at the boundary of each page as the ranking changes.
    const rows = Array.from({ length: 30 }, (_, i) => {
      const id = (page - 1) * 29 + i + 1;
      return `<tr class="athing" id="${id}"><td class="titleline"><a href="${story(id).link}">${story(id).title}</a></td></tr>
        <tr><td class="subline"><span class="score">15 points</span><span class="age" title="2026-12-01T11:00:09"></span><a>4 comments</a></td></tr>`;
    }).join('');
    return new Response('<table>' + rows + '</table>');
  } });
  for (const failedRefresh of [false, true]) {
    fail = failedRefresh;
    const items = await read(first);
    const widget = { sources: [{ name: 'Hacker News', items }] };
    const [card] = buildCards({ hn: widget }, [{ id: 'hn' }]);
    assert.deepEqual(card.items.map(item => item.link), Array.from({ length: 100 }, (_, i) => story(i + 1).link));
    assert.equal(items[30].commentsUrl, 'https://news.ycombinator.com/item?id=31');
    assert.equal(items[30].comments, 4);
    assert.equal(items[30].points, 15);
  }
});
