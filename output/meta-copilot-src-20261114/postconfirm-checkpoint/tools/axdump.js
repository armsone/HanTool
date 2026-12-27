// usage: osascript -l JavaScript axdump.js <maxDepth> [stopAtWeb=1]
function run(argv) {
  const se = Application('System Events');
  const p = se.processes.byName('HanTool');
  const maxD = parseInt(argv[0] || '6'), stopWeb = (argv[1] || '1') === '1';
  const out = [];
  function s(v) { try { const x = v(); return x === null || x === undefined ? '' : String(x).slice(0, 70).replace(/\n/g, '⏎'); } catch (e) { return ''; } }
  function walk(el, d, path) {
    const role = s(() => el.role());
    out.push('  '.repeat(d) + path + ' ' + role + ' [' + s(() => el.description()) + '] t=' + s(() => el.title()) + ' n=' + s(() => el.name()) + ' v=' + (role === 'AXTextArea' || role === 'AXTextField' || role === 'AXStaticText' ? s(() => el.value()) : ''));
    if (d >= maxD) return;
    if (stopWeb && role === 'AXWebArea') return;
    let kids = [];
    try { kids = el.uiElements(); } catch (e) {}
    for (let i = 0; i < kids.length && i < 60; i++) walk(kids[i], d + 1, path + '.' + (i + 1));
  }
  const ws = p.windows();
  for (let i = 0; i < ws.length; i++) walk(ws[i], 0, 'w' + (i + 1));
  return out.join('\n');
}
