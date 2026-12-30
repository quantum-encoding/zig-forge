const say = (what, how) => {
  const li = document.createElement('li');
  li.textContent = what + ' ' + how;
  document.getElementById('list').append(li);
};
say('script', 'ran');
addEventListener('error', (e) => { if (e.message) say('message', e.message); });
fetch('data.json').then((r) => r.text()).then((t) => say('fetch', t.trim()), () => say('fetch', 'refused'));
fetch('').then((r) => say('itself', r.status), () => say('itself', 'refused'));
const x = new XMLHttpRequest();
x.onload = () => say('request', x.responseText.trim());
x.onerror = () => say('request', 'refused');
x.open('GET', 'data.json');
x.send();
addEventListener('load', () => {
  try {
    say('rules', document.styleSheets[0].cssRules.length);
  } catch (e) {
    say('rules', e.name);
  }
  say('styled', getComputedStyle(document.querySelector('h1')).color);
});
import('./data.json', { with: { type: 'json' } }).then((m) => say('json', m.default.word), () => say('json', 'refused'));
import('./notes.txt', { with: { type: 'text' } }).then((m) => say('text', m.default.trim()), () => say('text', 'refused'));
import('./word.js', { with: { type: 'text' } }).then((m) => say('code', m.default.trim()), () => say('code', 'refused'));
