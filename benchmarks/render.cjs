// Run with Node.js, playwright-core and @fontsource-variable/geist. See README.md.
const fs = require('node:fs')
const path = require('node:path')
const { chromium } = require('playwright-core')
const assert = require('node:assert/strict')
const source = path.join(__dirname, 'charts.html')
const summary = path.resolve(process.argv[2] || path.join(__dirname, 'summary.csv'))
const dir = path.resolve(process.argv[3] || path.join(__dirname, '..', 'outputs', 'charts'))
const [header, ...lines] = fs.readFileSync(summary, 'utf8').trim().split(/\r?\n/)
const keys = header.split(',')
// summarize.py writes only unquoted identifiers and decimal numbers.
const rows = lines.map(line => {
  const cols = line.split(',')
  assert.equal(cols.length, keys.length)
  return Object.fromEntries(keys.map((key, i) => [key, cols[i]]))
})
const data = { bytes: {}, max: 0 }
const cases = ['miss','count','page','all','stats','group','year','top','compare']
assert.equal(rows.length, 18)
for (const mode of ['fresh', 'resident']) {
  const group = rows.filter(row => row.mode === mode)
  assert.deepEqual(group.map(row => row.case), cases)
  data[mode] = {}
  for (const [v,label] of [['a','0.9.0'], ['b','0.10.0-dev']]) {
    const ms = group.map(row => {
      assert.equal(+row[v+'_fail'], 0)
      assert.equal(+row[v+'_warmup_fail'], 0)
      assert.equal(+row[v+'_warmup'], mode === 'fresh' ? 0 : 5)
      assert.equal(+row[v+'_ok'], mode === 'fresh' ? 30 : 100)
      const n = +row[v+'_bytes']
      assert.ok(n > 0 && n < 1e6)
      assert.equal(+row[v+'_bytes_min'], n)
      assert.equal(+row[v+'_bytes_max'], n)
      data.bytes[row.case] ??= n
      assert.equal(data.bytes[row.case], n, 'cannot pool different response sizes')
      assert.ok(Number.isFinite(+row[v+'_ms']) && +row[v+'_ms'] > 0)
      return +row[v+'_ms']
    })
    data[mode][label] = [Math.min(...ms), Math.max(...ms)]
    data.max = Math.max(data.max, ...ms)
  }
}
data.max = 6 * Math.ceil(data.max / 6)
const original = fs.readFileSync(source,'utf8')
const html = original.replace(/(<script id="values" type="application\/json">).*?(<\/script>)/, (_, start, end) => start + JSON.stringify(data) + end)
assert.ok(html.includes(JSON.stringify(data)))
const font = fs.readFileSync(require.resolve('@fontsource-variable/geist/files/geist-latin-wght-normal.woff2'))
async function render() {
  const browser = await chromium.launch({channel:'msedge',headless:true})
  try {
    // Center the two panels on whole CSS pixels so screenshot bounds stay exact.
    const page = await browser.newPage({viewport:{width:800,height:800},deviceScaleFactor:3,offline:true})
    page.on('pageerror', error => { throw error })
    await page.setContent(html)
    await page.addStyleTag({content:'@font-face{font-family:Geist;font-weight:100 900;src:url(data:font/woff2;base64,' + font.toString('base64') + ') format("woff2")}'})
    await page.evaluate(async () => {
      await document.fonts.ready
      if (!document.fonts.check('16px Geist')) throw Error('font')
    })
    fs.mkdirSync(dir,{recursive:true})
    for (const id of ['bytes','times']) {
      const panel = page.locator('#'+id)
      assert.equal(await panel.locator('.row').count(), id === 'bytes' ? 6 : 4)
      assert.equal(await panel.evaluate(p => [p.offsetWidth, p.offsetHeight].join('x')), '392x368')
      const png = await panel.screenshot()
      assert.deepEqual([png.readUInt32BE(16), png.readUInt32BE(20)], [1176, 1104])
      fs.writeFileSync(path.join(dir,'benchmark-'+id+'.png'), png)
    }
    for (const width of [823,390,384,375,336,320,309]) {
      await page.setViewportSize({width,height:850})
      const problems = await page.evaluate(() => {
        const faults = []
        if (document.documentElement.scrollWidth > innerWidth) faults.push('page overflow')
        for (const el of document.querySelectorAll('h2,small,.row>span,b,.ticks span')) {
          const box = el.getBoundingClientRect()
          if (el.scrollWidth > el.clientWidth + 1 || box.height > 28 || box.left < 0 || box.right > innerWidth)
            faults.push([el.textContent, el.scrollWidth, el.clientWidth, box.height])
        }
        return faults
      })
      assert.deepEqual(problems, [], width+' px '+JSON.stringify(problems))
    }
    if (dir !== __dirname) fs.writeFileSync(path.join(dir,'charts.html'),html)
    console.log(browser.version(), dir)
  } finally { await browser.close() }
}
render().catch(e => { console.error(e); process.exitCode=1 })
