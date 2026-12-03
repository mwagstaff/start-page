import { parseHTML } from 'linkedom';
import { httpUrl, USER_AGENT } from './feeds.js';
import { DEFAULT_LIMIT, storyKeys } from '../public/stories.js';

const origin = 'https://news.ycombinator.com';

function rankedStories(html) {
  const { document } = parseHTML(html);
  const items = [];
  for (const row of document.querySelectorAll('tr.athing[id]')) {
    const headline = row.querySelector('.titleline > a');
    const link = httpUrl(headline?.getAttribute('href'), origin);
    const title = headline?.textContent.trim();
    if (!title || !link || !/^\d+$/.test(row.id)) continue;
    const metadata = row.nextElementSibling;
    const age = metadata?.querySelector('.age')?.getAttribute('title') ?? '';
    const timestamp = Date.parse(age.split(' ')[0] + 'Z');
    const comments = metadata?.querySelector('.subline > a:last-child')?.textContent;
    items.push({
      title, link, image: null, date: Number.isFinite(timestamp) ? new Date(timestamp).toISOString() : null,
      points: Number.parseInt(metadata?.querySelector('.score')?.textContent, 10) || null,
      comments: comments === 'discuss' ? 0 : Number.parseInt(comments, 10) || null,
      commentsUrl: origin + '/item?id=' + row.id,
    });
  }
  return items;
}

// HNRSS's frontpage is one page even when count=100. Keep its rich metadata
// first, then follow the same ranking onto pages two through four.
export function createHackerNewsReader({ request = fetch, log = console } = {}) {
  const previous = new Map();
  async function page(number) {
    try {
      const response = await request(origin + '/news?p=' + number, {
        headers: { 'User-Agent': USER_AGENT }, signal: AbortSignal.timeout(8000),
      });
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const items = rankedStories(await response.text());
      if (!items.length) throw new Error('No ranked stories');
      previous.set(number, items);
      return items;
    } catch (error) {
      log.warn('Hacker News page ' + number + ': ' + error.message);
      return previous.get(number) ?? [];
    }
  }
  return async first => {
    if (first.length >= DEFAULT_LIMIT) return first;
    const pages = await Promise.all([2, 3, 4].map(page));
    const seen = new Set();
    return [first, ...pages].flat().filter(item => {
      const keys = storyKeys(item);
      if (keys.some(key => seen.has(key))) return false;
      for (const key of keys) seen.add(key);
      return true;
    });
  };
}
