import type { EngineInterface, On } from 'claude-code'

// Reports Claude Code's own auto-compact threshold to the renderer (SPEC
// REQ-SL-101). The statusline payload carries only the model's raw window, so
// without this the renderer re-derives the threshold from env and settings and
// cannot see served defaults, experiments, or an agent's own window. The
// engine's context breakdown already folds all of those in.
//
// `statusline auto-compact` stores the report in the per-session state the
// activity hooks use; render mode reads it as the gauge's ceiling.

// The last report the renderer accepted. The threshold moves rarely (a model
// switch, /autocompact, a settings change), so most measurements spawn nothing.
// Module state, so a reload sends one fresh report.
let lastReport: string | undefined

export function registerAutoCompact(on: On): void {
  on('session.start', async ($, e, next) => {
    const result = await next(e)
    await report($)
    return result
  })
  // Fires after each main-thread turn, which is where a model switch or
  // /autocompact change first takes effect.
  on('session.measure', async ($, e, next) => {
    const result = await next(e)
    await report($)
    return result
  })
}

async function report($: EngineInterface): Promise<void> {
  const bin = (await $.env.get('AGENT_STATUSLINE_BIN')) || 'statusline'
  try {
    // `summary` estimates locally: no token-count API call.
    const { context } = await $.session.usage({ breakdown: 'summary' })
    const breakdown = context.breakdown
    if (breakdown === undefined) return
    const payload = JSON.stringify({
      session_id: await $.session.id(),
      auto_compact: {
        enabled: breakdown.isAutoCompactEnabled,
        threshold: breakdown.autoCompactThreshold,
      },
    })
    if (payload === lastReport) return
    const { exitCode } = await $.process.run([bin, 'auto-compact'], {
      stdin: payload,
      timeoutMs: 2000,
    })
    if (exitCode === 0) lastReport = payload
  } catch (err) {
    // The renderer keeps its own resolution when no report lands.
    $.ui.log(`agent-statusline: ${bin} auto-compact failed: ${String(err)}`, { to: 'debug' })
  }
}
