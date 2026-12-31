const $ = id => document.getElementById(id);
const labels = [...document.querySelectorAll('[data-zh]')];
labels.forEach(el => el.dataset.en = el.innerHTML);
let lang = location.hash === '#zh' || navigator.language.startsWith('zh') ? 'zh' : 'en';
function render() {
  document.documentElement.lang = lang === 'zh' ? 'zh-CN' : 'en';
  labels.forEach(el => el.innerHTML = el.dataset[lang]);
  $('lang').textContent = lang === 'en' ? '中文' : 'EN';
}
$('lang').onclick = () => { lang = lang === 'en' ? 'zh' : 'en'; render(); };
render();
$('copy').onclick = async () => {
  try {
    await navigator.clipboard.writeText($('cmd').textContent);
    $('copy').textContent = lang === 'zh' ? '已复制' : 'Copied';
  } catch {
    const range = document.createRange();
    range.selectNodeContents($('cmd'));
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    $('copy').textContent = 'Ctrl / ⌘ + C';
  }
  setTimeout(() => $('copy').textContent = $('copy').dataset[lang], 2000);
};

// Each projected tile is one column segment.
const tiles = [];
for (let z = 2; z >= 0; z--) {
  for (let x = 0; x < 8; x++) for (let y = 0; y < 8; y++) {
    const lit = z === 0 ? [1,2,5].includes(x) : z === 1 ? x === 1 || x === 5 : x === 5;
    const fill = lit ? '#c1fa75' : 'url(#face)';
    tiles.push(`<g transform="translate(${(x-y)*24} ${(x+y)*12+z*93})" stroke="#0b231c" stroke-width="1.5" stroke-linejoin="round">
      <path d="M-24 12v24l24 12V24Z" fill="${lit?'#73b952':'#1b453a'}"/>
      <path d="M24 12v24L0 48V24Z" fill="${lit?'#488244':'#132f29'}"/>
      <path d="M0 0 24 12 0 24 -24 12Z" fill="${fill}"/></g>`);
  }
}
$('plates').innerHTML = tiles.join('');
async function plot() {
  const [data, sql] = await Promise.all([
    fetch('results.json').then(r => r.json()), fetch('queries.txt').then(r => r.text())
  ]);
  const queries = sql.trim().split(/\r?\n/);
  const hot = data.result.map(([,b,c]) => 1000 * Math.min(b,c));
  const max = Math.max(...hot);
  hot.forEach((ms,i) => {
    const bar = document.createElement('button');
    bar.style.setProperty('--h', (100 * ms / max) + '%');
    bar.title = 'Q' + (i + 1) + ' · ' + ms.toFixed(3) + ' ms';
    bar.setAttribute('aria-label',bar.title);
    bar.onclick = bar.onfocus = () => {
      for (const el of $('bars').children) el.setAttribute('aria-pressed',String(el === bar));
      $('value').textContent = bar.title;
      $('sql').textContent = queries[i];
    };
    $('bars').append(bar);
  });
  $('bars').children[hot.indexOf(max)].click();
}
plot().catch(() => $('sql').textContent = 'ClickBench ↗ github.com/ClickHouse/ClickBench/pull/4660');
