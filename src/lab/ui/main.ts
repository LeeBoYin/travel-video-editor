import './style.css'
import { inputs, checkGrid } from '../cases/t03'
import { measure } from '../metrics/run'

const run = document.querySelector<HTMLButtonElement>('#run')!
const save = document.querySelector<HTMLButtonElement>('#save')!
const history = document.querySelector<HTMLSelectElement>('#history')!
const body = document.querySelector('tbody')!
const execute = () => measure('T03-grid', inputs, checkGrid)
const reports: Awaited<ReturnType<typeof execute>>[] = []

function display() {
  const report = reports[history.selectedIndex]
  body.replaceChildren()
  const rows = report?.trials[0]?.checks ?? inputs.reference.flatMap(({ beatOffsetSec, expected }) =>
    [1, 2, 100].map((slot, i) => ({ beatOffsetSec, slot, expected: expected[i], actual: null, pass: null })))
  for (const [i, row] of rows.entries()) {
    const failed = report?.trials.find(t => !t.checks[i]?.pass)?.checks[i]
    const result = failed ?? row
    const tr = body.insertRow()
    for (const value of [row.beatOffsetSec + ' s', row.slot, row.expected, result.actual ?? '—',
      result.pass == null ? '—' : result.pass ? '通過' : '失敗']) tr.insertCell().textContent = String(value)
  }
  if (!report) return
  document.querySelector('#status')!.textContent = report.error ?? (report.pass ? '3 輪全數通過' : '驗證失敗')
  document.querySelector('#duration')!.textContent = '耗時中位數　' + (report.medianMs?.toFixed(2) ?? '—') + ' ms'
  document.querySelector('#log')!.textContent = report.trials.map((t,i) =>
    '第 ' + (i+1) + ' 輪　' + t.durationMs.toFixed(2) + ' ms').join('\n')
}

run.onclick = async () => {
  run.disabled = true
  try {
    const report = await execute()
    reports.push(report)
    history.add(new Option(report.runId.slice(0, 8) + (report.pass ? ' · 通過' : ' · 失敗')))
    history.selectedIndex = reports.length - 1
    history.hidden = save.disabled = false
    display()
  } finally {
    run.disabled = false
  }
}
history.onchange = display
save.onclick = () => {
  const report = reports[history.selectedIndex]!
  const link = document.createElement('a')
  link.download = report.caseId + '-' + report.runId + '.json'
  link.href = URL.createObjectURL(new Blob([JSON.stringify(report, null, 2)], { type: 'application/json' }))
  link.click()
  setTimeout(() => URL.revokeObjectURL(link.href), 1000)
}
display()
import './media'
