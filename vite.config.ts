import { defineConfig } from 'vite'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'

function revision() {
  try {
    const git = (...args: string[]) => execFileSync('git', args, { encoding: 'utf8' }).trim()
    return git('rev-parse', 'HEAD') + (git('status', '--porcelain') ? '-dirty' : '')
  } catch {
    return 'unknown'
  }
}

export default defineConfig({
  define: {
    __BUILD__: JSON.stringify({
      commit: revision(),
      lockSha256: createHash('sha256').update(readFileSync('package-lock.json')).digest('hex'),
    }),
  },
})
