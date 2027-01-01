// Usage: node render.cjs <folder with summary.csv> <new output folder>
const fs = require('node:fs')
const path = require('node:path')
const assert = require('node:assert/strict')
const { chromium } = require('playwright-core')

const input = path.resolve(process.argv[2] || __dirname)
const output = path.resolve(process.argv[3] || path.join(input,'output'))
const [header,...lines] = fs.readFileSync(path.join(input,'summary.csv'),'utf8').trim().split(/\r?\n/)
const keys = header.split(',')
const data = lines.map(line=>{
  const cols = line.split(',')
  assert.equal(cols.length, keys.length)
  const get = key=>cols[keys.indexOf(key)]
  const row = {task:get('task'),arm:get('arm')}
  assert.equal(get('metered'),'4')
  assert.equal(get('n'),'4')
  for (const key of ['tokens','ms','correct','with_js']) {
    const n = Number(get(key))
    assert.ok(get(key) && Number.isFinite(n) && n>=0)
    assert.ok(key==='tokens'||key==='ms'?n>0:n<=4 && Number.isInteger(n))
    row[key]=n
  }
  return row
})
const tasks = ['lookup','count','sizes','largest','year']
assert.deepEqual(data.map(r=>r.task+'/'+r.arm),tasks.flatMap(task=>
  ['pathlilt','es','rg','find'].map(arm=>task+'/'+arm)))
const template = fs.readFileSync(path.join(__dirname,'charts.html'),'utf8')
const html = template.replace(/(<script id="values" type="application\/json">).*?(<\/script>)/,(_,a,b)=>a+JSON.stringify(data)+b)
assert.ok(html.includes(JSON.stringify(data)))
const font = fs.readFileSync(require.resolve('@fontsource-variable/geist/files/geist-latin-wght-normal.woff2'))

async function draw() {
  const browser = await chromium.launch({channel:'msedge',headless:true})
  try {
    const page = await browser.newPage({viewport:{width:800,height:1200},deviceScaleFactor:3,offline:true})
    const errors=[]
    page.on('pageerror',e=>errors.push(e.message))
    await page.setContent(html)
    await page.addStyleTag({content:'@font-face{font-family:Geist;font-weight:100 900;src:url(data:font/woff2;base64,'+font.toString('base64')+') format("woff2")}'})
    await page.evaluate(async()=>{await document.fonts.ready})
    assert.ok(await page.evaluate(()=>document.fonts.check('16px Geist')))
    assert.equal(await page.locator('article .row').count(),20)
    fs.mkdirSync(output,{recursive:true})
    for(const key of ['lookup','sizes']) {
      const shot = await page.locator('#'+key).screenshot()
      assert.equal(shot.readUInt32BE(16),1176)
      assert.equal(shot.readUInt32BE(20),1188)
      fs.writeFileSync(path.join(output,'agent-'+key+'.png'),shot)
    }
    for (const width of [823,800,392,390,375,336,320,309]) {
      await page.setViewportSize({width,height:900})
      const issues=await page.evaluate(()=>{
        const faults=[]
        if(document.documentElement.scrollWidth>innerWidth) faults.push('page width')
        for(const el of document.querySelectorAll('h2,header,.value,.row,header>div')) {
          const rect=el.getBoundingClientRect()
          if(el.scrollWidth>el.clientWidth+1 || rect.left<0 || rect.right>innerWidth ||
            (el.tagName==='H2' && rect.height>28) || (el.tagName==='HEADER' &&
            el.children[0].getBoundingClientRect().right+4>el.children[1].getBoundingClientRect().left))
            faults.push(el.textContent)
        }
        return faults
      })
      assert.deepEqual(issues,[],width+' px '+JSON.stringify(issues))
    }
    assert.deepEqual(errors,[])
    fs.writeFileSync(path.join(output,'charts.html'),html)
    console.log(browser.version(), '5 panels, 8 widths')
  } finally { await browser.close() }
}
draw().catch(e=>{console.error(e);process.exitCode=1})
