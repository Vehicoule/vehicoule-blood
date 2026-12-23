import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createInterface } from 'node:readline'
import { strict as assert } from 'node:assert'

async function interrupt(binary, phase, db) {
  const child = spawn(binary, [phase, db], { stdio: ['pipe', 'ignore', 'pipe'] })
  const closed = once(child, 'close')
  const timer = setTimeout(() => child.kill('SIGKILL'), 10000)
  let ready = false
  try {
    for await (const line of createInterface({ input: child.stderr })) {
      if (line === 'checkpoint-ready') {
        ready = true
        child.kill('SIGKILL')
      } else console.error(line)
    }
    const [code, signal] = await closed
    assert.ok(ready && signal === 'SIGKILL', `${phase} barrier failed (${code}, ${signal})`)
  } finally {
    clearTimeout(timer)
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL')
    await closed
  }
}

const dir = mkdtempSync(join(tmpdir(), 'vehicoule-storage-'))
try {
  const binary = join(dir, 'probe')
  execFileSync('blood', ['build', '--dev', '-o', binary], { timeout: 90000, stdio: 'inherit' })
  for (const phase of ['restore', 'large', 'migrate', 'upgrade', 'v3', 'foreign', 'empty', 'music', 'books', 'video', 'streams', 'settings', 'history', 'future', 'metadata', 'damaged', 'session', 'multiple', 'null', 'text', 'real', 'blob', 'first', 'before', 'after']) {
    const db = join(dir, phase + '.db')
    const run = mode => execFileSync(binary, [mode, db], { timeout: 10000, stdio: 'inherit' })
    run('missing')
    if (phase === 'first') await interrupt(binary, phase, db)
    run('save')
    if (phase === 'before' || phase === 'after') {
      await interrupt(binary, phase, db)
      run(phase === 'after' ? 'updated' : 'restore')
    } else run(phase === 'first' ? 'restore' : phase)
    if (phase === 'v3') {
      await interrupt(binary, 'interrupted', db)
      run('upgrade_v3')
      run('restore')
    }
    if (phase === 'large') { run('reopen'); run('mutate'); run('mutated') }
    if (phase === 'upgrade') run('upgraded')
    if (phase === 'migrate') run('migrated')
    console.log(phase + ' library checkpoint passed')
  }
} finally {
  rmSync(dir, { recursive: true, force: true })
}
