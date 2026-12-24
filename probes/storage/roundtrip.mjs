import { execFileSync, spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtempSync, rmSync, readFileSync, writeFileSync, truncateSync } from 'node:fs'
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
  for (const phase of ['restore', 'large', 'dense', 'migrate', 'upgrade', 'v3', 'v4', 'garbage', 'truncated', 'zero_bytes', 'zero_version', 'future_payload', 'foreign', 'empty', 'music', 'books', 'video', 'streams', 'settings', 'provider_refs', 'refs_null', 'refs_future', 'refs_conflict', 'history', 'future', 'metadata', 'damaged', 'session', 'multiple', 'null', 'text', 'real', 'blob', 'first', 'before', 'after', 'wal_kill_uncommitted', 'wal_kill_torn_tail', 'stale_staging_ignored', 'rich_playlist_album_roundtrip']) {
    const db = join(dir, phase + '.db')
    const run = mode => execFileSync(binary, [mode, db], { timeout: 10000, stdio: 'inherit' })
    run('missing')
    if (phase === 'wal_kill_uncommitted') {
      run('wal_seed')
      await interrupt(binary, 'wal_kill_uncommitted', db)
      run('wal_uncommitted_recover')
      run('wal_uncommitted_verify')
      run('schema')
      console.log(phase + ' library checkpoint passed')
      continue
    }
    if (phase === 'wal_kill_torn_tail') {
      await interrupt(binary, 'wal_commit_two_kill', db)
      const walPath = db + '-wal'
      const wal = readFileSync(walPath)
      assert.ok(wal.length > 32, 'expected committed WAL frames before checkpoint')
      const torn = Buffer.alloc(128)
      torn.writeUInt32BE(2, 0)
      torn.writeUInt32BE(0, 4)
      wal.copy(torn, 8, 16, 24)
      torn.fill(0xAB, 16, 24)
      for (let i = 0; i < 104; i += 1) torn[24 + i] = i % 256
      writeFileSync(walPath, Buffer.concat([wal, torn]))
      run('wal_torn_recover')
      run('wal_torn_verify')
      run('schema')
      console.log(phase + ' library checkpoint passed')
      continue
    }
    if (phase === 'stale_staging_ignored') {
      run('save')
      const tmpPath = db + '.tmp'
      const bakPath = db + '.bak.part'
      const tmpBytes = Buffer.from('SQLite format 3\0\0\0\0\0\0\0truncated-staging')
      const bakBytes = Buffer.from('\0\0\0\0partial-backup-part-cut-off')
      writeFileSync(tmpPath, tmpBytes)
      writeFileSync(bakPath, bakBytes)
      run('staging_mutate')
      assert.deepEqual(readFileSync(tmpPath), tmpBytes)
      assert.deepEqual(readFileSync(bakPath), bakBytes)
      run('staging_verify')
      run('schema')
      console.log(phase + ' library checkpoint passed')
      continue
    }
    if (phase === 'rich_playlist_album_roundtrip') {
      run('rich_save')
      run('rich_restore_mutate')
      run('rich_verify_mutated')
      run('schema')
      console.log(phase + ' library checkpoint passed')
      continue
    }
    if (phase === 'first') await interrupt(binary, phase, db)
    run('save')
    if (phase === 'garbage') writeFileSync(db, Buffer.alloc(4096, 0x58))
    if (phase === 'truncated') truncateSync(db, 16)
    if (phase === 'zero_bytes') truncateSync(db, 0)
    if (phase === 'before' || phase === 'after') {
      await interrupt(binary, phase, db)
      run(phase === 'after' ? 'updated' : 'restore')
    } else run(phase === 'first' ? 'restore' : phase)
    if (phase === 'v3') {
      const legacy = readFileSync(db)
      for (const point of ['deleted', 'interrupted']) {
        await interrupt(binary, point, db)
        assert.deepEqual(readFileSync(db), legacy)
      }
      run('upgrade_v3')
      run('restore')
    }
    if (phase === 'v4') {
      const legacy = readFileSync(db)
      for (const point of ['deleted_v4', 'interrupted_v4']) {
        await interrupt(binary, point, db)
        assert.deepEqual(readFileSync(db), legacy)
      }
      run('upgrade_v4')
      run('restore')
    }
    if (phase === 'large') { run('reopen'); run('mutate'); run('mutated') }
    if (phase === 'dense') { run('dense_reopen'); run('mutate'); run('dense_mutated') }
    if (phase === 'upgrade') run('upgraded')
    if (phase === 'migrate') run('migrated')
    if (['restore', 'migrate', 'upgrade', 'v3', 'v4'].includes(phase)) run('schema')
    console.log(phase + ' library checkpoint passed')
  }
} finally {
  rmSync(dir, { recursive: true, force: true })
}
