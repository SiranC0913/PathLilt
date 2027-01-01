// A worked example with known commands, separate from the timed model trials.
// Reuse the same file scope, path normalization, JS VM and stat accounting.
import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'

const folder = path.resolve(process.argv[2])
const output = path.join(folder,'fixed.json')
process.chdir(path.join(folder,'papers'))

const code = 'const sums={}; for(const [name,n] of files){const k=name.split(".").pop(); const r=sums[k]??=[0,0]; r[0]++; r[1]+=n} return sums'
const byName = 'const files=lines.map(p=>[p,size(p)]);'+code
const byES = 'const files=JSON.parse(text).map(f=>[f.filename,f.size]);'+code
const plans = {
  pathlilt:[{request:{query:'ext:pdf',intent:'count'}},
            {request:{query:'file:',intent:'sizes',group_by:'extension'}}],
  es:[{args:['-get-result-count','ext:pdf']},
      {args:['-json','-size','-size-format','1'],js:byES}],
  rg:[{args:['-g','*.pdf'],js:'return lines.length'}, {args:[],js:byName}],
  find:[{pattern:'*.pdf',js:'return lines.length'}, {pattern:'*',js:byName}]
}
const data = {}
const stable = process.env.PL
for(const [label,arm] of [['stable','pathlilt'],['dev','pathlilt'],['es','es'],['rg','rg'],['find','find']]) {
  const pl = label==='dev' ? process.env.PL_DEV : stable
  assert.ok(pl)
  process.env.PL = pl
  process.env.BENCH_ARM = arm
  const adapter = await import('./search.mjs?fixed='+label)
  let tool
  await adapter.default({registerTool(t){tool=t}})
  const entry = data[label] = {}
  if (arm==='pathlilt') entry.sha256=createHash('sha256').update(fs.readFileSync(pl)).digest('hex')
  for (const [index,input] of plans[arm].entries()) {
    const result = await tool.execute('example',input)
    assert.ok(!result.isError && result.details.ok, label+' command failed')
    const raw = JSON.parse(result.content[0].text)
    let value = raw
    if (arm==='pathlilt' && index===1) {
      assert.ok(raw.complete && !raw.groups_truncated && raw.rows.length===3)
      assert.deepEqual(raw.columns,['extension','files','total_size_bytes','unknown_size'])
      value = Object.fromEntries(raw.rows.map(([k,count,size,unknown])=>{
        assert.equal(unknown,0)
        return [k,[count,size]]
      }))
    }
    // Independently check the same expected answer as cases.py.
    assert.deepEqual(value,index===0?160:{docx:[160,444197],pdf:[160,442723],txt:[160,446606]})
    entry[index?'sizes':'count'] = {value, ...result.details}
  }
  // A different trade-off if the three extensions are known in advance.
  if (arm==='es') {
    await adapter.default({registerTool(t){tool=t}})
    entry.known = {}
    for (const ext of ['docx','pdf','txt']) {
      const pair = []
      for (const flag of ['-get-result-count','-get-total-size']) {
        const r = await tool.execute('known',{args:[flag,'-size-format','1','-no-digit-grouping','ext:'+ext]})
        assert.ok(!r.isError && !r.details.chars && !r.details.stats)
        pair.push(JSON.parse(r.content[0].text))
      }
      entry.known[ext] = pair
    }
    assert.deepEqual(entry.known, entry.sizes.value)
  }
}
fs.writeFileSync(output, JSON.stringify(data,null,2)+'\n',{flag:'wx'})
console.log('10 fixed examples and 6 scalar ES queries match the expected answers')
