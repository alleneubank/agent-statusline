import type { EngineInterface, On } from 'claude-code'

// Reports the footer row Claude Code draws the status line in (SPEC
// REQ-SL-102). The statusline payload carries no width, so without this the
// renderer writes one full line and Claude Code cuts it at the row's edge.
//
// `statusline footer` stores the size in the per-session state the activity
// hooks use; render mode fits the line to it at its next run. There is no way
// to re-run the command from here, so a resize shows at the next refresh.

// The last size the renderer accepted. The footer is drawn often and resized
// rarely, so most draws spawn nothing. Module state, so a reload resends.
let lastReport: string | undefined
let sessionId: string | undefined

export function registerFooter(on: On): void {
  on('ui.render', { component: 'StatusLine' }, async ($, e, next) => {
    await report($, e.props.columns, e.props.maxRows)
    return next(e)
  })
}

async function report($: EngineInterface, columns: number, maxRows: number): Promise<void> {
  // maxRows reads 0 while no row is to spare (a dialog, a short terminal);
  // that is a transient squeeze, not the footer's size, so it is not reported.
  if (maxRows < 1) return
  const bin = (await $.env.get('AGENT_STATUSLINE_BIN')) || 'statusline'
  try {
    sessionId ??= await $.session.id()
    const payload = JSON.stringify({
      session_id: sessionId,
      footer: { columns, max_rows: maxRows },
    })
    if (payload === lastReport) return
    const { exitCode } = await $.process.run([bin, 'footer'], {
      stdin: payload,
      timeoutMs: 2000,
    })
    if (exitCode === 0) lastReport = payload
  } catch (err) {
    // The renderer keeps its full single line when no report lands.
    $.ui.log(`agent-statusline: ${bin} footer failed: ${String(err)}`, { to: 'debug' })
  }
}
