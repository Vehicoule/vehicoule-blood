import { execFileSync, spawn } from 'node:child_process'
import { existsSync, mkdtempSync, rmSync, statSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { performance } from 'node:perf_hooks'
import { fileURLToPath } from 'node:url'

const TIME = '/usr/bin/time'
const probeDir = dirname(fileURLToPath(import.meta.url))
const root = resolve(probeDir, '../..')

function usage() {
  return 'Usage: node measure.mjs [--runs 1..10] [--timeout-ms 1000..120000]'
}

function parseNumber(value, name, min, max) {
  const number = Number(value)
  if (!Number.isInteger(number) || number < min || number > max) {
    throw new Error(`${name} must be an integer from ${min} to ${max}`)
  }
  return number
}

function parseArgs(args) {
  let runs = 5
  let timeoutMs = 60000
  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index]
    if (arg === '--help' || arg === '-h') return { help: true }
    if (arg === '--runs' || arg === '--timeout-ms') {
      const value = args[index + 1]
      if (value === undefined) throw new Error(`${arg} requires a value`)
      if (arg === '--runs') runs = parseNumber(value, '--runs', 1, 10)
      else timeoutMs = parseNumber(value, '--timeout-ms', 1000, 120000)
      index += 1
    } else if (arg.startsWith('--runs=')) {
      runs = parseNumber(arg.slice('--runs='.length), '--runs', 1, 10)
    } else if (arg.startsWith('--timeout-ms=')) {
      timeoutMs = parseNumber(arg.slice('--timeout-ms='.length), '--timeout-ms', 1000, 120000)
    } else throw new Error(`Unknown argument: ${arg}`)
  }
  return { runs, timeoutMs, help: false }
}

function output(command, args, cwd = root) {
  return execFileSync(command, args, { cwd, encoding: 'utf8', timeout: 10000 }).trim()
}

function environment() {
  const cc = process.env.BLOOD_CC || 'clang'
  return {
    commit: output('git', ['rev-parse', 'HEAD']),
    macos: output('sw_vers', ['-productVersion']),
    machine: output('sysctl', ['-n', 'machdep.cpu.brand_string']),
    memoryBytes: Number(output('sysctl', ['-n', 'hw.memsize'])),
    logicalCpus: Number(output('sysctl', ['-n', 'hw.ncpu'])),
    node: process.version,
    blood: output('blood', ['--version'], probeDir),
    compiler: output(cc, ['--version'], probeDir).split('\n')[0]
  }
}

function rounded(milliseconds) {
  return Math.round(milliseconds * 1000) / 1000
}

function measureProcess(binary, args, timeoutMs, expectedCode = 0) {
  const phase = args[0] || 'startup'
  return new Promise((resolvePromise, reject) => {
    const started = performance.now()
    const child = spawn(TIME, ['-l', binary, ...args], {
      detached: true,
      stdio: ['ignore', 'pipe', 'pipe']
    })
    let stderr = ''
    let timedOut = false
    const timer = setTimeout(() => {
      timedOut = true
      try {
        process.kill(-child.pid, 'SIGKILL')
      } catch {
        child.kill('SIGKILL')
      }
    }, timeoutMs)
    child.stdout.resume()
    child.stderr.setEncoding('utf8')
    child.stderr.on('data', chunk => { stderr += chunk })
    child.on('error', error => {
      clearTimeout(timer)
      reject(error)
    })
    child.on('close', (code, signal) => {
      clearTimeout(timer)
      const wallMs = rounded(performance.now() - started)
      if (timedOut) {
        reject(new Error(`${phase} exceeded ${timeoutMs} ms\n${stderr}`))
        return
      }
      if (code !== expectedCode) {
        reject(new Error(`${phase} exited with ${code ?? signal}, expected ${expectedCode}\n${stderr}`))
        return
      }
      const real = stderr.match(/^\s*(\d+(?:\.\d+)?)\s+real\s+(\d+(?:\.\d+)?)\s+user\s+(\d+(?:\.\d+)?)\s+sys\s*$/m)
      const rss = stderr.match(/^\s*(\d+)\s+maximum resident set size\s*$/m)
      if (!real || !rss) {
        reject(new Error(`Could not parse /usr/bin/time -l output for ${phase}\n${stderr}`))
        return
      }
      resolvePromise({
        elapsedMs: Number(real[1]) * 1000,
        userMs: Number(real[2]) * 1000,
        systemMs: Number(real[3]) * 1000,
        wallMs,
        peakRssBytes: Number(rss[1])
      })
    })
  })
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b)
  const middle = Math.floor(sorted.length / 2)
  return sorted.length % 2 === 0 ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

function statistics(values) {
  return {
    min: Math.min(...values),
    median: median(values),
    max: Math.max(...values)
  }
}

function timeStatistics(values) {
  const result = statistics(values)
  for (const key of Object.keys(result)) result[key] = rounded(result[key])
  return result
}

function summarize(runs) {
  const summary = {}
  for (const phase of ['startup', 'save', 'reopen', 'mutate']) {
    const measurements = runs.map(run => run[phase])
    summary[phase] = {
      elapsedMs: timeStatistics(measurements.map(item => item.elapsedMs)),
      wallMs: timeStatistics(measurements.map(item => item.wallMs)),
      peakRssBytes: statistics(measurements.map(item => item.peakRssBytes))
    }
    if (phase !== 'startup') {
      summary[phase].elapsedMinusStartupMs = timeStatistics(measurements.map(item => item.elapsedMinusStartupMs))
      summary[phase].dbBytes = statistics(measurements.map(item => item.dbBytes))
    }
  }
  return summary
}

const dense = process.env.VEHICOULE_DENSE === "1"
async function main() {
  const options = parseArgs(process.argv.slice(2))
  if (options.help) {
    console.log(usage())
    return
  }
  if (process.platform !== 'darwin') throw new Error('This benchmark requires macOS and /usr/bin/time -l')
  if (!existsSync(TIME)) throw new Error(`${TIME} is unavailable`)

  const dir = mkdtempSync(join(tmpdir(), 'vehicoule-storage-measure-'))
  try {
    const binary = join(dir, 'storage-probe')
    execFileSync('blood', ['build', '--release', '-o', binary], {
      cwd: probeDir,
      timeout: 180000,
      stdio: ['ignore', 2, 2]
    })
    const runs = []
    let databaseVersion
    for (let index = 0; index < options.runs; index += 1) {
      const db = join(dir, `run-${index + 1}.db`)
      const startup = await measureProcess(binary, [], options.timeoutMs, 2)
      const save = await measureProcess(binary, [dense ? 'dense' : 'large', db], options.timeoutMs)
      const savedBytes = statSync(db).size
      const reopen = await measureProcess(binary, [dense ? 'dense_reopen' : 'reopen', db], options.timeoutMs)
      const reopenedBytes = statSync(db).size
      const mutate = await measureProcess(binary, ['mutate', db], options.timeoutMs)
      await measureProcess(binary, [dense ? 'dense_mutated' : 'mutated', db], options.timeoutMs)
      // Inspect the persisted version outside the timing window.
      const version = Number(output('/usr/bin/sqlite3', ['-readonly', db, 'SELECT version FROM vehicoule_state']))
      if (!Number.isSafeInteger(version) || version < 1 || (databaseVersion !== undefined && version !== databaseVersion)) {
        throw new Error('Missing or inconsistent checkpoint version')
      }
      databaseVersion = version
      runs.push({
        run: index + 1,
        startup,
        save: {
          ...save,
          elapsedMinusStartupMs: rounded(save.elapsedMs - startup.elapsedMs),
          dbBytes: savedBytes
        },
        reopen: {
          ...reopen,
          elapsedMinusStartupMs: rounded(reopen.elapsedMs - startup.elapsedMs),
          dbBytes: reopenedBytes
        },
        mutate: {
          ...mutate,
          elapsedMinusStartupMs: rounded(mutate.elapsedMs - startup.elapsedMs),
          dbBytes: statSync(db).size
        }
      })
    }
    console.log(JSON.stringify({
      databaseVersion,
      dense,
      build: 'release',
      itemCount: 10000,
      runCount: options.runs,
      timeoutMs: options.timeoutMs,
      environment: environment(),
      runs,
      summary: summarize(runs)
    }, null, 2))
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

main().catch(error => {
  console.error(error.message)
  console.error(usage())
  process.exitCode = 1
})
