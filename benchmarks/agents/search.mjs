// Benchmark adapter. No shell, ambient skills or access to arbitrary paths.
import fs from 'node:fs'
import path from 'node:path'
import { spawnSync } from 'node:child_process'
import { createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'

const env = process.env
const home = env.PI_HOME
const load = createRequire(path.join(home,'package.json'))
const root = process.cwd()
const arm = env.BENCH_ARM
const run = (exe,args,input) => {
  const p = spawnSync(exe,args,{input, cwd:root, windowsHide:true,
    timeout:5000, maxBuffer:2**20})
  if (p.status !== 0 && !(exe === env.RG && p.status === 1 && !p.stderr?.length))
    throw Error('command returned ' + p.status)
  const raw = p.stdout.toString('utf8')
  return (exe===env.ES && raw.includes('\uFFFD') ? new TextDecoder('gbk').decode(p.stdout) : raw).trimEnd()
}

// A query may narrow the forced file scope but must not escape it.
function query(s) {
  if (typeof s !== 'string' || s.length > 512 ||
      !/^[\p{L}0-9.*?; _"!:=-]*$/u.test(s) ||
      s.split('"').length % 2 !== 1 ||
      /:(?!=)/.test(s.replace(/\b(?:ext|wfn|file|size|case|exact|wholefilename|nocase):/gi,'')))
    throw Error('use simple file name, wildcard, file:, wfn: or ext: filters')
  return s
}
function executeES(args) {
  const flags = /^-(?:get-result-count|get-total-size|i|case|w|ww|whole-word|whole-words|s|name|path-column|full-path-and-name|filename-column|extension|ext|size|csv|json|tsv|txt|no-header|no-digit-grouping|double-quote|prefix|suffix)$/i
  for (let i=0; i<args.length; i++) {
    const a = args[i]
    if (flags.test(a) || a === '/a-d') continue
    if (/^-(n|count|size-format|viewport-count|viewport-offset)$/.test(a) && /^\d{1,6}$/.test(args[i+1])) { i++; continue }
    if (a === '-sort' && /^(name|size|path|extension)(-(ascending|descending))?$/.test(args[i+1])) { i++; continue }
    if (['-r','-regex'].includes(a) && args[i+1] && !/^[/-]|[\r\n"\0]/.test(args[i+1])) { i++; continue }
    if (/^\s*[-/]/.test(a)) throw Error('unsupported switch, see -help')
    query(a)
  }
  return run(env.ES, ['-path', root, '/a-d', ...args])
}
function executeRG(args) {
  for (let i=0; i<args.length; i++) {
    const a = args[i]
    if (['--files','--hidden','--no-ignore','--no-config','-i','--ignore-case','--glob-case-insensitive','.'].includes(a)) continue
    if (['-g','--glob','--iglob'].includes(a) && args[i+1]) { i++; continue }
    if (/^(--i?glob=|-g.).+/.test(a)) continue
    throw Error('use rg --files with optional -g glob')
  }
  return run(env.RG, ['--no-config','--files',...args])
}
function relative(s) {
  return s.replaceAll(JSON.stringify(root+'\\').slice(1,-1),'')
          .replaceAll(root+'\\','').replaceAll('\\\\','/').replaceAll('\\','/')
}
async function processResult(raw,js,stats) {
  const quick = await import(pathToFileURL(load.resolve('quickjs-wasi')).href)
  const deadline = Date.now()+1200
  const vm = await quick.QuickJS.create({wasm:fs.readFileSync(load.resolve('quickjs-wasi/quickjs.wasm')),
    memoryLimit:16*1024*1024,interruptHandler:()=>Date.now()>deadline})
  const lines = raw ? raw.split(/\r?\n/) : []
  const allowed = new Set(lines.filter(p=>/^(东|南|西|北)校\/数学-[0-9未定-]+-期末-\d{3}\.(pdf|docx|txt)$/.test(p)))
  try {
    const size = vm.newFunction('size', p=>{
      const name = p.toString()
      if (!allowed.has(name) || stats.stats >= 10000) return vm.newNumber(NaN)
      stats.stats++
      return vm.newNumber(fs.statSync(path.join(root,name)).size)
    })
    vm.setProp(vm.global,'size',size)
    const src = 'const text='+JSON.stringify(raw)+',lines='+JSON.stringify(lines)+';\nJSON.stringify((()=>{\n'+js+'\n})())'
    return vm.evalCode(src).toString()
  } finally { vm.dispose() }
}
export default async function(pi) {
  const sdk = await import(pathToFileURL(path.join(home,'dist/index.js')).href)
  const find = sdk.createFindToolDefinition(root)
  const schema = {
    pathlilt:{request:{type:'object',additionalProperties:true}},
    es:{args:{type:'array',items:{type:'string'}}},
    rg:{args:{type:'array',items:{type:'string'}}},
    find:{pattern:find.parameters.properties.pattern,limit:find.parameters.properties.limit}
  }[arm]
  const descriptions = {
    pathlilt:'PathLilt guided Worker。request 为请求对象，已自动限定目录和文件，查全体写 query="file:"。',
    es:'Everything 官方 es.exe。args 为命令行参数数组。已加 -path 当前目录 /a-d。可用 -help。',
    rg:'rg --files。args 为附加参数数组。已限定在当前目录。',
    find:find.description+' Search root fixed to current directory.'
  }
  let calls = 0
  pi.registerTool({
    name:'bench_'+arm,label:arm,description:descriptions[arm],
    parameters:{type:'object',properties:{...schema,js:{type:'string',description:'可选。处理本次原始结果的 JavaScript 函数体，须 return。'}},
      required:[Object.keys(schema)[0]],additionalProperties:false},
    async execute(id, input, signal) {
      const stats = {chars:input.js?.length||0,stats:0,raw:0,help:false,ok:false}
      let out
      try {
        if (++calls > 6) throw Error('tool limit')
        const {request,args,js} = input
        let raw
        if (arm === 'find') {
          const result = await find.execute(id,{pattern:input.pattern,limit:input.limit},signal)
          raw = result.content[0].text.split('\n').filter(s=>!s.endsWith('/')).join('\n')
        } else if (arm === 'pathlilt') {
          const scope = s=>'file: "'+root+'\\'+'" '+query(s)
          const q = Array.isArray(request.query) ? request.query.map(scope) : scope(request.query)
          if ('where' in request) throw Error('use query')
          raw = run(env.PL,['--worker','--normalize','--guided'],JSON.stringify({...request,query:q})+'\n')
        } else if (arm==='es' && args.length===1 && ['-help','-h'].includes(args[0])) {
          stats.help = true
          raw = run(env.ES,['-help'])
        } else raw = arm==='es' ? executeES(args) : executeRG(args)
        if (!stats.help) raw = relative(raw)
        if (/[A-Za-z]:[\\/]/.test(raw)) throw Error('unexpected path')
        stats.raw = Buffer.byteLength(raw)
        if (arm==='pathlilt' && JSON.parse(raw)?.error) {
          out = raw
        } else {
          out = js ? await processResult(raw,js,stats) : raw
          stats.ok = true
        }
      } catch (e) {
        out = String(e.message).includes(root) || /[A-Za-z]:[\\/]/.test(String(e.message))
          ? 'operation failed' : String(e.message).slice(0,240)
      }
      const result = out.length > 16000 ? out.slice(0,16000)+'\n[truncated]' : out || '(empty)'
      return {content:[{type:'text',text:result}],details:stats,isError:!stats.ok}
    }
  })
}
